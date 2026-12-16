import Foundation
import CGtk
import GalaxyCore

/// The phone keeps one session per computer: a second instance would keep knocking the first off.
/// Opened in place, never rewritten: a replaced file would be a new lock. Held until exit.
func takeLock() throws {
    let lock = open(Files.lock.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw GalaxyError.rejected("Galaxy Connect è già in esecuzione.") }
}

/// Signs in with the Samsung account in the browser and saves the profile.
func signIn() async throws -> AccountProfile {
    let address = try BlueZ().address()
    try registerCallbackHandler()
    let profile = try await samsungAccount().signIn(bluetoothAddress: address, browser: browser, status: { log($0) })
    try Files.write(try JSONEncoder().encode(profile), to: Files.profile)
    return profile
}

/// The links to every phone and tablet of the account at once, as on the Mac, with the shared
/// clipboard, until `stop()`. One Bluetooth scan and one clipboard watcher serve them all.
final class Link {
    /// Phones first, then tablets.
    let targets: [AccountProfile.Peer]
    /// Main queue. Off: copies are neither sent nor applied.
    var sharing = true
    /// Main queue. Off: only text is shared.
    var images = true
    /// Each copy shared, with the device it came from (nil: this computer). Main queue.
    var onShared: ((Clipboard.Copy, String?) -> Void)?
    /// A phone's hotspot credentials, after `requestHotspot`. Main queue.
    var onHotspot: ((AccountProfile.Peer, AutoHotspot.Credentials) -> Void)?
    /// A device's battery percentage, from its status replies; nil when Auto Hotspot is off. Main queue.
    var onBattery: ((AccountProfile.Peer, Int?) -> Void)?
    private let phones: [Phone]
    private let bluez: BlueZ
    private var watcher: Process?
    /// The latest text a device put on the clipboard: it comes back through the watcher, and is
    /// not sent on to the other devices (the Mac doesn't forward one device's copy to the others).
    private var applied: String?

    /// `device` narrows the choice by name. `onLinked` runs on the main queue.
    init(device: String?, onLinked: @escaping (AccountProfile.Peer, Bool) -> Void = { _, _ in }) async throws {
        guard var profile = Files.loadProfile() else { throw GalaxyError.rejected("Prima accedi con l'account Samsung.") }
        bluez = try BlueZ()
        // Keys expire: renew them and the device list, as the Mac app does at launch. The name too:
        // older versions registered "Galaxy Connect (<name>)", and a new one is set in General.
        do {
            profile = try await samsungAccount().refresh(bluetoothAddress: try bluez.address(), rename: true)
            try Files.write(try JSONEncoder().encode(profile), to: Files.profile)
        } catch {
            log("Aggiornamento dell'account non riuscito (\(error)); uso le chiavi salvate.")
        }
        try profile.validate()
        // Only phones and tablets run the continuity service; computers and monitors in the account don't.
        let kind = { (peer: AccountProfile.Peer) in ["phone", "tablet", "tab"].firstIndex(of: peer.deviceType?.lowercased() ?? "") }
        let peers = profile.peers.filter { kind($0) != nil && device.map($0.name.localizedCaseInsensitiveContains) != false }
        guard !peers.isEmpty else { throw GalaxyError.rejected("Nessun telefono o tablet nell'account con questo nome.") }
        targets = peers.filter { kind($0) == 0 } + peers.filter { kind($0) != 0 }
        phones = try targets.map { try Phone(profile: profile, target: $0) }
        for stale in bluez.linked where Advertisement.decode(stale.data, fingerprint: profile.accountFingerprint ?? Data()) != nil {
            bluez.disconnect(stale.address)
        }
        for phone in phones {
            let target = phone.target
            phone.onUnlinked = bluez.disconnect
            phone.onLinked = { onLinked(target, $0) }
            phone.onHotspot = { [unowned self] in onHotspot?(target, $0) }
            phone.onBattery = { [unowned self] in onBattery?(target, $0) }
            phone.onClip = { [unowned self] text in
                guard sharing else { return }
                applied = text
                Clipboard.set(text)
                onShared?(.text(text), target.name)
            }
            // Images coming back are skipped by the watcher itself.
            phone.onImage = { [unowned self] data, name in
                guard sharing, images else { return }
                Clipboard.set(image: data, name: name)
                onShared?(.image(data, name: name), target.name)
            }
        }
        watcher = Clipboard.watch { [unowned self] copy in
            guard sharing else { return }
            switch copy {
            case .text(let text):
                if text == applied { applied = nil; return }
                phones.forEach { $0.copied(text) }
            case .image(let data, let name):
                guard images else { return }
                phones.forEach { $0.copied(image: data, name: name) }
            }
            onShared?(copy, nil)
        }
        try bluez.scan { [phones] sighting in DispatchQueue.main.async { phones.forEach { $0.sighted(sighting) } } }
        log("Cerco \(targets.map(\.name).joined(separator: ", "))…")
    }

    /// Main queue. False when that phone is not linked.
    func requestHotspot(from peer: AccountProfile.Peer) -> Bool {
        phones.first { $0.target.address == peer.address }?.requestHotspot() ?? false
    }

    /// Closes the links so the next run finds the devices free. Main queue.
    func stop() {
        // SIGKILL: the watcher inherits a blocked SIGTERM from the thread that spawned it.
        if let watcher { kill(watcher.processIdentifier, SIGKILL) }
        watcher = nil
        phones.forEach { $0.stop() }
    }
}

/// Stops `link` (when there is one) and exits on Ctrl+C or a stop from the system.
/// Call after starting child processes: they inherit ignored signals.
func exitOnSignals(_ link: @escaping () -> Link?) -> [DispatchSourceSignal] {
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    return [SIGINT, SIGTERM].map { number in
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        source.setEventHandler { link()?.stop(); exit(0) }
        source.resume()
        return source
    }
}

/// Debugging: GALAXY_SNAPSHOT=file.png [GALAXY_PAGE=general] saves the window as a picture and quits.
/// GALAXY_ONBOARDING=welcome|account|demo shows the onboarding at that step.
/// GALAXY_PANEL=1 saves the tray panel instead, opened as if the icon at the bottom right were clicked.
private func snapshot(_ window: MainWindow?, _ store: Store?, _ panel: TrayPanel?) {
    guard let path = ProcessInfo.processInfo.environment["GALAXY_SNAPSHOT"], let window, let store else { return }
    if let name = ProcessInfo.processInfo.environment["GALAXY_PAGE"],
       let page = Page.allCases.first(where: { "\($0)" == name }) { store.page = page }
    window.present()
    if let name = ProcessInfo.processInfo.environment["GALAXY_ONBOARDING"],
       let step = Onboarding.Step.allCases.first(where: { "\($0)" == name }) {
        store.showOnboarding()
        window.onboarding?.go(to: step)
    }
    if ProcessInfo.processInfo.environment["GALAXY_SHEET"] != nil { window.show(.devices, device: store.devices.first) }
    if ProcessInfo.processInfo.environment["GALAXY_PANEL"] != nil {
        // Alone, as after a click on the icon: the main window taking focus would close it.
        gtk_widget_set_visible(window.window, 0)
        panel?.toggle(x: 1900, y: 1060)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
        let saved = gc_save_png(ProcessInfo.processInfo.environment["GALAXY_PANEL"] != nil ? panel!.window : window.window, path)
        if saved == 0 { log("Snapshot non salvato, pannello visibile: \(gtk_widget_get_visible(panel?.window))") }
        store.stop()
        exit(0)
    }
}

/// The desktop app: the tray icon, the main window and the link, in GTK's loop on the main thread.
enum App {
    static func run() -> Never {
        gc_attach_main_queue()
        // X11 window class: matches StartupWMClass in the desktop entries.
        g_set_prgname(appID)
        // The entry that gives notifications and the window their name and icon, kept pointing here.
        do { try registerCallbackHandler() } catch { log("Voce del desktop non registrata: \(error)") }
        let app = gtk_application_new(appID, GApplicationFlags(rawValue: 0))!
        var store: Store?
        var window: MainWindow?
        var tray: Tray?
        var panel: TrayPanel?
        var signals: [DispatchSourceSignal] = []
        var launched = false
        on(app, "startup") {
            gc_load_css(Style.css)
            // Stays alive with no window open, in the tray like the Mac's menu bar item.
            g_application_hold(cast(app))
            let model = Store()
            store = model
            window = MainWindow(app: app, store: model)
            do {
                let icon = try Tray()
                let popup = TrayPanel(app: app, store: model, main: window!)
                icon.onActivate = { x, y in popup.toggle(x: x, y: y) }
                panel = popup
                model.observe {
                    let linked = model.linkedDevices.map(\.name)
                    icon.connected = !linked.isEmpty
                    icon.tooltip = linked.isEmpty ? "Nessun dispositivo collegato" : "Collegato a \(linked.joined(separator: ", "))"
                    icon.playerName = model.mediaPeer?.name ?? "Galaxy Connect"
                    icon.player = model.media.map(\.nowPlaying).flatMap { $0.isEmpty ? nil : $0 }
                }
                tray = icon
            } catch {
                log("Icona nell'area di notifica non disponibile: \(error)")
            }
            signals = exitOnSignals { model.link }
        }
        // At launch, and when Galaxy Connect is opened again while running.
        on(app, "activate") {
            defer { launched = true }
            guard let store, launched || store.settings.openWindowAtLaunch || store.onboarding || tray == nil else { return }
            window?.present()
            snapshot(window, store, panel)
        }
        let status = g_application_run(cast(app), 0, nil)
        withExtendedLifetime((store, window, tray, panel, signals)) {}
        store?.stop()
        exit(status)
    }
}
