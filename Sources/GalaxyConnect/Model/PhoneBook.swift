import Crypto
import Foundation
import GalaxyCore

/// The phone's contacts, to show who is calling by name. Off until the user turns it on: the phone then asks
/// its owner. A copy stays on this Mac, encrypted, and is read again over Bluetooth about once a day, never
/// during a call. Turning it off or signing out deletes the copy. Names and numbers are never logged.
@MainActor @Observable
final class PhoneBook {
    enum Problem: Equatable {
        case notPaired
        case refused
        case locked
        case unsupported
        case noAnswer
    }

    /// The switch on the Calls page.
    private(set) var isOn = savedPhone != nil
    private(set) var isReading = false
    private(set) var problem: Problem?
    /// How many contacts the copy has, and when it was read.
    private(set) var summary: (count: Int, readAt: Date)?
    /// The phone whose contacts are used.
    private(set) var phone: Device?
    private(set) var directory = ContactDirectory()

    /// The names changed: a call that is ringing may have one now.
    @ObservationIgnored var onChange: (() -> Void)?
    /// Whether there is a call on this Mac: the contacts are read later.
    @ObservationIgnored var isCalling: () -> Bool = { false }
    /// Whether something else uses the Bluetooth classic link to the phone (Media control).
    @ObservationIgnored var sharesLink: (_ phone: String) -> Bool = { _ in false }

    private static let freshness: TimeInterval = 24 * 3600
    /// Between attempts nobody asked for.
    private static let retryPause: TimeInterval = 3600
    private static let checkInterval: TimeInterval = 15 * 60
    /// Lets the continuity link and Media control settle before using Bluetooth classic.
    private static let settling: Duration = .seconds(20)

    @ObservationIgnored private var isDemo = false
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var reader: PhoneBookReader?
    @ObservationIgnored private var lastAttempt: Date?
    @ObservationIgnored private let settle = LatestTask()
    @ObservationIgnored private let indexing = LatestTask()
    @ObservationIgnored private var timer: Timer?

    // MARK: From the app

    /// The phone it was turned on for.
    private static var savedPhone: String? { UserDefaults.standard.string(forKey: Prefs.callPhoneBook) }

    /// The account's phone, or its link went up or down. Nil: the account has none.
    func setPhone(_ device: Device?) {
        guard !isDemo else { return }
        let wasConnected = phone?.connected == true && phone?.id == device?.id
        phone = device
        if device?.connected != true { reader?.cancel() }
        guard isOn else { return }
        // Another phone would ask its owner out of the blue: off, until the user turns it on for that one.
        guard let device, device.id == Self.savedPhone else { return setOn(false) }
        if !loaded { load(for: device.id) }
        startChecking()
        if device.connected, !wasConnected { checkSoon() }
    }

    func setOn(_ on: Bool) {
        guard !isDemo else { return isOn = on }
        guard !on || phone != nil else { return }
        isOn = on
        UserDefaults.standard.set(on ? phone?.id : nil, forKey: Prefs.callPhoneBook)
        if on {
            loaded = true
            startChecking()
            readNow()
        } else {
            stop()
        }
    }

    /// Turning it on, or the button beside the switch.
    func readNow() {
        guard !isDemo else { return }
        forgetRefusal()
        problem = nil
        read()
    }

    /// Signed out: the contacts belong to the account's phone.
    func signedOut() {
        setOn(false)
        phone = nil
    }

    /// The preferences were reset (General): off, as at first.
    func preferenceReset() { setOn(false) }

    /// A call is ringing: Bluetooth is left alone. The contacts are read after it.
    func callRinging() { reader?.cancel() }

    // MARK: Reading

    private func startChecking() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.readIfOld() }
        }
        timer?.tolerance = 60
    }

    private func checkSoon() {
        settle.run { [weak self] isCurrent in
            try? await Task.sleep(for: Self.settling)
            if isCurrent() { self?.readIfOld() }
        }
    }

    private func readIfOld() {
        // Asking again after a refusal would put another request on the phone: only the user does that.
        guard isOn, !UserDefaults.standard.bool(forKey: Prefs.callPhoneBookRefused) else { return }
        if let readAt = summary?.readAt, abs(readAt.timeIntervalSinceNow) < Self.freshness { return }
        if let lastAttempt, abs(lastAttempt.timeIntervalSinceNow) < Self.retryPause { return }
        read()
    }

    private func read() {
        guard isOn, !isReading, !isCalling(), let phone, phone.connected else { return }
        lastAttempt = .now
        let id = phone.id
        isReading = true
        Task {
            defer {
                isReading = false
                reader = nil
            }
            do {
                let reader = try PhoneBookReader(address: id)
                self.reader = reader
                let cards = try await reader.read(keepsLink: { sharesLink(id) })
                let contacts = await Task.detached(priority: .utility) { VCard.contacts(from: cards) }.value
                guard isOn, self.phone?.id == id else { return }
                Log.link.info("Phone book: read \(contacts.count, privacy: .public) contacts")
                problem = nil
                let copy = PhoneBookCopy(device: id, readAt: .now, contacts: contacts)
                use(copy)
                save(copy)
            } catch is CancellationError {
                lastAttempt = nil // a call, or the phone went away: tried again at the next check
            } catch {
                Log.link.info("Phone book: not read (\(String(describing: error), privacy: .public))") // one of the cases below: no private data
                guard isOn, self.phone?.id == id else { return }
                failed(error)
            }
        }
    }

    private func failed(_ error: Error) {
        switch error {
        case PhoneBookReader.Failure.notPaired: problem = .notPaired
        case PhoneBookReader.Failure.unsupported: problem = .unsupported
        case PhoneBookSession.Failure.locked: problem = .locked
        case PhoneBookSession.Failure.refused:
            problem = .refused
            UserDefaults.standard.set(true, forKey: Prefs.callPhoneBookRefused)
            erase() // what the phone no longer gives isn't kept either
        default: problem = .noAnswer
        }
    }

    private func forgetRefusal() { UserDefaults.standard.removeObject(forKey: Prefs.callPhoneBookRefused) }

    private func stop() {
        settle.cancel()
        reader?.cancel()
        timer?.invalidate()
        timer = nil
        lastAttempt = nil
        problem = nil
        forgetRefusal()
        erase()
    }

    // MARK: The copy on this Mac

    private static let file = PhoneBookFile(url: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Galaxy Connect/phone-book"))
    private static let keyAccount = "phone-book-key"

    private func load(for device: String) {
        loaded = true
        if UserDefaults.standard.bool(forKey: Prefs.callPhoneBookRefused) { problem = .refused }
        KeychainHandoffSupport.takeBackOnce()
        // Never makes macOS ask for a password: a copy whose key isn't readable is simply read again from the phone.
        guard let key = KeychainHandoffStore().readWithoutAsking(Self.keyAccount),
              let copy = Self.file.load(key: SymmetricKey(data: key)), copy.device == device else { return }
        use(copy)
    }

    private func save(_ copy: PhoneBookCopy) {
        KeychainHandoffSupport.takeBackOnce()
        // A new key each time: the old one may belong to another build of the app.
        let key = SymmetricKey(size: .bits256)
        let status = Keychain.store(key.withUnsafeBytes { Data($0) }, account: Self.keyAccount)
        do {
            guard status == errSecSuccess else { throw GalaxyError.rejected("Keychain \(status)") }
            try Self.file.save(copy, key: key)
        } catch {
            // Used until the app quits, then read again.
            Self.file.delete()
            Log.link.error("Phone book: copy not saved: \(LoggableError.describe(error), privacy: .public)")
        }
    }

    private func use(_ copy: PhoneBookCopy) {
        summary = (copy.contacts.count, copy.readAt)
        indexing.run { [weak self] isCurrent in
            let region = Locale.current.region?.identifier
            let directory = await Task.detached(priority: .utility) { ContactDirectory(copy.contacts, region: region) }.value
            guard let self, isCurrent() else { return }
            self.directory = directory
            self.onChange?()
        }
    }

    private func erase() {
        indexing.cancel()
        directory = ContactDirectory()
        summary = nil
        Self.file.delete()
        _ = Keychain.delete(Self.keyAccount)
    }

    /// Made-up contacts for screenshots; no phone is asked and nothing is saved.
    func loadDemo(phone: Device?) {
        isDemo = true
        isOn = true
        self.phone = phone
        summary = (248, .now.addingTimeInterval(-3 * 3600))
        directory = ContactDirectory([.init(id: "demo", name: "Alex Morgan", numbers: ["(202) 555-0143"])], region: "US")
    }
}
