import SwiftUI
import Observation
import AppKit
import GalaxyCore

/// Pages of the main window, in sidebar order.
enum Page: String, CaseIterable, Identifiable, Hashable {
    case general, devices
    case clipboard, calls, texts, buds, find
    case about

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .general: "Generale"
        case .devices: "Dispositivi"
        case .clipboard: "Appunti"
        case .calls: "Chiamate"
        case .texts: "Messaggi"
        case .buds: "Buds"
        case .find: "Trova"
        case .about: "Informazioni"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .devices: "ipad.and.iphone"
        case .clipboard: "doc.on.clipboard"
        case .calls: "phone"
        case .texts: "message"
        case .buds: "earbuds"
        case .find: "location.magnifyingglass"
        case .about: "info.circle"
        }
    }

    /// Settings that apply to every device. Actions on one device (files, Multi Control,
    /// hotspot, second screen) live on that device's card in Dispositivi.
    static let features: [Page] = [.clipboard, .calls, .texts, .buds, .find]

    /// Features whose protocol work is not finished yet. Shown with a badge,
    /// and their pages explain that instead of offering controls that do nothing.
    var inDevelopment: Bool { false }

    var badge: LocalizedStringKey? {
        if self == .calls || self == .texts || self == .buds || self == .find { return "Beta" }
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
    /// The device ignores the status request that carries the battery: phones answer
    /// it only while "Auto Hotspot" is on (One UI turns it off with airplane mode).
    var batteryNeedsAutoHotspot = false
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
    var offer: OfferedPage
    var opening = false

    var id: String { deviceID }
    var announcement: Handoff.Announcement { offer.announcement }
    /// The page, once the device sent it for this announcement.
    var page: URL? { offer.page }

    var appName: String {
        announcement.app == Handoff.App.samsungInternetBeta ? "Samsung Internet Beta" : "Samsung Internet"
    }

    /// The page's domain, once known; the previous page's while the device moves to another one.
    var domain: String? { offer.domain }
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
        /// The saved account could not be read from the Keychain: it is locked, or the password
        /// prompt was cancelled. Not signed out: the account is still there, and signing in again
        /// may fail to replace another build's item. The text says why, for a retry.
        case unreadable(String)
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
    @ObservationIgnored private var openedPages = OpenedPages()
    /// Devices with "Continua app" switched off (it is on by default).
    private(set) var continueAppsOff: Set<String> = Set(UserDefaults.standard.stringArray(forKey: Prefs.continueAppsOff) ?? []) {
        // Demo devices aren't real: saving them would replace the user's real choice.
        didSet { if !isDemo { UserDefaults.standard.set(continueAppsOff.sorted(), forKey: Prefs.continueAppsOff) } }
    }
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
    /// The phone whose hotspot `hotspot` is about (asked, joining or joined).
    private(set) var hotspotDeviceID: String?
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
    /// Phones whose media this Mac shows and controls (device panel switch).
    private(set) var phoneMediaDevices: Set<String> = Set(UserDefaults.standard.stringArray(forKey: Prefs.phoneMedia) ?? [])
    /// What each of those phones plays (empty `NowPlaying` while nothing is known).
    private(set) var nowPlaying: [String: NowPlaying] = [:]
    private(set) var phoneMediaState: [String: PhoneMediaController.State] = [:]
    /// Why the last play/pause/next/previous did not reach the phone.
    private(set) var mediaKeysError: String?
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
        /// Asked the phone, or joining its network.
        var isBusy: Bool {
            switch self {
            case .requesting, .joining: true
            case .idle, .joined, .failed: false
            }
        }
    }

    @ObservationIgnored private let samsung = SamsungAccount(http: URLSessionHTTPClient(), store: KeychainCredentialStore(),
                                                                       deviceName: { MacName.current })
    /// Calls and texts as the user left them, across launches.
    @ObservationIgnored private lazy var serviceSwitches: ServiceSwitches = {
        guard !isDemo else { return ServiceSwitches() }
        func key(_ service: CMCService) -> String {
            switch service {
            case .calls: Prefs.calls
            case .texts: Prefs.texts
            }
        }
        return ServiceSwitches(load: { UserDefaults.standard.bool(forKey: key($0)) },
                               save: { UserDefaults.standard.set($1, forKey: key($0)) })
    }()
    /// This Mac's one device on the phone line, for calls and texts.
    @ObservationIgnored private lazy var cmcEnrollment: CMCEnrollment = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let journal = FileCallingJournal(url: support.appendingPathComponent("Galaxy Connect/cmc-pending-cleanup.json"))
        return CMCEnrollment(account: samsung, journal: journal, switches: serviceSwitches) { Log.calls.notice("\($0, privacy: .public)") }
    }()
    @ObservationIgnored private(set) lazy var callsController: CallsController = {
        let controller = CallsController(account: samsung, enrollment: cmcEnrollment)
        controller.onShowCall = { [weak self] in
            self?.page = .calls
            NotificationCenter.default.post(name: .showMainWindow, object: nil)
        }
        return controller
    }()
    @ObservationIgnored private(set) lazy var textsController: TextsController = {
        let controller = TextsController(account: samsung, enrollment: cmcEnrollment)
        controller.onShow = { [weak self] in
            self?.page = .texts
            NotificationCenter.default.post(name: .showMainWindow, object: nil)
        }
        controller.contactName = { [weak self] number in
            guard let name = self?.callsController.identify(CallerID(number: number, name: "")).name, !name.isEmpty else { return nil }
            return name
        }
        return controller
    }()
    @ObservationIgnored private let browser = SignInBrowser()

    // MARK: Samsung Find (Beta)

    /// This Mac shows up in Samsung Find with its position and battery while the app runs.
    var findEnabled: Bool = UserDefaults.standard.bool(forKey: Prefs.find) {
        didSet {
            guard findEnabled != oldValue else { return }
            UserDefaults.standard.set(findEnabled, forKey: Prefs.find)
            if findEnabled { applyFind() } else if !isDemo { findController.stopAndRemove() }
        }
    }
    private(set) var findState: FindController.State = .off
    /// Kept up to date by the controller, so the page follows an answer given in System Settings.
    private(set) var findLocationAllowed = true
    @ObservationIgnored private lazy var findController: FindController = {
        let controller = FindController(account: samsung)
        controller.onChange = { [weak self] in self?.findState = $0 }
        controller.onLocationChange = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.findLocationAllowed = controller.locationAllowed
        }
        return controller
    }()

    private func applyFind() {
        if findEnabled, isSignedIn, !isDemo { findController.start() } else { findController.stop() }
    }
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
        // Not in demo mode: a demo device saved here would replace the user's real choice.
        didSet {
            guard !isDemo else { return }
            UserDefaults.standard.set(defaultDeviceID ?? "", forKey: Prefs.defaultDevice)
            if profile != nil { applyPhoneBook() }
        }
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

    /// Asks a connected device for its battery again, e.g. after Auto Hotspot was turned back on.
    func refreshBattery(_ device: Device) {
        liveConnection(device)?.1.requestStatus()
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
    /// The hotspot request or join under way. Only the newest may write `hotspot`:
    /// a cancelled one still finishes, and would overwrite the new state.
    @ObservationIgnored private let hotspotTask = LatestTask()
    @ObservationIgnored private var remoteMediaTimeout: Task<Void, Never>?
    @ObservationIgnored private let buds = BudsController()
    @ObservationIgnored private let storageShare = StorageShareController()
    @ObservationIgnored private let multi = MultiControlController()
    @ObservationIgnored private let hotKey = GlobalHotKey()
    /// Multi Control session opened only for media keys, when Multi Control itself is off.
    @ObservationIgnored private let mediaKeys = MultiControlController(keysOnly: true)
    @ObservationIgnored private var mediaKeysDeviceID: String?
    @ObservationIgnored private var mediaControllers: [String: PhoneMediaController] = [:]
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
        hotKey.onPress = { [weak self] in self?.toggleMultiControl() }
        applyMultiControlShortcut()
        multi.onState = { [weak self] state in self?.multiControl = state }
        mediaKeys.onState = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed(let reason): self.mediaKeysError = reason
            case .ready: self.mediaKeysError = nil
            default: break
            }
        }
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
        // One Multi Control session per phone: the user's replaces the one for media keys.
        if mediaKeysDeviceID == id { mediaKeys.disconnect(); mediaKeysDeviceID = nil }
        multiControlDeviceID = id
        multi.connect(using: connection, local: profile.localAddress, kind: devices.first { $0.id == id }?.kind ?? .phone,
                      side: multiControlSide(of: id))
    }

    /// Where the user said each device is; those missing are on the right.
    private var multiControlSides = (UserDefaults.standard.dictionary(forKey: Prefs.multiControlSides) as? [String: String] ?? [:])
        .compactMapValues(MultiControlSide.init)

    func multiControlSide(of id: String?) -> MultiControlSide { id.flatMap { multiControlSides[$0] } ?? .right }

    func setMultiControlSide(_ side: MultiControlSide, of id: String) {
        multiControlSides[id] = side
        // Demo devices aren't real: saving them would replace the user's real choices.
        guard !isDemo else { return }
        UserDefaults.standard.set(multiControlSides.mapValues(\.rawValue), forKey: Prefs.multiControlSides)
        if multiControlDeviceID == id { multi.setSide(side) }
        if mediaKeysDeviceID == id { mediaKeys.setSide(side) }
    }

    /// Back to the right for every device, after the preferences were reset.
    func resetMultiControlSides() {
        multiControlSides = [:]
        multi.setSide(.right)
        mediaKeys.setSide(.right)
    }

    /// The global shortcut that goes to the device and back; nil until the user sets one.
    var multiControlShortcut: MultiControlShortcut? = UserDefaults.standard.string(forKey: Prefs.multiControlShortcut).flatMap(MultiControlShortcut.init(saved:)) {
        didSet {
            guard !isDemo else { return }
            UserDefaults.standard.set(multiControlShortcut?.saved ?? "", forKey: Prefs.multiControlShortcut)
            applyMultiControlShortcut()
        }
    }
    /// macOS didn't take the shortcut.
    private(set) var multiControlShortcutRefused = false
    /// General is waiting for a new shortcut: the current one is off meanwhile.
    @ObservationIgnored var recordingShortcut = false { didSet { applyMultiControlShortcut() } }

    private func applyMultiControlShortcut() {
        guard !isDemo else { return }
        let shortcut = recordingShortcut ? nil : multiControlShortcut
        multiControlShortcutRefused = !hotKey.set(shortcut)
        multi.shortcut = shortcut
    }

    /// The shortcut was pressed. A session that is on, with whatever device, is the
    /// one it moves to; otherwise one starts with the default device.
    private func toggleMultiControl() {
        switch multiControl {
        case .ready, .controlling, .connecting: multi.toggle()
        case .off, .failed:
            guard let device = preferredDevice else {
                NSSound.beep()      // nothing to go to, and maybe no window to say it in
                return
            }
            connectMultiControl(on: device)
            multi.takeWhenReady()
        }
    }

    func disconnectMultiControl() {
        if isDemo { multiControl = .off; return }
        multi.disconnect()
    }

    // MARK: Phone media

    func phoneMediaOn(_ device: Device) -> Bool { phoneMediaDevices.contains(device.id) }

    /// The device panel switch: show and control what plays on the phone.
    func setPhoneMedia(_ on: Bool, for device: Device) {
        if on { phoneMediaDevices.insert(device.id) } else { phoneMediaDevices.remove(device.id) }
        // Demo devices aren't real: saving them would replace the user's real list of phones.
        guard !isDemo else { return }
        UserDefaults.standard.set(Array(phoneMediaDevices).sorted(), forKey: Prefs.phoneMedia)
        if !on, mediaKeysDeviceID == device.id { mediaKeys.disconnect(); mediaKeysDeviceID = nil }
        applyPhoneMedia()
    }

    /// Phones with the switch on keep an AVRCP channel; it opens once the phone is near
    /// (its continuity link is up) and retries by itself afterwards.
    private func applyPhoneMedia() {
        let wanted = isSignedIn ? Set(devices.filter { $0.kind == .phone && phoneMediaDevices.contains($0.id) }.map(\.id)) : []
        for (id, controller) in mediaControllers where !wanted.contains(id) {
            controller.stop()
            mediaControllers[id] = nil
            nowPlaying[id] = nil
            phoneMediaState[id] = nil
        }
        for device in devices where wanted.contains(device.id) {
            // Only while the continuity link is up: see PhoneMediaController.pause().
            guard device.connected else {
                mediaControllers[device.id]?.pause()
                continue
            }
            if let controller = mediaControllers[device.id] {
                controller.start()
                continue
            }
            let id = device.id
            let controller = PhoneMediaController(address: id)
            controller.onState = { [weak self] state in self?.phoneMediaState[id] = state }
            controller.onNowPlaying = { [weak self] value in self?.nowPlaying[id] = value }
            mediaControllers[id] = controller
            controller.start()
        }
    }

    /// The phone whose contacts name the callers: the one chosen in General, else the first.
    private func applyPhoneBook() {
        let phones = devices.filter { $0.kind == .phone }
        callsController.phoneBook.setPhone(phones.first { $0.id == defaultDeviceID } ?? phones.first)
    }

    /// Play/pause, next, previous (over Multi Control) and volume (over AVRCP when it is up).
    func pressMedia(_ key: MultiControlWire.MediaKey, on device: Device) {
        let avrcp = mediaControllers[device.id].flatMap { phoneMediaState[device.id] == .ready ? $0 : nil }
        switch key {
        case .volumeUp where avrcp != nil: avrcp?.press(.volumeUp); return
        case .volumeDown where avrcp != nil: avrcp?.press(.volumeDown); return
        default: break
        }
        if multiControlDeviceID == device.id, multiControl == .ready || multiControl == .controlling {
            multi.pressMedia(key)
            return
        }
        guard let (id, connection) = liveConnection(device), let profile else {
            mediaKeysError = String(localized: "Il dispositivo non è collegato.")
            return
        }
        if mediaKeysDeviceID != id {
            mediaKeys.disconnect()
            mediaKeysDeviceID = id
        }
        mediaKeysError = nil
        switch mediaKeys.state {
        case .off, .failed: mediaKeys.connect(using: connection, local: profile.localAddress, side: multiControlSide(of: device.id))
        default: break
        }
        mediaKeys.pressMedia(key)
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
        let login: String?
        do {
            login = try await samsung.signedInLogin()
        } catch {
            Log.account.error("Reading the saved account failed: \(LoggableError.describe(error), privacy: .public)")
            if account == .loading { account = .unreadable(String(describing: error)) }
            return
        }
        guard let login else {
            if account == .loading { account = .signedOut }
            return
        }
        // Still "loading" until the device list is read too (a second Keychain item,
        // possibly a second password prompt): otherwise the window says there are no devices.
        let saved = await Task.detached(priority: .userInitiated, operation: { ProfileStore.load() }).value
        account = .signedIn(login: login)
        if let saved { apply(saved) }
        applyFind()
        resumeCallsAndTexts()
        // Renew keys and the device list in the background.
        do {
            _ = try await renewProfile()
        } catch {
            if profile == nil { accountError = String(describing: error) }
        }
        scheduleKeyRenewal()
    }

    /// Turns on again what was on when the app was last open. With both off, a device the last run left on the
    /// line would make the phone count on a Mac that is not listening: it is removed.
    private func resumeCallsAndTexts() {
        callsController.resume()
        textsController.resume()
        cmcEnrollment.recoverLeftoverInBackground()
    }

    /// Off, as the first time: the preferences were reset.
    func turnOffCallsAndTexts() {
        callsController.cancel()
        textsController.cancel()
    }

    /// Downloads the account key and the device list again. False if it could not ask or the user signed out meanwhile.
    private func renewProfile() async throws -> Bool {
        guard let address = MacBluetooth.address() else { return false }
        let signOuts = self.signOuts
        let fresh: AccountProfile
        do {
            fresh = try await samsung.refresh(bluetoothAddress: address)
        } catch {
            guard signOuts == self.signOuts else { discardRefresh(); return false }
            throw error
        }
        guard signOuts == self.signOuts else { discardRefresh(); return false }
        await Task.detached(priority: .utility) { try? ProfileStore.save(fresh) }.value
        guard signOuts == self.signOuts else { discardRefresh(); return false }
        if let profile, fresh.sameDevices(as: profile) {
            self.profile = fresh
            connections.values.forEach { $0.renew(fresh) }
        } else {
            apply(fresh)
        }
        return true
    }

    @ObservationIgnored private var keyRenewal: Task<Void, Never>?

    /// Renews the account key each time it expires, for as long as the app is open.
    private func scheduleKeyRenewal() {
        keyRenewal?.cancel()
        keyRenewal = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled, let expiresAt = self?.profile?.expiresAt {
                let wait = KeyRenewal.wait(expiresAt: expiresAt, failures: failures)
                if wait > 0 {
                    // At most an hour at a time: the Mac's clock may be changed meanwhile.
                    try? await Task.sleep(for: .seconds(min(wait, 3_600)))
                    if wait > 3_600 { continue }
                }
                guard !Task.isCancelled, let self else { return }
                do {
                    guard try await self.renewProfile() else { failures += 1; continue }
                    Log.account.notice("Account key expired and renewed")
                    failures = 0
                } catch {
                    guard !Task.isCancelled else { return }
                    failures += 1
                    Log.account.error("Renewing the account key failed (\(failures, privacy: .public)): \(LoggableError.describe(error), privacy: .public)")
                }
            }
        }
    }

    /// Reads the saved account again after the Keychain could not be read (unlocked since, or the
    /// password prompt cancelled by mistake).
    func retryRestore() {
        guard case .unreadable = account else { return }
        account = .loading
        Task { await restore() }
    }

    /// Bumped by `signOut()`, so a refresh that was in flight does not bring the account back.
    @ObservationIgnored private var signOuts = 0

    /// The user signed out while `renewProfile()` was renewing keys: the refresh may have saved
    /// credentials and a profile again. Remove them, unless the user has signed in again since.
    private func discardRefresh() {
        guard account == .signedOut else { return }
        removeSavedAccount()
    }

    /// Deletes the saved tokens and profile from the Keychain. Deleting an item another build
    /// wrote fails unless the user let this build use it with "Consenti sempre" (see
    /// `Keychain.store`): the tokens then stay, and the next launch would sign the user back in
    /// without a word. Each item is tried, and a failure is shown with how to remove it by hand.
    private func removeSavedAccount() {
        var removed = true
        for (name, delete) in [("credentials", KeychainCredentialStore().delete), ("profile", ProfileStore.delete)] {
            do { try delete() } catch {
                Log.account.error("Removing the saved \(name, privacy: .public) failed: \(LoggableError.describe(error), privacy: .public)")
                removed = false
            }
        }
        guard !removed else { return }
        accountError = String(localized: "Non riesco a rimuovere i dati dell'account dal Portachiavi: al prossimo avvio Galaxy Connect potrebbe accedere di nuovo. Apri Accesso Portachiavi, cerca \(Keychain.service) ed elimina le voci trovate.")
    }

    func signIn() {
        guard !isDemo else { return loadDemo() }
        guard signInTask == nil else { return }
        accountError = nil
        guard let address = MacBluetooth.address() else {
            accountError = String(localized: "Accendi il Bluetooth: serve per registrare questo Mac sul tuo account.")
            return
        }
        // Signing in again over a saved account (expired access): cancelled or failed, it stays signed in.
        let before: Account = if case .signedIn = account { account } else { .signedOut }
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
                account = .signedIn(login: (try? await samsung.signedInLogin()) ?? "")
                apply(profile)
                scheduleKeyRenewal()
                applyFind()
                resumeCallsAndTexts()
            } catch is CancellationError {
                Log.account.info("Sign-in cancelled")
                account = before
            } catch {
                Log.account.error("Sign-in failed: \(LoggableError.describe(error), privacy: .public)")
                account = before
                accountError = String(describing: error)
            }
        }
    }

    func cancelSignIn() {
        browser.cancel()
        signInTask?.cancel()
    }

    func signOut() {
        guard !isDemo else { return signOutDemo() }
        signOuts += 1
        keyRenewal?.cancel()
        keyRenewal = nil
        // Calls belong to the account: hang up and remove this Mac from the line
        // (the lease it holds still carries its own tokens, so this works after the Keychain is cleared).
        // Texts too: they share that device, and their texts belong to the account.
        callsController.cancel()
        callsController.phoneBook.signedOut()
        textsController.cancel()
        endSessions(keeping: [])
        connections.values.forEach { $0.stop() }
        connections = [:]
        links = [:]
        secondScreenController.stop()
        secondScreen = .off
        // The removal needs the account's tokens: read them before they leave the Keychain.
        if findController.isRunning { findController.stopAndRemove(credentials: try? KeychainCredentialStore().load()) }
        removeSavedAccount()
        profile = nil
        devices = []
        // Or the panel left open would open again by itself at the next sign-in.
        presentedDeviceID = nil
        recentClips = []
        continueSuggestions = []
        openedPages = OpenedPages()
        account = .signedOut
        applyPhoneMedia()
    }

    /// Demo mode: back to the signed-out window, and nothing else. The Keychain, the saved profile
    /// and the calling registration belong to the real account on this Mac: never touched here.
    private func signOutDemo() {
        callsController.cancel() // pretends too in demo mode
        textsController.cancel()
        multiControl = .off
        multiControlDeviceID = nil
        presentedDeviceID = nil
        links = [:]
        devices = []
        recentClips = []
        continueSuggestions = []
        phoneMediaDevices = []
        nowPlaying = [:]
        phoneMediaState = [:]
        accountError = nil
        account = .signedOut
    }

    /// Ends Multi Control, Files, Camera share and media keys with every device not in `keep`.
    /// They run on their own sockets: stopping the device connections does not end them, and once
    /// the device is gone from `devices` the app no longer shows them, so they could not be ended by hand.
    private func endSessions(keeping keep: Set<String>) {
        if let id = multiControlDeviceID, !keep.contains(id) {
            if multiControl != .off { multi.disconnect() }
            multiControlDeviceID = nil
        }
        if let id = storageDeviceID, !keep.contains(id) {
            if storage != .idle, !storageShare.end() {
                Notifier.post(title: String(localized: "I file del telefono sono ancora nel Finder"),
                              body: String(localized: "Chiudi i file aperti dal telefono, poi espelli il volume dal Finder."))
            }
            storageDeviceID = nil
        }
        if let id = cameraShareDeviceID, !keep.contains(id) {
            stopCameraShare()
            cameraShareDeviceID = nil
        }
        if let id = mediaKeysDeviceID, !keep.contains(id) {
            mediaKeys.disconnect()
            mediaKeysDeviceID = nil
        }
    }

    // MARK: Connection

    private func apply(_ profile: AccountProfile) {
        self.profile = profile
        // Only phones and tablets talk the continuity protocol to a Mac; monitors and PCs are hidden.
        devices = profile.peers.map(Device.init(peer:)).filter { $0.kind == .phone || $0.kind == .tablet }
        endSessions(keeping: Set(devices.map(\.id)))
        if secondScreen != .off, !devices.contains(where: { $0.kind == .tablet }) {
            secondScreenController.stop()
            secondScreen = .off
        }
        restartConnection()
        applyPhoneMedia()
        applyPhoneBook()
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
            self.devices[index].batteryNeedsAutoHotspot = battery == nil
            self.checkLowBattery(device.name, id: id, now: battery)
        }
        connection.onForeignLink = { [weak self] link, peer in
            guard let self, let owner = self.connections[peer.description] else { link.close(); return }
            owner.adoptHandedOver(link)
        }
        connection.onHotspot = { [weak self] credentials in self?.joinHotspot(credentials, from: id) }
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
        let id = connections.first { $0.value === connection }?.key
        // The session belongs to one device: another one's panel must not close it,
        // and turning it on there moves it to that device (`connectMultiControl`
        // closes the previous session).
        let ownSession = multiControl != .off && multiControlDeviceID == id
        guard request.on else {
            if ownSession { disconnectMultiControl() }
            return true
        }
        if ownSession, multiControl == .ready || multiControl == .controlling { return true }
        connectMultiControl(using: connection, id: id)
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
    /// Samsung Notes and third-party apps are ignored, and so is a page already opened here,
    /// which the device announces again after a reconnection.
    private func handoffChanged(_ announcement: Handoff.Announcement?, from id: String) {
        guard let announcement, Handoff.App.isBrowser(announcement.app),
              !openedPages.contains(announcement, from: id),
              let device = devices.first(where: { $0.id == id }) else {
            continueSuggestions.removeAll { $0.deviceID == id }
            return
        }
        guard let index = continueSuggestions.firstIndex(where: { $0.deviceID == id }) else {
            continueSuggestions.append(ContinueSuggestion(deviceID: id, deviceName: device.name, deviceKind: device.kind,
                                                          offer: OfferedPage(announcement: announcement)))
            return
        }
        var suggestion = continueSuggestions[index]
        suggestion.offer.announce(announcement)
        suggestion.opening = false
        continueSuggestions[index] = suggestion
        guard suggestion.offer.isChanging else { return }
        // The request itself may take longer to give up, and is not sent while the menu is closed.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(OfferedPage.previousLifetime))
            self?.forgetPreviousPage(for: suggestion)
        }
    }

    private func forgetPreviousPage(for suggestion: ContinueSuggestion) {
        guard let index = continueSuggestions.firstIndex(where: { $0.deviceID == suggestion.deviceID }) else { return }
        continueSuggestions[index].offer.forgetPrevious(for: suggestion.announcement)
    }

    /// Asks the device for the page of a suggestion on screen, so it can show its domain.
    /// Nothing is fetched while the suggestion is not shown, and the device is told the
    /// page was used (`DATA_RECEIVED`) only once it is opened.
    func loadPage(for suggestion: ContinueSuggestion) async {
        guard suggestion.page == nil else { return }
        if case .failure = await page(for: suggestion) { forgetPreviousPage(for: suggestion) }
    }

    /// Opens the device's page in the default browser. `current` is the suggestion as shown when it was
    /// clicked: if the device moved on just then, the page opened is still the one whose domain was on screen.
    /// While the domain shown is the previous page's, the click does nothing: that page is gone from the
    /// device, and the new one is not what was clicked.
    func continueApp(_ current: ContinueSuggestion) {
        guard let live = continueSuggestions.first(where: { $0.id == current.id }), !live.opening,
              !current.offer.isChanging else { return }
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
                self.openedPages.opened(current.announcement, from: current.deviceID)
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
        let result = await connection.fetchHandoff(suggestion.announcement)
        switch result {
        case .ok(let data):
            guard let url = Handoff.webPage(data) else {
                return .failure(PageFailure(message: String(localized: "Questa pagina non si può aprire sul Mac.")))
            }
            // Remember it while the device still offers the same page.
            if let index = continueSuggestions.firstIndex(where: { $0.deviceID == suggestion.deviceID }) {
                continueSuggestions[index].offer.loaded(url, for: suggestion.announcement)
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
        MacClipboard.shared.accepts = { count in
            !PasteboardWrites.contains(count) && UserDefaults.standard.object(forKey: Prefs.clipboard) as? Bool ?? true
        }
        MacClipboard.shared.add(self) { [weak self] content, count in
            guard let self, count != self.seenChangeCount else { return }
            switch content {
            case .text(let text, let html): self.remember(ClipItem(content: .text(text, html: html), source: nil))
            case .image(let data, let name): self.remember(ClipItem(content: .image(data, name: name), source: nil))
            }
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
            // It comes from another device: let Gatekeeper treat it like a download.
            var values = URLResourceValues()
            values.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
                                           kLSQuarantineAgentNameKey as String: "Galaxy Connect"]
            do { try url.setResourceValues(values) } catch {
                Log.link.error("Remote media not quarantined: \(error.localizedDescription, privacy: .public)")
            }
            return url
        } catch {
            Log.link.error("Remote media not saved: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: Hotspot

    /// Asks `device` to turn its hotspot on; its credentials then arrive through `onHotspot`.
    func connectToHotspot(on device: Device) {
        guard hotspot != .requesting else { return }
        hotspotDeviceID = device.id
        if isDemo { demoHotspot(on: device); return }
        guard let (_, connection) = liveConnection(device), connection.requestHotspot() else {
            hotspotTask.cancel()
            hotspot = .failed(String(localized: "Il telefono non è collegato."))
            return
        }
        hotspot = .requesting
        hotspotTask.run { [weak self] isCurrent in
            try? await Task.sleep(for: .seconds(15))
            guard let self, isCurrent(), self.hotspot == .requesting else { return }
            self.hotspot = .failed(String(localized: "Il telefono non ha risposto. Controlla che l'hotspot automatico sia attivo."))
        }
    }

    /// Leaves the phone's network (if the Mac is still on it) and forgets the request.
    /// The phone turns its hotspot off by itself once nothing uses it.
    func disconnectHotspot() {
        hotspotTask.cancel()
        if case .joined(let ssid) = hotspot, !isDemo { joiner.leave(ssid) }
        hotspot = .idle
        hotspotDeviceID = nil
    }

    private func joinHotspot(_ credentials: AutoHotspot.Credentials, from id: String) {
        // Only the answer we are waiting for: after the timeout the user was already told it
        // failed, after "Scollega" they left on purpose, and another phone was not asked.
        guard hotspot == .requesting, id == hotspotDeviceID else {
            Log.hotspot.info("Hotspot credentials nobody asked for (late or from another phone): ignored")
            return
        }
        guard credentials.usable, let ssid = credentials.ssid else {
            hotspotTask.cancel()
            hotspot = .failed(HotspotJoiner.failureText(credentials.mhsfailed_reason))
            return
        }
        hotspot = .joining(ssid: ssid)
        hotspotTask.run { [weak self] isCurrent in
            guard let self else { return }
            do {
                try await self.joiner.join(credentials)
                guard isCurrent() else { return }
                self.hotspot = .joined(ssid: ssid)
            } catch {
                guard isCurrent() else { return }
                if error is CancellationError {
                    self.hotspot = .idle
                } else {
                    Log.hotspot.error("Join failed: \(LoggableError.describe(error), privacy: .public)")
                    self.hotspot = .failed(String(describing: error))
                }
            }
        }
    }

    private func markConnected(_ id: String, _ connected: Bool) {
        // Writing the same value would still redraw every view that reads `devices`.
        guard let index = devices.firstIndex(where: { $0.id == id }), devices[index].connected != connected else { return }
        devices[index].connected = connected
        if phoneMediaDevices.contains(id) { applyPhoneMedia() }
        if devices[index].kind == .phone { applyPhoneBook() }
        if !connected { hotspotLinkLost(id) }
    }

    /// The phone asked for its hotspot dropped its link: the answer can no longer come, and an
    /// error is about a link that is gone. Joining or joined stays: the Wi-Fi connection does not
    /// depend on the Bluetooth link.
    private func hotspotLinkLost(_ id: String) {
        guard id == hotspotDeviceID else { return }
        switch hotspot {
        case .requesting, .failed:
            hotspotTask.cancel()
            hotspot = .idle
            hotspotDeviceID = nil
        case .idle, .joining, .joined:
            break
        }
    }

    // MARK: Demo

    /// Counts the demo's pretend Multi Control connections (see connectMultiControl).
    @ObservationIgnored private var demoConnection = 0

    private var isDemo: Bool { ProcessInfo.processInfo.environment["GALAXY_CONNECT_DEMO"] == "1" }

    /// Demo: pretend the phone turns its hotspot on and the Mac joins it.
    private func demoHotspot(on device: Device) {
        hotspot = .requesting
        hotspotTask.run { [weak self] isCurrent in
            try? await Task.sleep(for: .seconds(1))
            guard let self, isCurrent() else { return }
            self.hotspot = .joining(ssid: device.name)
            try? await Task.sleep(for: .seconds(1.5))
            guard isCurrent() else { return }
            self.hotspot = .joined(ssid: device.name)
        }
    }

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
            if ProcessInfo.processInfo.environment["GALAXY_CONNECT_DEMO_HOTSPOT"] == "1" {
                hotspotDeviceID = "phone"
                hotspot = .joined(ssid: devices[0].name)
            }
            presentedDeviceID = switch ProcessInfo.processInfo.environment["GALAXY_CONNECT_DEMO_SHEET"] {
            case "1": "tab"
            case "phone": "phone"
            default: nil
            }
        }
        callsController.loadDemo(phone: devices.first)
        textsController.loadDemo()
        if ProcessInfo.processInfo.environment["GALAXY_CONNECT_DEMO_OFF"] == "1" {
            callsController.cancel()
            textsController.cancel()
        }
        phoneMediaDevices = ["phone"]
        var song = NowPlaying()
        song.title = "Clair de lune"
        song.artist = "Claude Debussy"
        song.album = "Suite bergamasque"
        song.duration = 312
        song.position = 74
        song.positionDate = .now
        song.status = .playing
        nowPlaying["phone"] = song
        phoneMediaState["phone"] = .ready
        continueSuggestions = [
            ContinueSuggestion(deviceID: "phone", deviceName: devices[0].name, deviceKind: .phone,
                               offer: OfferedPage(announcement: .init(sequence: 1, app: Handoff.App.samsungInternet, version: 1),
                                                  page: URL(string: "https://en.wikipedia.org/wiki/Clair_de_lune_(Debussy)"))),
        ]
        // A colourful stand-in screenshot: a black symbol would vanish on the dark theme.
        let demoImage = NSImage(size: NSSize(width: 160, height: 100), flipped: false) { rect in
            NSGradient(colors: [.systemIndigo, .systemPurple, .systemOrange])?.draw(in: rect, angle: 35)
            return true
        }.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) } ?? Data()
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
    /// Whether calls and texts are on (`ServiceSwitches`).
    static let calls = "feature.calls"
    static let texts = "feature.texts"
    /// Callers are shown with their name in the phone's contacts, copied to this Mac: the phone's id, or nothing when off.
    static let callPhoneBook = "feature.calls.phoneBook"
    /// The phone refused its contacts: not asked again until the user says so.
    static let callPhoneBookRefused = "feature.calls.phoneBook.refused"
    /// Names the phone doesn't have come from the Mac's Contacts.
    static let callContacts = "feature.calls.contacts"
    static let find = "feature.find"
    /// How a call ringing here is announced: CallsController.Alert, the pop-up unless changed.
    static let callAlert = "feature.calls.alert"
    /// A call pauses what plays on this Mac; on unless turned off.
    static let callPauseMedia = "feature.calls.pauseMedia"
    /// What a call paused plays again once it is over; on unless turned off.
    static let callResumeMedia = "feature.calls.resumeMedia"
    static let files = "feature.files"
    static let multiControl = "feature.multiControl"
    /// The side of the Mac each phone or tablet is on: [device id: MultiControlSide].
    static let multiControlSides = "feature.multiControl.sides"
    /// MultiControlShortcut.saved; empty means none.
    static let multiControlShortcut = "feature.multiControl.shortcut"
    static let budsSwitch = "feature.buds.autoSwitch"
    static let budsDevice = "feature.buds.device"
    static let secondScreen = "feature.secondScreen"
    /// Device ids with "Continua app" off; every other device has it on.
    static let continueAppsOff = "feature.continueApps.off"
    /// Ids of the phones whose media this Mac shows and controls.
    static let phoneMedia = "feature.phoneMedia"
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
    /// A notification for every text that arrives while texts are on (Messages page). On unless turned off.
    static let notifyTexts = "feature.texts.notify"
    /// The phone or tablet features use when none is chosen; empty means automatic.
    static let defaultDevice = "general.defaultDevice"
    /// A release build looks for updates by itself (Informazioni).
    static let autoUpdateCheck = "about.autoUpdateCheck"
    /// Updates include betas (Informazioni); unset follows the installed version.
    static let updateBetas = "about.updateBetas"
    /// The welcome screens were finished with Fine: they are not shown again.
    static let onboardingDone = "onboarding.done"
    /// The welcome screens were shown at least once. Tells a new user who signed in
    /// there and quit before Fine (shown again) from one who signed in before they
    /// existed (never shown).
    static let onboardingStarted = "onboarding.started"

    /// Preferences the user can reset from General. Account, keys and the device list are not here.
    private static let resettable = [clipboard, clipboardImages, clipboardHistory, calls, texts, callAlert, callPauseMedia, callResumeMedia, files, multiControl, multiControlSides, multiControlShortcut,
                                     budsSwitch, budsDevice, secondScreen, phoneMedia, continueAppsOff, openWindowAtLaunch, appearance,
                                     notifyConnections, notifyImages, notifyBattery, notifyMissedCalls, notifyTexts, callPhoneBook, callContacts,
                                     hideDockIcon, defaultDevice, find]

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
