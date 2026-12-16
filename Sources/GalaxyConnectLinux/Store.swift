import Foundation
import GalaxyCore
import CGtk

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
    /// The welcome: nil never started (older files), false started but not finished, true done.
    var onboardingDone: Bool?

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
    /// Addresses of the devices whose session is up.
    private(set) var linked: Set<String> = []
    /// Why there is no link (no Bluetooth, another instance…), shown on the Devices page.
    private(set) var linkError: String?
    private(set) var clips: [ClipItem] = []
    enum Hotspot: Equatable {
        case idle, requesting, joining(ssid: String), failed(String)
        /// `active` is NetworkManager's active connection, for leaving it.
        case joined(ssid: String, active: String)
    }
    /// One phone's hotspot at a time: `hotspotPeer`'s.
    private var hotspot = Hotspot.idle
    private var hotspotPeer: AccountProfile.Peer?
    /// Each linked device's battery percentage, once it has answered a status request.
    private var batteries: [String: Int] = [:]
    /// Devices that answer commands but not status requests: Auto Hotspot is off.
    private var needsAutoHotspot: Set<String> = []
    /// Devices warned for the current low-battery crossing; rearmed at `batteryRearm`.
    private var batteryWarned: Set<String> = []
    /// Bumped by every hotspot action: only the newest may write `hotspot`.
    private var hotspotGeneration = 0
    var page = Page.devices { didSet { changed() } }
    /// The welcome and walkthrough cover the main window (the Mac's OnboardingView).
    private(set) var onboarding = false
    private var signInTask: Task<Void, Never>?

    init() {
        loadAccount()
        if case .signedIn = account { connect() }
        // As on the Mac: whoever never started it and is not signed in, or left it half way.
        let signedIn = if case .signedIn = account { true } else { false }
        onboarding = settings.onboardingDone == false || (settings.onboardingDone == nil && !signedIn)
    }

    private func changed() {
        applyMedia()
        observers.forEach { $0() }
    }

    private func loadAccount() {
        do {
            let credentials = try KeyringCredentialStore().load()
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
        linked = []
        try? KeyringCredentialStore().delete()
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
                let link = try await Link(device: nil) { [weak self] peer, linked in
                    guard let self else { return }
                    let id = peer.address.description
                    if linked != self.linked.contains(id), settings.notifyConnections {
                        notify(peer.name, linked ? "Collegato a questo computer." : "Scollegato.")
                    }
                    if linked { self.linked.insert(id) } else { self.linked.remove(id) }
                    if !linked { batteries[id] = nil; needsAutoHotspot.remove(id) }
                    // Joining or joined: the Wi-Fi connection outlives the Bluetooth link, so only a pending ask or an error is dropped.
                    if !linked, hotspotPeer?.address == peer.address {
                        switch hotspot {
                        case .joining, .joined: break
                        case .idle, .requesting, .failed: hotspotGeneration += 1; hotspot = .idle
                        }
                    }
                    changed()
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
        link.onHotspot = { [weak self] peer, credentials in self?.joinHotspot(credentials, from: peer) }
        link.onBattery = { [weak self] peer, battery in self?.batteryChanged(battery, of: peer) }
        // The profile was refreshed on connect: its device list may have changed.
        loadAccount()
        changed()
    }

    /// Stops the link before the process exits.
    func stop() { link?.stop() }

    func isLinked(_ peer: AccountProfile.Peer) -> Bool { linked.contains(peer.address.description) }

    /// Being looked for: in the link, not linked yet.
    func isSearching(_ peer: AccountProfile.Peer) -> Bool {
        !isLinked(peer) && link?.targets.contains { $0.address == peer.address } == true
    }

    /// The linked devices, the preferred one first.
    var linkedDevices: [AccountProfile.Peer] {
        let all = (link?.targets ?? []).filter(isLinked)
        return all.filter { $0.address.description == settings.defaultDeviceID } + all.filter { $0.address.description != settings.defaultDeviceID }
    }

    /// The Mac's `preferredDevice`, for features that need one device when none is named:
    /// the default device if linked, else the first linked, phones first.
    var preferredDevice: AccountProfile.Peer? { linkedDevices.first }

    func battery(_ peer: AccountProfile.Peer) -> Int? { batteries[peer.address.description] }
    func batteryNeedsAutoHotspot(_ peer: AccountProfile.Peer) -> Bool { needsAutoHotspot.contains(peer.address.description) }

    // MARK: Hotspot

    /// `peer`'s hotspot state; idle while another phone's is in use.
    func hotspot(for peer: AccountProfile.Peer) -> Hotspot { hotspotPeer?.address == peer.address ? hotspot : .idle }

    /// Asks a linked phone to turn its hotspot on; its credentials then arrive through `onHotspot`.
    /// Another phone's hotspot is left first: one at a time.
    func connectToHotspot(_ peer: AccountProfile.Peer) {
        guard hotspot(for: peer) != .requesting else { return }
        if hotspotPeer?.address != peer.address { disconnectHotspot() }
        hotspotPeer = peer
        hotspotGeneration += 1
        let mine = hotspotGeneration
        guard link?.requestHotspot(from: peer) == true else { return setHotspot(.failed("Il telefono non è collegato.")) }
        setHotspot(.requesting)
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
            guard self.hotspotGeneration == mine, self.hotspot == .requesting else { return }
            self.setHotspot(.failed("Il telefono non ha risposto. Controlla che l'hotspot automatico sia attivo."))
        }
    }

    /// Leaves the phone's network. The phone turns its hotspot off by itself once nothing uses it.
    func disconnectHotspot() {
        hotspotGeneration += 1
        if case .joined(_, let active) = hotspot { DispatchQueue.global().async { NetworkManager.leave(active) } }
        setHotspot(.idle)
    }

    private func joinHotspot(_ credentials: AutoHotspot.Credentials, from peer: AccountProfile.Peer) {
        // Only an answer we are waiting for: after the timeout the user was told it failed.
        guard hotspot(for: peer) == .requesting else { return log("Hotspot: risposta del telefono arrivata dopo l'attesa, ignorata.") }
        hotspotGeneration += 1
        let mine = hotspotGeneration
        guard credentials.usable, let ssid = credentials.ssid, let password = credentials.password else {
            return setHotspot(.failed(credentials.mhsfailed_reason == -6
                ? "Attiva \"Hotspot automatico\" sul telefono: Impostazioni > Connessioni > Hotspot mobile e tethering."
                : "Il telefono non ha attivato l'hotspot."))
        }
        setHotspot(.joining(ssid: ssid))
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try NetworkManager.join(ssid: ssid, password: password) }
            DispatchQueue.main.async {
                guard self.hotspotGeneration == mine else {
                    // Switched off while joining: don't stay on the phone's network.
                    if case .success(let active) = result, self.hotspot == .idle { DispatchQueue.global().async { NetworkManager.leave(active) } }
                    return
                }
                switch result {
                case .success(let active): self.setHotspot(.joined(ssid: ssid, active: active))
                case .failure(let error):
                    log("Hotspot: \(error)")
                    self.setHotspot(.failed(String(describing: error)))
                }
            }
        }
    }

    private func setHotspot(_ state: Hotspot) {
        hotspot = state
        changed()
    }

    // MARK: Low battery

    /// The Mac's thresholds: notify once at or below `batteryLow` (also when the link comes up
    /// already low), again only after charging to `batteryRearm`.
    static let batteryLow = 20
    static let batteryRearm = 25

    private func batteryChanged(_ now: Int?, of peer: AccountProfile.Peer) {
        let id = peer.address.description
        batteries[id] = now
        if now == nil { needsAutoHotspot.insert(id) } else { needsAutoHotspot.remove(id) }
        guard let now else { return changed() }
        if now >= Self.batteryRearm { batteryWarned.remove(id) }
        else if now <= Self.batteryLow, !batteryWarned.contains(id), settings.notifyBattery {
            batteryWarned.insert(id)
            notify("\(peer.name): batteria al \(now)%", "Mettilo in carica.")
        }
        changed()
    }

    // MARK: Media control

    /// One linked phone's player, while its switch is on: the preferred one's, else the first with it on.
    private(set) var media: PhoneMediaController?
    private(set) var mediaPeer: AccountProfile.Peer?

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
        let peer = linkedDevices.first(where: mediaOn)
        guard peer?.address != mediaPeer?.address || media == nil else { return }
        media?.stop()
        media = nil
        mediaPeer = peer
        guard let peer else { return }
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
        if case .image = copy, let source, settings.notifyImages {
            notify("Immagine da \(source)", "È negli appunti: incollala con Ctrl+V.")
        }
        changed()
    }

    /// A desktop notification; GIO sends it through the desktop's notification service.
    private func notify(_ title: String, _ body: String) {
        guard let app = g_application_get_default() else { return }
        let notification = g_notification_new(title)
        g_notification_set_body(notification, body)
        g_application_send_notification(app, nil, notification)
        g_object_unref(raw(notification))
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

    // MARK: Onboarding

    func showOnboarding() {
        onboarding = true
        changed()
    }

    /// Past the welcome: quitting before Fine shows it again at the next launch.
    func beginOnboarding() {
        if settings.onboardingDone != false { update { $0.onboardingDone = false } }
    }

    func finishOnboarding() {
        onboarding = false
        page = .devices
        update { $0.onboardingDone = true }
    }

    func resetSettings() {
        settings = Settings()
        settings.save()
        link?.sharing = settings.clipboard
        link?.images = settings.clipboardImages
        changed()
    }
}
