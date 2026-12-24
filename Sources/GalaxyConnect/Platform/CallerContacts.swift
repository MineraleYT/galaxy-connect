import AppKit
import Contacts
import GalaxyCore

/// The Mac's Contacts, for the names the phone's contacts (`PhoneBook`) don't have. Off until the user turns them on.
/// Read into memory when calls are turned on and again when they change. Names and numbers stay in memory: not logged, saved or sent.
@MainActor @Observable
final class CallerContacts {
    private enum Access { case notAsked, allowed, denied }

    private var access: Access
    /// The switch on the Calls page. It only counts once macOS allows Contacts.
    private var wanted: Bool
    private var contacts = ContactDirectory()

    /// The names changed: a call that is ringing may have one now.
    @ObservationIgnored var onChange: (() -> Void)?

    @ObservationIgnored private var isDemo = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private let loading = LatestTask()

    init() {
        access = Self.currentAccess
        wanted = Self.savedWish
    }

    /// Whether names from Contacts are shown.
    var isOn: Bool { wanted && access == .allowed }

    /// Wanted, but turned off for the app in System Settings.
    var isBlocked: Bool { wanted && access == .denied }

    /// Empty while they are off.
    var directory: ContactDirectory { isOn ? contacts : ContactDirectory() }

    /// Calls were turned on.
    func start() {
        if !isDemo, isOn { reload() }
    }

    /// The switch on the Calls page. Turning it on asks for access, or opens System Settings if it was denied:
    /// macOS asks only once.
    func setOn(_ on: Bool) {
        wanted = on
        guard !isDemo else { return }
        UserDefaults.standard.set(on, forKey: Prefs.callContacts)
        refreshAccess()
        guard on else { return reload() }
        switch access {
        case .notAsked: ask()
        case .allowed: reload()
        case .denied:
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts") { NSWorkspace.shared.open(url) }
        }
    }

    /// The preferences were reset (General).
    func preferenceReset() {
        guard !isDemo, wanted != Self.savedWish else { return }
        wanted = Self.savedWish
        reload()
    }

    /// Access may have been changed in System Settings meanwhile.
    func refreshAccess() {
        guard !isDemo, access != Self.currentAccess else { return }
        access = Self.currentAccess
        reload()
    }

    /// The picture of the one contact with this number.
    func photo(for number: String) async -> NSImage? {
        guard !isDemo, isOn, let id = directory.contactID(for: number) else { return nil }
        let data = await Task.detached(priority: .userInitiated) {
            try? CNContactStore().unifiedContact(withIdentifier: id, keysToFetch: [CNContactThumbnailImageDataKey as CNKeyDescriptor]).thumbnailImageData
        }.value
        return data.flatMap(NSImage.init(data:))
    }

    /// Demo mode: the real contacts are never read.
    func loadDemo() {
        isDemo = true
        access = .allowed
        wanted = false
    }

    private static var currentAccess: Access {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .notDetermined: .notAsked
        case .authorized: .allowed
        default: .denied
        }
    }

    private static var savedWish: Bool { UserDefaults.standard.bool(forKey: Prefs.callContacts) }

    private func ask() {
        Task {
            _ = try? await CNContactStore().requestAccess(for: .contacts) // a refusal is an error too: the status tells
            refreshAccess()
        }
    }

    private func reload(after delay: Duration = .zero) {
        observeChanges()
        loading.run { [weak self] isCurrent in
            try? await Task.sleep(for: delay)
            guard let self, isCurrent() else { return }
            var directory = ContactDirectory()
            if self.isOn {
                do {
                    directory = try await Task.detached(priority: .utility) { try Self.read() }.value
                } catch {
                    Log.calls.error("Contacts can't be read: \(LoggableError.describe(error), privacy: .public)")
                }
            }
            guard isCurrent() else { return }
            self.contacts = directory
            self.onChange?()
        }
    }

    private func observeChanges() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            // An iCloud sync sends many in a row: read again once they settle.
            center.addObserver(forName: .CNContactStoreDidChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self, self.isOn { self.reload(after: .seconds(2)) } }
            },
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshAccess() }
            },
        ]
    }

    private nonisolated static func read() throws -> ContactDirectory {
        let keys = [CNContactFormatter.descriptorForRequiredKeys(for: .fullName), CNContactOrganizationNameKey as CNKeyDescriptor,
                    CNContactNicknameKey as CNKeyDescriptor, CNContactPhoneNumbersKey as CNKeyDescriptor]
        var contacts: [ContactDirectory.Contact] = []
        try CNContactStore().enumerateContacts(with: CNContactFetchRequest(keysToFetch: keys)) { contact, _ in
            guard !contact.phoneNumbers.isEmpty else { return }
            let names = [CNContactFormatter.string(from: contact, style: .fullName) ?? "", contact.organizationName, contact.nickname]
            contacts.append(.init(id: contact.identifier, name: names.first { !$0.isEmpty } ?? "",
                                  numbers: contact.phoneNumbers.map(\.value.stringValue)))
        }
        return ContactDirectory(contacts, region: Locale.current.region?.identifier)
    }
}
