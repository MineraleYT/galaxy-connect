import SwiftUI
import Observation
import AppKit
import GalaxyCore

/// Pages of the main window, in sidebar order.
enum Page: String, CaseIterable, Identifiable, Hashable {
    case general, devices
    case clipboard, calls, buds
    case about

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .general: "Generale"
        case .devices: "Dispositivi"
        case .clipboard: "Appunti"
        case .calls: "Chiamate"
        case .buds: "Buds"
        case .about: "Informazioni"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .devices: "ipad.and.iphone"
        case .clipboard: "doc.on.clipboard"
        case .calls: "phone"
        case .buds: "earbuds"
        case .about: "info.circle"
        }
    }

    /// Settings that apply to every device. Actions on one device (files, Multi Control,
    /// hotspot, second screen) live on that device's card in Dispositivi.
    static let features: [Page] = [.clipboard, .calls, .buds]

    /// Features whose protocol work is not finished yet. Shown with a badge,
    /// and their pages explain that instead of offering controls that do nothing.
    var inDevelopment: Bool { false }

    var badge: LocalizedStringKey? {
        if self == .calls || self == .buds { return "Beta" }
        return inDevelopment ? "Presto" : nil
    }
}

/// A Galaxy device registered to the signed-in account.
struct Device: Identifiable, Hashable {
    enum Kind: String { case phone, tablet, pc, buds, other }
    let id: String
    var name: String
    var model: String?
    var kind: Kind
    var battery: Int?
    var connected: Bool
    var softwareVersion: String?

    init(id: String, name: String, model: String? = nil, kind: Kind, battery: Int? = nil, connected: Bool = false, softwareVersion: String? = nil) {
        self.id = id
        self.name = name
        self.model = model
        self.kind = kind
        self.battery = battery
        self.connected = connected
        self.softwareVersion = softwareVersion
    }

    init(peer: AccountProfile.Peer) {
        let kind: Kind = switch peer.deviceType?.lowercased() {
        case "phone": .phone
        case "tablet", "tab": .tablet
        case "pc", "computer": .pc
        default: .other
        }
        self.init(id: peer.address.description, name: peer.name, model: peer.model, kind: kind)
    }
}

/// A web page open on a device that this Mac can continue (Handoff).
struct ContinueSuggestion: Identifiable, Equatable {
    let deviceID: String
    var deviceName: String
    var deviceKind: Device.Kind
    var announcement: Handoff.Announcement
    /// The page, once the device sent it for this announcement.
    var page: URL?
    var opening = false

    var id: String { deviceID }

    var appName: String {
        announcement.app == Handoff.App.samsungInternetBeta ? "Samsung Internet Beta" : "Samsung Internet"
    }

    /// The page's domain without "www.", once known.
    var domain: String? {
        guard let host = page?.host(percentEncoded: false) else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

/// One entry of the shared clipboard history: what was copied, on which device, and when.
struct ClipItem: Identifiable {
    enum Content {
        case text(String, html: String?)
        /// The original bytes, so copying it again gives back the image and not its name.
        case image(Data, name: String)
    }

    let id = UUID()
    var content: Content
    /// The device it was copied on (`nil` means this Mac).
    var source: String?
    var receivedAt: Date
    /// Small preview for image entries, decoded once.
    let thumbnail: NSImage?

    init(content: Content, source: String?, receivedAt: Date = .now) {
        self.content = content
        self.source = source
        self.receivedAt = receivedAt
        if case .image(let data, _) = content, let image = NSImage(data: data) {
            thumbnail = image
        } else {
            thumbnail = nil
        }
    }

    var title: String {
        switch content {
        case .text(let text, _): text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        case .image(_, let name): name
        }
    }

    var isImage: Bool { if case .image = content { true } else { false } }

    /// Puts the entry back on the Mac pasteboard, in its original form.
    func write(to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        switch content {
        case .text(let text, let html):
            pasteboard.setString(text, forType: .string)
            if let html { pasteboard.setString(html, forType: .html) }
        case .image(let data, let name):
            if let thumbnail { pasteboard.writeObjects([thumbnail]) }
            switch (name as NSString).pathExtension.lowercased() {
            case "png": pasteboard.setData(data, forType: .png)
            case "jpg", "jpeg": pasteboard.setData(data, forType: NSPasteboard.PasteboardType("public.jpeg"))
            case "heic": pasteboard.setData(data, forType: NSPasteboard.PasteboardType("public.heic"))
            default: break
            }
        }
    }
}

@MainActor
@Observable
final class AppModel {
    enum Account: Equatable {
        /// Reading the saved account from the Keychain at launch (macOS may be asking for the password).
        case loading
        case signedOut
        case signingIn(String)
        case signedIn(login: String)
    }

    enum Link: Hashable {
        case off
        case searching(String)
        case connected
        case waiting(String)
    }

    var account: Account = .loading
    var isSignedIn: Bool { if case .signedIn = account { true } else { false } }
    var accountError: String?
    var devices: [Device] = []
    /// Clipboard history across all devices, this Mac included. Newest first.
    private(set) var recentClips: [ClipItem] = []
    /// Pages the devices offer to continue here, one per device at most.
    private(set) var continueSuggestions: [ContinueSuggestion] = []
    /// Devices with "Continua app" switched off (it is on by default).
    private(set) var continueAppsOff: Set<String> = Set(UserDefaults.standard.stringArray(forKey: Prefs.continueAppsOff) ?? []) {
        didSet { UserDefaults.standard.set(continueAppsOff.sorted(), forKey: Prefs.continueAppsOff) }
    }
    @ObservationIgnored private var pasteboardTimer: Timer?
    @ObservationIgnored private var seenChangeCount = NSPasteboard.general.changeCount
    var page: Page = .devices
    /// Link state of every phone and tablet; they are all connected at once.
    private(set) var links: [String: Link] = [:]
    /// The device whose panel is open in Dispositivi (like Samsung's sheet after connecting).
    var presentedDeviceID: String?
    /// Which device the Finder mount and Multi Control session belong to.
    private(set) var storageDeviceID: String?
    private(set) var multiControlDeviceID: String?
    var hotspot: HotspotState = .idle
    var remoteMedia: RemoteMediaState = .idle
    var storage: StorageShareController.State = .idle
    var multiControl: MultiControlController.State = .off
    var cameraShare: CameraShareController.State = .off
    private(set) var cameraShareDeviceID: String?
    /// The system camera being fed (else only the preview window works).
    private(set) var webcam: VirtualCamera.Target?
    private(set) var cameraPreviewOpen = false
    var cameraInstall: VirtualCamera.Install = .unknown
    /// The system camera Camera share can feed on this Mac, if any.
    private(set) var webcamAvailable: VirtualCamera.Target?
    var pairedBuds: [BudsController.Buds] = []
    var budsState: BudsController.State = .idle
    var budsID: String? = UserDefaults.standard.string(forKey: Prefs.budsDevice) {
        didSet { UserDefaults.standard.set(budsID, forKey: Prefs.budsDevice); applyBuds() }
    }
    var budsAutoSwitch: Bool = UserDefaults.standard.bool(forKey: Prefs.budsSwitch) {
        didSet { UserDefaults.standard.set(budsAutoSwitch, forKey: Prefs.budsSwitch); applyBuds() }
    }
    var selectedBuds: BudsController.Buds? { pairedBuds.first { $0.id == budsID } ?? pairedBuds.first }

    /// A photo or document scan taken on a device for this Mac.
    enum RemoteMediaState: Equatable {
        case idle
        /// Asked; the device has not opened its camera yet.
        case requesting(RemoteMedia.Kind, deviceID: String)
        /// The camera is open on the device: the user takes the picture there.
        case waiting(RemoteMedia.Kind, deviceID: String)
        case failed(String)

        var deviceID: String? {
            switch self {
            case .requesting(_, let id), .waiting(_, let id): id
            case .idle, .failed: nil
            }
        }
    }

    enum HotspotState: Equatable {
        case idle
        case requesting
        case joining(ssid: String)
        case joined(ssid: String)
        case failed(String)

        var isJoined: Bool { if case .joined = self { true } else { false } }
    }

    @ObservationIgnored private let samsung = SamsungAccount(http: URLSessionHTTPClient(), store: KeychainCredentialStore(),
                                                                       deviceName: { MacName.current })
    @ObservationIgnored private(set) lazy var callsController: CallsController = {
        let controller = CallsController(account: samsung)
        controller.onRing = { [weak self] in
            self?.page = .calls
            NotificationCenter.default.post(name: .showMainWindow, object: nil)
        }
        return controller
    }()
    @ObservationIgnored private let browser = SignInBrowser()
    @ObservationIgnored private var profile: AccountProfile?
    /// One connection per phone and tablet of the account, all live at once.
    @ObservationIgnored private var connections: [String: PhoneConnection] = [:]

    func link(for device: Device) -> Link { links[device.id] ?? .off }

    enum Session: Equatable { case none, connecting, active }

    /// Whether this Mac is actually using the device for something (Multi Control,
    /// its files, second screen). Only then is it drawn docked to the Mac.
    func session(with device: Device) -> Session {
        var connecting = false
        if multiControlDeviceID == device.id {
            switch multiControl {
            case .ready, .controlling: return .active
            case .connecting: connecting = true
            default: break
            }
        }
        if storageDeviceID == device.id {
            switch storage {
            case .mounted: return .active
            case .connecting: connecting = true
            default: break
            }
        }
        if device.kind == .tablet, device.connected {
            switch secondScreen {
            case .streaming: return .active
            case .starting: connecting = true
            default: break
            }
        }
        return connecting ? .connecting : .none
    }

    /// Ends everything this Mac is doing with the device.
    func disconnectAll(from device: Device) {
        if multiControlDeviceID == device.id { disconnectMultiControl() }
        if storageDeviceID == device.id { disconnectStorage() }
        if device.kind == .tablet, secondScreen != .off { stopSecondScreen() }
    }

    /// The device that features like Files and Multi Control use when none is named:
    /// a connected phone first, then a connected tablet.
    var preferredDevice: Device? {
        if let chosen = defaultDeviceID, let device = devices.first(where: { $0.id == chosen && $0.connected }) { return device }
        return devices.first { $0.kind == .phone && $0.connected } ?? devices.first { $0.connected }
    }

    /// The device chosen in General for features that don't name one (nil: automatic).
    var defaultDeviceID: String? = UserDefaults.standard.string(forKey: Prefs.defaultDevice).flatMap { $0.isEmpty ? nil : $0 } {
        didSet { UserDefaults.standard.set(defaultDeviceID ?? "", forKey: Prefs.defaultDevice) }
    }

    // MARK: Low battery

    /// At or below this a notification is posted once (also when the link comes up already low);
    /// it rearms once the device has charged to `batteryRearm`.
    static let batteryLow = 20
    static let batteryRearm = 25
    @ObservationIgnored private var batteryWarned: Set<String> = []

    private func checkLowBattery(_ name: String, id: String, now: Int?) {
        guard let now else { return }
        if now >= Self.batteryRearm { batteryWarned.remove(id); return }
        guard now <= Self.batteryLow, !batteryWarned.contains(id),
              UserDefaults.standard.bool(forKey: Prefs.notifyBattery) else { return }
        batteryWarned.insert(id)
        Notifier.post(title: String(localized: "\(name): batteria al \(now)%"),
                      body: String(localized: "Mettilo in carica."))
    }

    /// The device the menu bar and summaries lead with.
    var primaryDevice: Device? {
        preferredDevice ?? devices.first { $0.kind == .phone } ?? devices.first
    }

    /// The live connection to a device, or to the preferred one.
    private func liveConnection(_ device: Device?) -> (String, PhoneConnection)? {
        guard let device = device ?? preferredDevice, device.connected, let connection = connections[device.id] else { return nil }
        return (device.id, connection)
    }

    #if DEBUG
    /// Research hooks (Research/DebugHooks.swift): the connection to the first device of `kind`.
    func researchConnection(kind: Device.Kind) -> PhoneConnection? {
        devices.first { $0.kind == kind }.flatMap { connections[$0.id] }
    }

    var researchConnections: [PhoneConnection] { Array(connections.values) }
    #endif

    /// The connection to the first connected device of `kind`, else any of that kind.
    private func connection(kind: Device.Kind) -> (PhoneConnection, Bool)? {
        let candidates = devices.filter { $0.kind == kind }.compactMap { device in connections[device.id].map { (device.id, $0) } }
        if let live = candidates.first(where: { links[$0.0] == .connected }) { return (live.1, true) }
        return candidates.first.map { ($0.1, false) }
    }
    @ObservationIgnored private var signInTask: Task<Void, Never>?
    @ObservationIgnored private let joiner = HotspotJoiner()
    @ObservationIgnored private var hotspotTask: Task<Void, Never>?
    @ObservationIgnored private var remoteMediaTimeout: Task<Void, Never>?
    @ObservationIgnored private let buds = BudsController()
    @ObservationIgnored private let storageShare = StorageShareController()
    @ObservationIgnored private let multi = MultiControlController()
    @ObservationIgnored private let camera = CameraShareController()
    @ObservationIgnored private let cameraPreview = CameraPreviewWindow()
    @ObservationIgnored private let virtualCamera = VirtualCamera()
    @ObservationIgnored private var cameraAppsUsing = false
    @ObservationIgnored private let secondScreenController = SecondScreenController()
    var secondScreen: SecondScreenController.State = .off
    /// Whether a tablet is connected (Second screen does not depend on the selection).
    var tabletConnected: Bool { devices.contains { $0.kind == .tablet && $0.connected } }
    /// Whether a Samsung device is plugged into this Mac with a USB cable (Second screen needs one).
    var usbCableAttached = false
    @ObservationIgnored private let usbWatcher = USBWatcher()

    init() {
        if ProcessInfo.processInfo.environment["GALAXY_CONNECT_DEMO"] == "1" {
            loadDemo()
            return
        }
        Task { await restore() }
        #if DEBUG
        installDebugHooks()
        #endif
        refreshBuds()
        watchPasteboard()
        buds.onState = { [weak self] state in self?.budsState = state }
        storageShare.onState = { [weak self] state in self?.storage = state }
        multi.onState = { [weak self] state in self?.multiControl = state }
        camera.onState = { [weak self] state in self?.cameraShare = state }
        camera.onFrame = { [weak self] sample in
            guard let self else { return }
            self.virtualCamera.send(sample)
            if self.cameraPreviewOpen { self.cameraPreview.enqueue(sample) }
        }
        cameraPreview.onClose = { [weak self] in
            guard let self else { return }
            self.cameraPreviewOpen = false
            if self.webcam != nil { self.updateCameraStream() } else { self.camera.stopStreaming() }
        }
        webcamAvailable = virtualCamera.available
        virtualCamera.onInstall = { [weak self] state in
            guard let self else { return }
            self.cameraInstall = state
            if state == .installed { self.refreshWebcam() }
        }
        virtualCamera.onInUse = { [weak self] inUse in
            self?.cameraAppsUsing = inUse
            self?.updateCameraStream()
        }
        secondScreenController.onState = { [weak self] state in self?.secondScreen = state }
        secondScreenController.onStalled = { [weak self] in self?.restartStalledSecondScreen() ?? false }
        usbWatcher.onChange = { [weak self] attached in self?.usbCableAttached = attached }
        usbWatcher.start()
        SMBMount.recover()
    }

    // MARK: Phone files

    func connectStorage(on device: Device? = nil) {
        guard let (id, connection) = liveConnection(device) else {
            storage = .failed(String(localized: "Il dispositivo non è collegato."))
            return
        }
        if storageDeviceID != id, storage != .idle { storageShare.disconnect() }
        storageDeviceID = id
        storageShare.connect(using: connection)
    }

    func disconnectStorage() { storageShare.disconnect() }

    // MARK: Multi Control

    func connectMultiControl(on device: Device? = nil) {
        if isDemo, let device {
            // Demo: pretend to connect, so the hub's animation can be seen.
            multiControlDeviceID = device.id
            multiControl = .connecting
            demoConnection += 1
            let thisConnection = demoConnection
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                // A disconnect and a new connect within 1.5 s start their own wait.
                if demoConnection == thisConnection, multiControlDeviceID == device.id, multiControl == .connecting { multiControl = .ready }
            }
            return
        }
        guard let (id, connection) = liveConnection(device) else {
            multiControl = .failed(String(localized: "Il dispositivo non è collegato."))
            return
        }
        connectMultiControl(using: connection, id: id)
    }

    private func connectMultiControl(using connection: PhoneConnection, id: String?) {
        guard let profile else { return }
        if multiControlDeviceID != id, multiControl != .off { multi.disconnect() }
        multiControlDeviceID = id
        multi.connect(using: connection, local: profile.localAddress, kind: devices.first { $0.id == id }?.kind ?? .phone)
    }

    func disconnectMultiControl() {
        if isDemo { multiControl = .off; return }
        multi.disconnect()
    }

    // MARK: Camera share

    /// Uses the phone's camera: opens the session if needed and shows the preview.
    func startCameraShare(on device: Device? = nil) {
        guard let (id, connection) = liveConnection(device) else {
            cameraShare = .failed(String(localized: "Il dispositivo non è collegato."))
            return
        }
        startCameraShare(using: connection, id: id)
    }

    private func startCameraShare(using connection: PhoneConnection, id: String?) {
        if cameraShareDeviceID != id, camera.isConnected { camera.disconnect() }
        cameraShareDeviceID = id
        if !camera.isConnected { camera.connect(using: connection) }
        // With the system camera installed the phone's camera wakes only while an
        // app uses "Galaxy Camera"; without it, the preview window shows it.
        webcam = virtualCamera.connect() ? virtualCamera.target : nil
        refreshWebcam()
        if webcam != nil { updateCameraStream() } else { showCameraPreview() }
    }

    /// Opens the window with the phone's camera (also while the webcam is in use).
    func showCameraPreview() {
        let name = devices.first { $0.id == cameraShareDeviceID }?.name ?? String(localized: "Telefono")
        cameraPreview.show(title: String(localized: "Fotocamera di \(name)"))
        cameraPreviewOpen = true
        updateCameraStream()
    }

    /// The session may still be opening: the controller remembers the wish and starts once it is ready.
    private func updateCameraStream() {
        guard cameraShareDeviceID != nil else { return }
        // OBS cannot tell us when apps use its camera: with it, the switch alone decides.
        if cameraAppsUsing || cameraPreviewOpen || webcam == .obs { camera.startStreaming() } else { camera.stopStreaming() }
    }

    func stopCameraShare() {
        cameraPreview.close()
        cameraPreviewOpen = false
        virtualCamera.disconnect()
        webcam = nil
        cameraAppsUsing = false
        camera.disconnect()
    }

    /// Looks again for a system camera (OBS's appears once its virtual camera was started).
    func refreshWebcam() { webcamAvailable = virtualCamera.available }

    /// Installs the "Galaxy Camera" camera extension (asks for approval in System Settings).
    func installVirtualCamera() { virtualCamera.activate() }

    // MARK: Second screen

    /// Asks the connected tablet to start Second screen over USB, then streams to it.
    /// (Wi-Fi needs Wi-Fi Direct, which macOS does not offer to apps.)
    func requestSecondScreen() {
        secondScreenRestarted = false
        askForSecondScreen()
    }

    /// Set once a stalled start was retried, so a tablet that never answers fails instead of looping.
    @ObservationIgnored private var secondScreenRestarted = false

    /// After the app quit mid-session the tablet may still be closing the old
    /// session: it takes our SOURCE_READY, then drops it. Stop and ask again, once.
    private func restartStalledSecondScreen() -> Bool {
        guard !secondScreenRestarted, connection(kind: .tablet)?.1 == true else { return false }
        secondScreenRestarted = true
        Log.link.notice("Second screen: tablet did not follow up, asking it again")
        stopSecondScreen()
        secondScreen = .starting(String(localized: "Aspetto il tablet…"))
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, case .starting = self.secondScreen else { return }
            self.askForSecondScreen()
        }
        return true
    }

    private func askForSecondScreen() {
        guard let (connection, connected) = connection(kind: .tablet), connected else {
            secondScreen = .failed(String(localized: "Il tablet non è collegato."))
            return
        }
        guard usbCableAttached else {
            secondScreen = .failed(String(localized: "Collega il tablet al Mac con un cavo USB."))
            return
        }
        let sent = connection.requestSecondScreen(start: true, usb: true)
        Log.link.info("Second screen start requested over USB: \(sent, privacy: .public)")
        guard sent else { return }
        secondScreenController.start(tabletIP: connection.peerIP)
    }

    func stopSecondScreen() {
        secondScreenController.stop()
        connection(kind: .tablet)?.0.requestSecondScreen(start: false, usb: true)
    }

    // MARK: Buds

    func refreshBuds() {
        pairedBuds = BudsController.paired()
        applyBuds()
    }

    private func applyBuds() {
        buds.setAutoSwitch(budsAutoSwitch ? selectedBuds : nil)
    }

    func moveAudioToMac() {
        guard let selected = selectedBuds else { return }
        Task { await buds.takeAudio(selected) }
    }

    // MARK: Account

    private func restore() async {
        // Keychain reads run off the main thread: while macOS asks for the login password
        // (after a manual update of an ad-hoc signed build; the ones the app installs carry
        // the items over, see KeychainHandoff) the window stays usable.
        guard let login = await samsung.signedInLogin() else {
            if account == .loading { account = .signedOut }
            return
        }
        // Still "loading" until the device list is read too (a second Keychain item,
        // possibly a second password prompt): otherwise the window says there are no devices.
        let saved = await Task.detached(priority: .userInitiated, operation: { ProfileStore.load() }).value
        account = .signedIn(login: login)
        if let saved { apply(saved) }
        // Renew keys and the device list in the background.
        guard let address = MacBluetooth.address() else { return }
        do {
            let fresh = try await samsung.refresh(bluetoothAddress: address)
            await Task.detached(priority: .utility) { try? ProfileStore.save(fresh) }.value
            if fresh != profile { apply(fresh) }
        } catch {
            if profile == nil { accountError = String(describing: error) }
        }
    }

    func signIn() {
        guard signInTask == nil else { return }
        accountError = nil
        guard let address = MacBluetooth.address() else {
            accountError = String(localized: "Accendi il Bluetooth: serve per registrare questo Mac sul tuo account.")
            return
        }
        account = .signingIn(String(localized: "Preparo l'accesso…"))
        let browser = self.browser
        signInTask = Task {
            defer { signInTask = nil }
            do {
                let profile = try await samsung.signIn(
                    bluetoothAddress: address,
                    browser: { url in try await browser.open(url) },
                    status: { text in Log.account.info("\(text, privacy: .public)"); Task { @MainActor in
                        if case .signingIn = self.account { self.account = .signingIn(text) }
                    } }
                )
                try ProfileStore.save(profile)
                account = .signedIn(login: await samsung.signedInLogin() ?? "")
                apply(profile)
            } catch is CancellationError {
                Log.account.info("Sign-in cancelled")
                account = .signedOut
            } catch {
                Log.account.error("Sign-in failed: \(String(describing: error), privacy: .public)")
                account = .signedOut
                accountError = String(describing: error)
            }
        }
    }

    func cancelSignIn() {
        browser.cancel()
        signInTask?.cancel()
    }

    func signOut() {
        connections.values.forEach { $0.stop() }
        connections = [:]
        links = [:]
        secondScreenController.stop()
        secondScreen = .off
        try? ProfileStore.delete()
        try? KeychainCredentialStore().delete()
        profile = nil
        devices = []
        recentClips = []
        continueSuggestions = []
        account = .signedOut
    }

    // MARK: Connection

    private func apply(_ profile: AccountProfile) {
        self.profile = profile
        // Only phones and tablets talk the continuity protocol to a Mac; monitors and PCs are hidden.
        devices = profile.peers.map(Device.init(peer:)).filter { $0.kind == .phone || $0.kind == .tablet }
        restartConnection()
    }

    private func restartConnection() {
        connections.values.forEach { $0.stop() }
        connections = [:]
        links = [:]
        continueSuggestions = []
        for device in devices { markConnected(device.id, false) }
        guard let profile, profile.accountFingerprint != nil else { return }
        Log.link.info("Profile: \(profile.peers.count, privacy: .public) peers, types \(profile.peers.map { $0.deviceType ?? "?" }.joined(separator: ","), privacy: .public), connecting to \(self.devices.count, privacy: .public) devices, fingerprint \(profile.accountFingerprint?.count ?? 0, privacy: .public) bytes, revision \(profile.revision, privacy: .public)")
        // The phone first: it hosts the LAN announcement every device can reach.
        let ordered = devices.sorted { ($0.kind == .phone ? 0 : 1) < ($1.kind == .phone ? 0 : 1) }
        for (index, device) in ordered.enumerated() {
            startConnection(to: device, profile: profile, hostsPresence: index == 0)
        }
    }

    private func startConnection(to device: Device, profile: AccountProfile, hostsPresence: Bool) {
        let id = device.id
        let connection = PhoneConnection(profile: profile, target: try? BluetoothAddress(id))
        connection.hostsPresence = hostsPresence
        connection.logTag = device.kind.rawValue
        connection.onState = { [weak self] state in
            guard let self else { return }
            let link: Link = switch state {
            case .searching(let text): .searching(text)
            case .authenticating: .searching(String(localized: "Verifico l'account…"))
            case .connected: .connected
            case .waiting(let reason): .waiting(reason)
            }
            let wasConnected = self.links[id] == .connected
            self.links[id] = link
            self.markConnected(id, link == .connected)
            if wasConnected != (link == .connected), UserDefaults.standard.bool(forKey: Prefs.notifyConnections) {
                Notifier.post(title: device.name,
                              body: link == .connected ? String(localized: "Collegato a questo Mac.") : String(localized: "Scollegato."))
            }
        }
        connection.onBattery = { [weak self] battery in
            guard let self, let index = self.devices.firstIndex(where: { $0.id == id }) else { return }
            self.devices[index].battery = battery
            self.checkLowBattery(device.name, id: id, now: battery)
        }
        connection.onForeignLink = { [weak self] link, peer in
            guard let self, let owner = self.connections[peer.description] else { link.close(); return }
            owner.adoptHandedOver(link)
        }
        connection.onHotspot = { [weak self] credentials in self?.joinHotspot(credentials) }
        connection.continueAppsEnabled = !continueAppsOff.contains(id)
        connection.onHandoff = { [weak self] announcement in self?.handoffChanged(announcement, from: id) }
        let source = device.name
        connection.onRemoteMedia = { [weak self] update in self?.handleRemoteMedia(update, from: id, source: source) }
        connection.onImage = { [weak self] data, name in
            self?.remember(ClipItem(content: .image(data, name: name), source: source))
            if UserDefaults.standard.bool(forKey: Prefs.notifyImages) {
                Notifier.post(title: String(localized: "Immagine da \(source)"), body: String(localized: "È negli appunti: incollala con ⌘V."))
            }
        }
        connection.onClip = { [weak self] clip in
            self?.remember(ClipItem(content: .text(clip.text, html: clip.html), source: source))
        }
        connection.onFeatureRequest = { [weak self, weak connection] request in
            guard let self, let connection else { return false }
            return await self.handleFeatureRequest(request, from: connection)
        }
        connections[id] = connection
        connection.start()
    }

    /// The phone's "My devices" panel switched a feature for this Mac.
    private func handleFeatureRequest(_ request: MyDeviceCommand.Request, from connection: PhoneConnection) async -> Bool {
        if request.feature == MyDeviceCommand.Feature.cameraShare.rawValue {
            return await handleCameraShareRequest(on: request.on, from: connection)
        }
        if request.feature == MyDeviceCommand.Feature.secondScreen.rawValue {
            return await handleSecondScreenRequest(on: request.on, from: connection)
        }
        guard request.feature == MyDeviceCommand.Feature.multiControl.rawValue else { return false }
        guard request.on else {
            disconnectMultiControl()
            return true
        }
        if multiControl == .ready || multiControl == .controlling { return true }
        connectMultiControl(using: connection, id: connections.first { $0.value === connection }?.key)
        // Answer once the session is up (the phone shows "connecting" meanwhile).
        for _ in 0..<60 {
            switch multiControl {
            case .ready, .controlling: return true
            case .failed, .off: return false
            case .connecting: try? await Task.sleep(for: .milliseconds(250))
            }
        }
        return false
    }

    /// "Secondo schermo" tapped under this Mac in a tablet's "My devices" panel.
    private func handleSecondScreenRequest(on: Bool, from connection: PhoneConnection) async -> Bool {
        guard let (tablet, _) = self.connection(kind: .tablet), tablet === connection else {
            Log.link.info("Second screen request from a device that is not the connected tablet")
            return false
        }
        guard on else {
            stopSecondScreen()
            return true
        }
        switch secondScreen {
        case .starting, .streaming: return true
        case .off, .failed: requestSecondScreen()
        }
        // requestSecondScreen fails at once when adb or the cable is missing;
        // otherwise the tablet shows its own progress while we stream.
        if case .failed(let reason) = secondScreen {
            Log.link.info("Second screen request from the tablet failed: \(reason, privacy: .public)")
            return false
        }
        return true
    }

    /// "Condivisione fotocamera" switched on the phone for this Mac.
    private func handleCameraShareRequest(on: Bool, from connection: PhoneConnection) async -> Bool {
        guard on else {
            stopCameraShare()
            return true
        }
        startCameraShare(using: connection, id: connections.first { $0.value === connection }?.key)
        for _ in 0..<120 {
            switch cameraShare {
            case .ready, .starting, .streaming: return true
            case .failed, .off: return false
            case .connecting: try? await Task.sleep(for: .milliseconds(250))
            }
        }
        return false
    }

    // MARK: Continue apps

    func continueAppsEnabled(for device: Device) -> Bool { !continueAppsOff.contains(device.id) }

    func setContinueApps(_ on: Bool, for device: Device) {
        if on { continueAppsOff.remove(device.id) } else { continueAppsOff.insert(device.id) }
        connections[device.id]?.continueAppsEnabled = on
    }

    /// A device started or stopped offering an app. Only browsers make sense on a Mac:
    /// Samsung Notes and third-party apps are ignored.
    private func handoffChanged(_ announcement: Handoff.Announcement?, from id: String) {
        guard let announcement, Handoff.App.isBrowser(announcement.app),
              let device = devices.first(where: { $0.id == id }) else {
            continueSuggestions.removeAll { $0.deviceID == id }
            return
        }
        let suggestion = ContinueSuggestion(deviceID: id, deviceName: device.name, deviceKind: device.kind, announcement: announcement)
        if let index = continueSuggestions.firstIndex(where: { $0.deviceID == id }) {
            continueSuggestions[index] = suggestion
        } else {
            continueSuggestions.append(suggestion)
        }
    }

    /// Asks the device for the page of a suggestion on screen, so it can show its domain.
    /// Nothing is fetched while the suggestion is not shown, and the device is told the
    /// page was used (`DATA_RECEIVED`) only once it is opened.
    func loadPage(for suggestion: ContinueSuggestion) async {
        guard suggestion.page == nil else { return }
        _ = await page(for: suggestion)
    }

    /// Opens the device's page in the default browser.
    func continueApp(_ suggestion: ContinueSuggestion) {
        guard let current = continueSuggestions.first(where: { $0.id == suggestion.id }), !current.opening else { return }
        setOpening(true, for: current)
        Task { [weak self] in
            guard let self else { return }
            let page = await self.page(for: current)
            self.setOpening(false, for: current)
            switch page {
            case .success(let url):
                guard NSWorkspace.shared.open(url) else {
                    Notifier.post(title: current.deviceName, body: String(localized: "Nessun browser ha aperto la pagina."))
                    return
                }
                Log.link.info("Continue apps: opened a page from \(current.deviceKind.rawValue, privacy: .public)")
                self.connections[current.deviceID]?.acknowledgeHandoff(app: current.announcement.app)
                self.continueSuggestions.removeAll { $0.deviceID == current.deviceID && $0.announcement == current.announcement }
            case .failure(let reason):
                Notifier.post(title: current.deviceName, body: reason.message)
                if reason.drop { self.continueSuggestions.removeAll { $0.deviceID == current.deviceID && $0.announcement == current.announcement } }
            }
        }
    }

    private struct PageFailure: Error {
        let message: String
        /// The device no longer has this page: forget the suggestion.
        var drop = true
    }

    /// The suggestion's page: the one already fetched, else asked to the device now.
    private func page(for suggestion: ContinueSuggestion) async -> Result<URL, PageFailure> {
        if let page = suggestion.page { return .success(page) }
        guard let connection = connections[suggestion.deviceID], links[suggestion.deviceID] == .connected else {
            return .failure(PageFailure(message: String(localized: "Il dispositivo non è collegato.")))
        }
        let result = await connection.fetchHandoff(app: suggestion.announcement.app)
        switch result {
        case .ok(let data):
            guard let url = Handoff.webPage(data) else {
                return .failure(PageFailure(message: String(localized: "Questa pagina non si può aprire sul Mac.")))
            }
            // Remember it while the device still offers the same page.
            if let index = continueSuggestions.firstIndex(where: { $0.deviceID == suggestion.deviceID && $0.announcement == suggestion.announcement }) {
                continueSuggestions[index].page = url
            }
            return .success(url)
        case .noData, .unknownApp:
            return .failure(PageFailure(message: String(localized: "La pagina non è più aperta sul dispositivo.")))
        case .failed, nil:
            return .failure(PageFailure(message: String(localized: "Il dispositivo non ha risposto. Sbloccalo e riprova."), drop: false))
        }
    }

    private func setOpening(_ opening: Bool, for suggestion: ContinueSuggestion) {
        guard let index = continueSuggestions.firstIndex(where: { $0.deviceID == suggestion.deviceID && $0.announcement == suggestion.announcement }) else { return }
        continueSuggestions[index].opening = opening
    }

    // MARK: Clipboard history

    private static let historyLimit = 10

    private func remember(_ item: ClipItem) {
        seenChangeCount = NSPasteboard.general.changeCount
        recentClips.insert(item, at: 0)
        if recentClips.count > Self.historyLimit { recentClips.removeLast(recentClips.count - Self.historyLimit) }
    }

    /// Forgets every entry (the Mac pasteboard itself is left alone).
    func clearClipHistory() { recentClips = [] }

    /// Forgets one entry (the Mac pasteboard itself is left alone).
    func removeClip(_ clip: ClipItem) { recentClips.removeAll { $0.id == clip.id } }

    /// Copies a history entry again (text or image). The connections then share it as a new Mac copy.
    func copyAgain(_ clip: ClipItem) {
        clip.write(to: .general)
        seenChangeCount = NSPasteboard.general.changeCount
        // The same entry moves to the top (keeping its identity, so its row can show "Copiato").
        var moved = clip
        moved.receivedAt = .now
        recentClips.removeAll { $0.id == clip.id }
        recentClips.insert(moved, at: 0)
    }

    /// Adds what is copied on this Mac to the history. Writes made by the devices are
    /// already there, and concealed items (password managers) are never recorded.
    private func watchPasteboard() {
        pasteboardTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkMacCopy() }
        }
    }

    private func checkMacCopy() {
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount != seenChangeCount else { return }
        seenChangeCount = pasteboard.changeCount
        guard !PasteboardWrites.contains(pasteboard.changeCount),
              UserDefaults.standard.object(forKey: Prefs.clipboard) as? Bool ?? true else { return }
        let types = pasteboard.types ?? []
        guard !types.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")),
              !types.contains(NSPasteboard.PasteboardType("org.nspasteboard.TransientType")) else { return }
        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            remember(ClipItem(content: .text(text, html: pasteboard.string(forType: .html)), source: nil))
        } else if let (data, name) = PhoneConnection.pasteboardImage(pasteboard) {
            remember(ClipItem(content: .image(data, name: name), source: nil))
        }
    }

    // MARK: Remote media

    /// Asks `device` to take a photo or scan a document; the result lands in the
    /// clipboard and in Downloads.
    func takeRemoteMedia(_ kind: RemoteMedia.Kind, on device: Device) {
        if let current = remoteMedia.deviceID { connections[current]?.cancelRemoteMedia() }
        guard let (id, connection) = liveConnection(device), connection.requestRemoteMedia(kind) else {
            remoteMedia = .failed(String(localized: "Il dispositivo non è collegato."))
            return
        }
        remoteMedia = .requesting(kind, deviceID: id)
        remoteMediaTimeout?.cancel()
        remoteMediaTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard let self, !Task.isCancelled, case .requesting = self.remoteMedia else { return }
            self.connections[id]?.cancelRemoteMedia()
            self.remoteMedia = .failed(String(localized: "Il dispositivo non ha risposto. Sbloccalo e riprova."))
        }
    }

    func cancelRemoteMedia() {
        remoteMediaTimeout?.cancel()
        if let id = remoteMedia.deviceID { connections[id]?.cancelRemoteMedia() }
        remoteMedia = .idle
    }

    private func handleRemoteMedia(_ update: PhoneConnection.RemoteMediaUpdate, from id: String, source: String) {
        guard remoteMedia.deviceID == id else { return }
        switch update {
        case .cameraOpen:
            remoteMediaTimeout?.cancel()
            if case .requesting(let kind, _) = remoteMedia { remoteMedia = .waiting(kind, deviceID: id) }
        case .file(let data, let original):
            let kind: RemoteMedia.Kind = if case .waiting(.documentScan, _) = remoteMedia { .documentScan } else { .photo }
            let name = RemoteMedia.fileName(for: data, original: original, kind: kind)
            let isImage = NSImage(data: data) != nil
            if isImage { remember(ClipItem(content: .image(data, name: name), source: source)) }
            let saved = Self.saveToDownloads(data, name: name)
            let body: String = switch (isImage, saved) {
            case (true, .some(let url)): String(localized: "Negli appunti e in Download (\(url.lastPathComponent)).")
            case (true, nil): String(localized: "È negli appunti: incollala con ⌘V.")
            case (false, .some(let url)): String(localized: "Salvata in Download (\(url.lastPathComponent)).")
            case (false, nil): String(localized: "Non è stato possibile salvarla.")
            }
            let title = kind == .documentScan ? String(localized: "Scansione da \(source)") : String(localized: "Foto da \(source)")
            Notifier.post(title: title, body: body)
        case .text(let text):
            remember(ClipItem(content: .text(text, html: nil), source: source))
            Notifier.post(title: String(localized: "Testo da \(source)"), body: String(localized: "È negli appunti: incollalo con ⌘V."))
        case .done:
            remoteMedia = .idle
        case .failed(let reason):
            remoteMediaTimeout?.cancel()
            remoteMedia = .failed(reason)
            Notifier.post(title: source, body: reason)
        }
    }

    /// Writes into ~/Downloads without replacing an existing file.
    private static func saveToDownloads(_ data: Data, name: String) -> URL? {
        guard let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return nil }
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var url = folder.appending(path: name)
        var index = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appending(path: ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)")
            index += 1
        }
        do {
            try data.write(to: url, options: .withoutOverwriting)
            return url
        } catch {
            Log.link.error("Remote media not saved: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: Hotspot

    func connectToHotspot() {
        guard hotspot != .requesting else { return }
        guard connection(kind: .phone)?.0.requestHotspot() == true else {
            hotspot = .failed(String(localized: "Il telefono non è collegato."))
            return
        }
        hotspot = .requesting
        hotspotTask?.cancel()
        hotspotTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard let self, !Task.isCancelled, self.hotspot == .requesting else { return }
            self.hotspot = .failed(String(localized: "Il telefono non ha risposto. Controlla che l'hotspot automatico sia attivo."))
        }
    }

    private func joinHotspot(_ credentials: AutoHotspot.Credentials) {
        hotspotTask?.cancel()
        guard credentials.usable, let ssid = credentials.ssid else {
            hotspot = .failed(HotspotJoiner.failureText(credentials.mhsfailed_reason))
            return
        }
        hotspot = .joining(ssid: ssid)
        hotspotTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.joiner.join(credentials)
                self.hotspot = .joined(ssid: ssid)
            } catch is CancellationError {
                self.hotspot = .idle
            } catch {
                Log.hotspot.error("Join failed: \(String(describing: error), privacy: .public)")
                self.hotspot = .failed(String(describing: error))
            }
        }
    }

    private func markConnected(_ id: String, _ connected: Bool) {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { return }
        devices[index].connected = connected
    }

    // MARK: Demo

    /// Counts the demo's pretend Multi Control connections (see connectMultiControl).
    @ObservationIgnored private var demoConnection = 0

    private var isDemo: Bool { ProcessInfo.processInfo.environment["GALAXY_CONNECT_DEMO"] == "1" }

    /// Example data for screenshots and UI work only; enabled with GALAXY_CONNECT_DEMO=1.
    func loadDemo() {
        account = .signedIn(login: "esempio@galaxy.test")
        devices = [
            Device(id: "phone", name: "Galaxy S25 Ultra", model: "SM-S938B", kind: .phone, battery: 78, connected: true, softwareVersion: "One UI 8.0"),
            Device(id: "tab", name: "Galaxy Tab S10", model: "SM-X820", kind: .tablet),
        ]
        links = ["phone": .connected, "tab": .waiting(String(localized: "Non trovato nelle vicinanze"))]
        if let name = ProcessInfo.processInfo.environment["GALAXY_CONNECT_DEMO_PAGE"], let page = Page(rawValue: name) {
            self.page = page
        }
        if ProcessInfo.processInfo.environment["GALAXY_CONNECT_DEMO_DOCKED"] == "1" {
            devices[1].connected = true
            links["tab"] = .connected
            multiControlDeviceID = "tab"
            multiControl = .ready
            presentedDeviceID = ProcessInfo.processInfo.environment["GALAXY_CONNECT_DEMO_SHEET"] == "1" ? "tab" : nil
        }
        callsController.loadDemo()
        let demoImage = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)?.tiffRepresentation
            .flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) } ?? Data()
        recentClips = [
            ClipItem(content: .text("ZX4-118-KQ", html: nil), source: "Galaxy S25 Ultra", receivedAt: .now.addingTimeInterval(-120)),
            ClipItem(content: .image(demoImage, name: "Screenshot 2026-12-06 17.41.png"), source: "Galaxy Tab S10", receivedAt: .now.addingTimeInterval(-840)),
            ClipItem(content: .text("https://github.com/MineraleYT/galaxy-connect", html: nil), source: nil, receivedAt: .now.addingTimeInterval(-3600)),
        ]
    }
}

/// Feature switches, persisted in UserDefaults.
enum Prefs {
    static let clipboard = "feature.clipboard"
    static let clipboardImages = "feature.clipboard.images"
    static let clipboardHistory = "feature.clipboard.history"
    static let calls = "feature.calls"
    static let files = "feature.files"
    static let multiControl = "feature.multiControl"
    static let budsSwitch = "feature.buds.autoSwitch"
    static let budsDevice = "feature.buds.device"
    static let secondScreen = "feature.secondScreen"
    /// Device ids with "Continua app" off; every other device has it on.
    static let continueAppsOff = "feature.continueApps.off"
    static let openWindowAtLaunch = "general.openWindowAtLaunch"
    static let appearance = "general.appearance"
    static let notifyConnections = "general.notify.connections"
    static let notifyImages = "general.notify.images"
    /// The name this Mac shows to phones and tablets; empty means the Mac's own name.
    static let deviceName = "general.deviceName"
    /// Shows the app's log in Informazioni. GALAXY_CONNECT_DEBUG=1 turns it on for one run.
    static let debugMode = "about.debugMode"
    /// Debug mode also logs every packet exchanged with phones and tablets. GALAXY_CONNECT_DEBUG=2 for one run.
    static let debugVerbose = "about.debugVerbose"
    /// Keeps Galaxy Connect out of the Dock and the app switcher, even with its window open.
    static let hideDockIcon = "general.hideDockIcon"
    static let notifyBattery = "general.notify.battery"
    static let notifyMissedCalls = "general.notify.missedCalls"
    /// The phone or tablet features use when none is chosen; empty means automatic.
    static let defaultDevice = "general.defaultDevice"
    /// A release build looks for updates by itself (Informazioni).
    static let autoUpdateCheck = "about.autoUpdateCheck"
    /// Updates include betas (Informazioni); unset follows the installed version.
    static let updateBetas = "about.updateBetas"

    /// Preferences the user can reset from General. Account, keys and the device list are not here.
    private static let resettable = [clipboard, clipboardImages, clipboardHistory, calls, files, multiControl,
                                     budsSwitch, budsDevice, secondScreen, continueAppsOff, openWindowAtLaunch, appearance,
                                     notifyConnections, notifyImages, notifyBattery, notifyMissedCalls,
                                     hideDockIcon, defaultDevice]

    static func reset() {
        resettable.forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }
}

/// The name this Mac uses with Samsung and with phones and tablets: the one set in
/// General, or the Mac's own name (System Settings > General > Sharing).
enum MacName {
    static var system: String { Host.current().localizedName ?? "Mac" }

    static var current: String {
        let custom = (UserDefaults.standard.string(forKey: Prefs.deviceName) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return custom.isEmpty ? system : custom
    }
}

enum Appearance: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .system: "Sistema"
        case .light: "Chiaro"
        case .dark: "Scuro"
        }
    }
}
