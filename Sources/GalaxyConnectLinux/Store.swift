import Foundation
import GalaxyCore

/// Preferences saved between runs: the Mac's `Prefs`, for what exists on Linux.
struct Settings: Codable, Equatable {
    var clipboard = true
    var clipboardImages = true
    var clipboardHistory = 5
    /// 0 system, 1 light, 2 dark (the Mac's Appearance order).
    var appearance = 0
    var openWindowAtLaunch = true
    var notifyConnections = false
    var notifyImages = false
    var notifyBattery = false
    var notifyMissedCalls = false
    var deviceName = ""
    var defaultDeviceID: String?
    /// Addresses of the phones whose media control switch is on. Optional: older files lack it.
    var phoneMedia: [String]?

    static func load() -> Settings {
        (try? Data(contentsOf: Files.settings)).flatMap { try? JSONDecoder().decode(Settings.self, from: $0) } ?? Settings()
    }

    func save() { try? Files.write(try JSONEncoder().encode(self), to: Files.settings) }
}

/// The pages of the main window, in sidebar order (the Mac's `Page`).
enum Page: Int, CaseIterable {
    case devices, general, clipboard, calls, buds, about

    var title: String {
        switch self {
        case .general: "Generale"
        case .devices: "Dispositivi"
        case .clipboard: "Appunti"
        case .calls: "Chiamate"
        case .buds: "Buds"
        case .about: "Informazioni"
        }
    }

    /// The freedesktop icon closest to the Mac's SF Symbol.
    var icon: String {
        switch self {
        case .general: "emblem-system-symbolic"
        case .devices: "phone-symbolic"
        case .clipboard: "edit-paste-symbolic"
        case .calls: "call-start-symbolic"
        case .buds: "audio-headphones-symbolic"
        case .about: "help-about-symbolic"
        }
    }

    var badge: String? { self == .calls || self == .buds ? "Beta" : nil }
    static let features: [Page] = [.clipboard, .calls, .buds]
}

/// One entry of the clipboard history.
struct ClipItem {
    let id = UUID()
    var content: Clipboard.Copy
    /// The device it was copied on (nil: this computer).
    var source: String?
    var receivedAt = Date()

    var title: String {
        switch content {
        case .text(let text): text.trimmingCharacters(in: .whitespacesAndNewlines)
        case .image(_, let name): name
        }
    }
}

/// Everything the window shows, and the actions it offers. Main queue; `onChange` redraws.
final class Store {
    enum Account: Equatable { case signedOut, signingIn(String), signedIn(login: String), unreadable(String) }

    private var observers: [() -> Void] = []
    /// `action` runs on every change.
    func observe(_ action: @escaping () -> Void) { observers.append(action) }
    private(set) var settings = Settings.load()
    private(set) var account = Account.signedOut
    private(set) var accountError: String?
    private(set) var devices: [AccountProfile.Peer] = []
    private(set) var link: Link?
    private(set) var linked = false
    /// Why there is no link (no Bluetooth, another instance…), shown on the Devices page.
    private(set) var linkError: String?
    private(set) var clips: [ClipItem] = []
    var page = Page.devices { didSet { changed() } }
    private var signInTask: Task<Void, Never>?

    init() {
        loadAccount()
        if case .signedIn = account { connect() }
    }

    private func changed() {
        applyMedia()
        observers.forEach { $0() }
    }

    private func loadAccount() {
        do {
            let credentials = try FileCredentialStore().load()
            if let credentials, let profile = Files.loadProfile() {
                account = .signedIn(login: credentials.loginID)
                devices = profile.peers.filter { ["phone", "tablet", "tab"].contains($0.deviceType?.lowercased() ?? "") }
            } else {
                account = .signedOut
                devices = []
            }
        } catch {
            account = .unreadable(String(describing: error))
        }
    }

    // MARK: Account

    func signIn() {
        accountError = nil
        account = .signingIn("Accedi nella pagina Samsung che si è aperta nel browser.")
        changed()
        signInTask = Task {
            do {
                _ = try await GalaxyConnectLinux.signIn()
                DispatchQueue.main.async {
                    self.loadAccount()
                    self.changed()
                    self.connect()
                }
            } catch {
                DispatchQueue.main.async {
                    guard case .signingIn = self.account else { return }
                    self.account = .signedOut
                    self.accountError = "Accesso non riuscito: \(error)"
                    self.changed()
                }
            }
        }
    }

    func cancelSignIn() {
        signInTask?.cancel()
        signInTask = nil
        account = .signedOut
        changed()
    }

    func signOut() {
        link?.stop()
        link = nil
        linked = false
        try? FileCredentialStore().delete()
        try? Files.remove(Files.profile)
        loadAccount()
        changed()
    }

    // MARK: Link

    private func connect() {
        guard link == nil else { return }
        linkError = nil
        Task {
            do {
                // The lock is taken once and held: the phone keeps one session per computer.
                try Store.lock()
                let link = try await Link(device: nil) { [weak self] linked in
                    self?.linked = linked
                    self?.changed()
                }
                DispatchQueue.main.async { self.adopt(link) }
            } catch {
                DispatchQueue.main.async {
                    self.linkError = String(describing: error)
                    self.changed()
                }
            }
        }
    }

    private static var locked = false
    private static func lock() throws {
        guard !locked else { return }
        try takeLock()
        locked = true
    }

    private func adopt(_ link: Link) {
        self.link = link
        link.sharing = settings.clipboard
        link.images = settings.clipboardImages
        link.onShared = { [weak self] copy, source in self?.record(copy, source: source) }
        // The profile was refreshed on connect: its device list may have changed.
        loadAccount()
        changed()
    }

    /// Stops the link before the process exits.
    func stop() { link?.stop() }

    var linkedDevice: AccountProfile.Peer? { linked ? link?.target : nil }

    // MARK: Media control

    /// The linked phone's player, while its switch is on.
    private(set) var media: PhoneMediaController?

    func mediaOn(_ peer: AccountProfile.Peer) -> Bool { settings.phoneMedia?.contains(peer.address.description) == true }

    func setMedia(_ on: Bool, for peer: AccountProfile.Peer) {
        update { settings in
            var list = (settings.phoneMedia ?? []).filter { $0 != peer.address.description }
            if on { list.append(peer.address.description) }
            settings.phoneMedia = list
        }
    }

    /// The AVRCP channel lives only while the continuity link is up, as on the Mac.
    private func applyMedia() {
        guard let peer = linkedDevice, mediaOn(peer) else {
            media?.stop()
            media = nil
            return
        }
        guard media == nil else { return }
        let controller = PhoneMediaController(address: peer.address)
        controller.onChange = { [weak self] in self?.changed() }
        media = controller
    }

    // MARK: Clipboard

    private func record(_ copy: Clipboard.Copy, source: String?) {
        // What we wrote ourselves comes back as a local copy: one entry is enough.
        if let last = clips.first, Self.same(last.content, copy) { return }
        clips.insert(ClipItem(content: copy, source: source), at: 0)
        clips = Array(clips.prefix(10))
        changed()
    }

    private static func same(_ a: Clipboard.Copy, _ b: Clipboard.Copy) -> Bool {
        switch (a, b) {
        case (.text(let x), .text(let y)): x == y
        case (.image(let x, _), .image(let y, _)): x == y
        default: false
        }
    }

    func copyAgain(_ clip: ClipItem) {
        switch clip.content {
        case .text(let text): Clipboard.set(text)
        case .image(let data, let name): Clipboard.set(image: data, name: name)
        }
    }

    func removeClip(_ clip: ClipItem) {
        clips.removeAll { $0.id == clip.id }
        changed()
    }

    func clearClips() {
        clips = []
        changed()
    }

    // MARK: Settings

    func update(_ change: (inout Settings) -> Void) {
        var new = settings
        change(&new)
        guard new != settings else { return }
        settings = new
        settings.save()
        link?.sharing = settings.clipboard
        link?.images = settings.clipboardImages
        changed()
    }

    func resetSettings() {
        settings = Settings()
        settings.save()
        link?.sharing = settings.clipboard
        link?.images = settings.clipboardImages
        changed()
    }
}
