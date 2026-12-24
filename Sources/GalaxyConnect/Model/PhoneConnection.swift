import AppKit
import Network
import GalaxyCore

/// One live connection to the account's phone: BLE transport, account
/// handshake, encrypted command session and the clipboard engine. When the
/// phone offers it, commands also flow over an authenticated Wi-Fi link.
@MainActor
final class PhoneConnection {
    enum State: Equatable {
        case searching(String)
        case authenticating
        case connected(peer: String)
        case waiting(String)
    }

    /// Where a command arrived, so its answer goes back the same way.
    private enum Route {
        case bluetooth
        case wifi(CommandLink)
    }

    var onState: ((State) -> Void)?
    var onClip: ((ClipText) -> Void)?
    var onImage: ((Data, String) -> Void)?
    var onHotspot: ((AutoHotspot.Credentials) -> Void)?
    /// The battery from a status reply, or nil when the device answered other commands
    /// but not the status request: phones answer it only while "Auto Hotspot" is on,
    /// and One UI turns that off with airplane mode.
    var onBattery: ((Int?) -> Void)?
    /// The app the device offers to continue here (Handoff), or nil when it stops.
    var onHandoff: ((Handoff.Announcement?) -> Void)?
    /// "Continua app" for this device: off, its announcements are ignored.
    var continueAppsEnabled = true {
        didSet { if !continueAppsEnabled { withdrawHandoff() } }
    }
    /// The phone's "My devices" panel asks to switch a feature on or off; return whether it worked.
    var onFeatureRequest: ((MyDeviceCommand.Request) async -> Bool)?
    /// A device other than ours authenticated on our LAN announcement: hand it to its connection.
    var onForeignLink: ((CommandLink, BluetoothAddress) -> Void)?
    /// Only one connection announces the Mac on the LAN (all devices find the same Mac).
    var hostsPresence = true
    /// Which device this is in the logs (its kind, e.g. "phone" or "tablet"): never its name or address.
    var logTag = "device" {
        didSet {
            #if DEBUG
            research.tag = logTag
            #endif
        }
    }
    #if DEBUG
    let research = ResearchRecorder()
    #endif
    /// The connected device's Wi-Fi address, from its offers in this session.
    private(set) var peerIP: String?

    private var profile: AccountProfile
    private let target: BluetoothAddress?
    private var transport: BLETransport?
    private var initiator: Handshake.Initiator?
    private var session: CommandSession?
    private var engine: ClipboardEngine
    private let resources = PhoneConnection.makeResources()
    private var keepAliveTimer: Timer?
    private var statusTimer: Timer?
    /// Waits for the answer to the latest status request.
    private var statusCheck: Task<Void, Never>?
    /// Whether the device sent anything since the latest status request: a device
    /// that answers nothing at all says nothing about its status setting.
    private var heardSinceStatusRequest = false
    private static let statusTimeout: Duration = .seconds(15)
    private var retryTask: Task<Void, Never>?
    /// Handed from each transport to the next: when to connect again, and to which device.
    private var linkMemory = BLETransport.Memory()
    /// Why the last link ended stays on screen for a moment, while the search already goes on.
    private var reasonTask: Task<Void, Never>?
    private static let reasonShown: Duration = .seconds(5)
    /// Bounds the time from the BLE connect to an authenticated session: CoreBluetooth
    /// connects never time out, so a phone gone mid-connect would block the link forever.
    private var linkWatchdog: Task<Void, Never>?
    private static let linkTimeout: Duration = .seconds(25)
    private var imageChannel: ImageChannel?
    private var wifiLinks: [CommandLink] = []
    private var commandListener: NWListener?
    private var featureReply: CheckedContinuation<Bool, Never>?
    private var featureWaiters: [UInt8: CheckedContinuation<FeatureProtocol.Reply, Never>] = [:]
    private var handoff = HandoffTracker()
    private var handoffTimer: Timer?
    /// `GET_DATA` requests on their way, per app: the page asked for and who waits for the answer.
    private var handoffWaiters: [UInt8: (id: UUID, announcement: Handoff.Announcement, waiters: [CheckedContinuation<Handoff.Result?, Never>])] = [:]
    /// Latest request per waiter: a timeout acts only if its request is still the current one.
    private var featureReplyToken = 0
    private var featureWaiterTokens: [UInt8: Int] = [:]
    private var uploads: [ObjectIdentifier: UploadConnection] = [:]
    /// The latest thing copied on this Mac while the link was down, and the pasteboard change it was.
    private var offlineCopy: (content: MacClipboard.Content, changeCount: Int, madeAt: ContinuousClock.Instant)?
    private var linkedAt = ContinuousClock.now
    private var running = false

    /// The phone's network as seen in its Wi-Fi offers, used to bridge routed LANs.
    private var phoneNetwork: ClipboardData.Network? = PhoneConnection.savedPhoneNetwork() {
        didSet {
            guard let phoneNetwork else { return }
            UserDefaults.standard.set(["ip": phoneNetwork.ip, "mask": phoneNetwork.mask, "bssid": phoneNetwork.bssid, "ssid": phoneNetwork.ssid],
                                      forKey: "experimental.lastPhoneNetwork")
        }
    }

    /// The phone's last known network, remembered across launches so the
    /// routed-LAN bridge works before the phone sends a new offer.
    static func savedPhoneNetwork() -> ClipboardData.Network? {
        guard let saved = UserDefaults.standard.dictionary(forKey: "experimental.lastPhoneNetwork") as? [String: String],
              let ip = saved["ip"], let mask = saved["mask"] else { return nil }
        return ClipboardData.Network(isWiFi: true, ip: ip, mask: mask, hardwareAddress: "", bssid: saved["bssid"] ?? "", ssid: saved["ssid"] ?? "")
    }

    /// Networks we tell the phone about. With the routed-LAN experiment on, and no
    /// shared subnet, a bridge entry with the phone's identity and our address is added.
    private func advertisedNetworks() -> [ClipboardData.Network] {
        let local = LocalNetworks.current()
        guard allowRouted else { return local }
        var phone = phoneNetwork
        if phone == nil, let text = UserDefaults.standard.string(forKey: "experimental.phoneSubnet") {
            phone = Self.network(cidr: text)
        }
        let out = WifiOffer.networks(local: local, phone: phone)
        if phone == nil { Log.link.info("Routed LAN: phone network still unknown") }
        if out.count != local.count { Log.link.info("Routed LAN: advertising bridge entry for subnet \(phone?.subnet ?? "?", privacy: .public)") }
        return out
    }

    /// "192.168.10.0/24" -> a Wi-Fi network description.
    static func network(cidr: String) -> ClipboardData.Network? {
        let parts = cidr.split(separator: "/")
        guard parts.count == 2, let bits = Int(parts[1]), (8...30).contains(bits) else { return nil }
        let mask = UInt32.max << UInt32(32 - bits)
        let maskText = [24, 16, 8, 0].map { String((mask >> UInt32($0)) & 0xFF) }.joined(separator: ".")
        return ClipboardData.Network(isWiFi: true, ip: String(parts[0]), mask: maskText, hardwareAddress: "")
    }

    /// Experiment: also connect to phone addresses on other (routed) private subnets.
    private var allowRouted: Bool { UserDefaults.standard.object(forKey: "experimental.routedLAN") as? Bool ?? true }

    /// Features (1...10) this Mac declares to the phone's "My devices" panel:
    /// Multi Control, and Second screen (shown on tablets; it runs over the USB cable).
    /// Override with `defaults write <bundle> experimental.continuityFeatures -array -int 2 -int 5`.
    static let defaultFeatures: Set<Int> = [2, 9]

    /// The override, read as numbers or as strings (`-array 2 5` stores strings).
    static func featureOverride(_ defaults: UserDefaults) -> Set<Int>? {
        guard let values = defaults.array(forKey: "experimental.continuityFeatures") else { return nil }
        return Set(values.compactMap { ($0 as? Int) ?? ($0 as? String).flatMap { Int($0) } })
    }

    /// Our resource tree. Its sequence is bumped whenever the declared features
    /// change, so the phone fetches them again.
    static func makeResources() -> DeviceResources {
        let defaults = UserDefaults.standard
        let features = featureOverride(defaults) ?? defaultFeatures
        let bits = Int(DeviceResources.availabilityBits(features))
        var sequence = UInt8(clamping: defaults.object(forKey: "resources.sequence") as? Int ?? 1)
        if defaults.object(forKey: "resources.availability") as? Int != bits {
            sequence = sequence >= 127 ? 1 : sequence + 1
            defaults.set(Int(sequence), forKey: "resources.sequence")
            defaults.set(bits, forKey: "resources.availability")
        }
        return .computer(features: features, sequence: sequence)
    }

    private static let localSequenceKey = "clipboard.localSequence"
    private static let contextSequenceKey = "clipboard.contextSequence"

    init(profile: AccountProfile, target: BluetoothAddress?) {
        self.profile = profile
        self.target = target
        let defaults = UserDefaults.standard
        engine = ClipboardEngine(
            local: profile.localAddress,
            localSequence: UInt8(clamping: defaults.object(forKey: Self.localSequenceKey) as? Int ?? 1),
            contextSequence: UInt8(clamping: defaults.object(forKey: Self.contextSequenceKey) as? Int ?? 31)
        )
        engine.contextExtras = UserDefaults.standard.object(forKey: "experimental.continuityContext") as? Bool ?? true
            ? resources.contextItems : [0x17, resources.sequence]
    }

    private var clipboardEnabled: Bool { UserDefaults.standard.object(forKey: Prefs.clipboard) as? Bool ?? true }
    private var imagesEnabled: Bool { UserDefaults.standard.object(forKey: Prefs.clipboardImages) as? Bool ?? true }
    private var readyWifi: CommandLink? { wifiLinks.first { $0.ready } }

    func start() {
        guard !running else { return }
        running = true
        open()
    }

    func stop() {
        running = false
        retryTask?.cancel()
        retryTask = nil
        hideReason()
        teardown()
        MacClipboard.shared.remove(self)
        offlineCopy = nil
        transport?.close()
        transport = nil
    }

    /// The account key was renewed. A link that is up has its own key and stays; new ones use this.
    func renew(_ profile: AccountProfile) {
        self.profile = profile
        imageChannel?.profile = profile
        // The announcement is sealed with the key: devices could no longer tell it is this account's.
        if presence != nil {
            presence?.cancel()
            presence = nil
            startPresence()
        }
    }

    // MARK: Bluetooth

    private func open() {
        guard running, let fingerprint = profile.accountFingerprint else { return }
        let transport = BLETransport(fingerprint: fingerprint, target: target, memory: linkMemory)
        transport.onEvent = { [weak self, weak transport] event in
            MainActor.assumeIsolated {
                guard let self, let transport, transport === self.transport else { return }
                self.handle(event)
            }
        }
        self.transport = transport
        showSearching()
        transport.start()
    }

    private func showSearching() {
        guard reasonTask == nil else { return }
        onState?(.searching(String(localized: "Cerco il telefono…")))
    }

    private func hideReason() {
        reasonTask?.cancel()
        reasonTask = nil
    }

    private func show(reason: String) {
        hideReason()
        onState?(.waiting(reason))
        reasonTask = Task { [weak self] in
            try? await Task.sleep(for: Self.reasonShown)
            guard !Task.isCancelled, let self else { return }
            self.reasonTask = nil
            self.showSearching()
        }
    }

    private func handle(_ event: BLETransport.Event) {
        switch event {
        case .state(let text):
            hideReason()
            onState?(.searching(text))
        case .scanning:
            showSearching()
        case .connecting:
            hideReason()
            onState?(.searching(String(localized: "Telefono trovato, mi collego…")))
            linkWatchdog?.cancel()
            linkWatchdog = Task { [weak self, weak transport = self.transport] in
                try? await Task.sleep(for: Self.linkTimeout)
                guard !Task.isCancelled, let self, let transport, transport === self.transport else { return }
                Log.link.error("Link not ready in time, starting over")
                transport.close(String(localized: "Il telefono non ha completato il collegamento in tempo."))
            }
        case .opened:
            do {
                let initiator = try Handshake.Initiator(profile: profile, expectedPeer: target)
                self.initiator = initiator
                onState?(.authenticating)
                transport?.send(try initiator.hello().framed)
            } catch {
                transport?.close(String(describing: error))
            }
        case .frame(let data):
            do {
                try receiveBluetooth(data)
            } catch {
                Log.link.error("Receive failed: \(LoggableError.describe(error), privacy: .public)")
                transport?.close(String(describing: error))
            }
        case .advertisement(let context):
            guard session != nil else { return }
            #if DEBUG
            research.observe(advertisement: context)
            #endif
            observeHandoff(context)
            guard clipboardEnabled else { return }
            settleOfflineCopy(context: context, fromAdvertisement: true)
            // Ask on Bluetooth, where the event came from: a Wi-Fi link may be dead without us knowing yet.
            perform((try? engine.observed(advertisement: context)) ?? [], via: .bluetooth)
        case .unavailable(let reason):
            // No retries: the transport waits for Bluetooth to become usable and goes on by itself.
            teardown()
            hideReason()
            onState?(.waiting(reason))
        case .closed(let reason):
            teardown()
            if let transport { linkMemory = transport.memory }
            transport = nil
            guard running else { return }
            show(reason: reason)
            // Listen again at once. When to connect is up to `ConnectBackoff`. In a task, because
            // the link can close in the middle of handling what arrived on it.
            retryTask = Task { [weak self] in
                guard !Task.isCancelled else { return }
                self?.open()
            }
        }
    }

    private func receiveBluetooth(_ frame: Data) throws {
        let packet = try CommandPacket(decoding: frame)
        guard let session else {
            guard let initiator else { return }
            let (confirmation, result) = try initiator.finish(packet)
            Log.link.info("Handshake complete")
            transport?.send(confirmation.framed)
            // A failed write closes the link and tears everything down before returning.
            guard let transport else { return }
            transport.authenticated()
            self.initiator = nil
            linkWatchdog?.cancel()
            linkWatchdog = nil
            self.session = CommandSession(result: result, revision: profile.revision)
            onState?(.connected(peer: result.peer.name))
            didConnect()
            return
        }
        try process(packet, session.open(packet), via: .bluetooth)
    }

    // MARK: Incoming commands (any route)

    private func process(_ packet: CommandPacket, _ command: Command, via route: Route) throws {
        let routeName: String
        switch route {
        case .wifi: routeName = "wifi"
        case .bluetooth: routeName = "ble"
        }
        if DebugLog.verbose { Log.link.info("RX[\(self.logTag, privacy: .public)/\(routeName, privacy: .public)] handler \(packet.handler, privacy: .public) command \(command.id, privacy: .public) kind \(command.kind, privacy: .public) bytes \(command.payload.count, privacy: .public)") }
        heardSinceStatusRequest = true
        settleOfflineCopy(context: packet.extendedContext, fromAdvertisement: false)

        if packet.handler == CommandPacket.Handler.communication.rawValue, command.id == 1 || command.id == 2,
           command.kind == Command.Kind.request.rawValue, let offer = WifiOffer.parse(command.payload) {
            let networks = offer.endpoints.map { "\($0.subnet ?? "?")/\($0.mask ?? "?") port \($0.port)" }.joined(separator: ", ")
            Log.link.info("Phone Wi-Fi offer (command \(command.id, privacy: .public)): \(networks, privacy: .public)")
            if let first = offer.endpoints.first(where: { $0.id?.isEmpty == false }) ?? offer.endpoints.first {
                peerIP = first.ip
                // Phones omit MASK in offers; home networks are /24.
                phoneNetwork = ClipboardData.Network(isWiFi: true, ip: first.ip, mask: first.mask ?? "255.255.255.0", hardwareAddress: "",
                                                     bssid: first.id ?? "", ssid: first.ssid ?? "")
            }
        }
        if packet.handler == CommandPacket.Handler.sdkClient.rawValue,
           let app = command.payload.first, let waiter = featureWaiters[app],
           let reply = FeatureProtocol.reply(command, appID: app) {
            featureWaiters[app] = nil
            waiter.resume(returning: reply)
            return
        }
        if packet.handler == CommandPacket.Handler.sdkClient.rawValue, ClipboardFeature.isPhoneRequest(command) {
            // The phone opens the clipboard core session itself (e.g. for an image copy).
            // Accept, so it does not stay "busy" and block every other feature.
            Log.clipboard.info("Phone requested the clipboard session; accepting")
            Task { [weak self] in
                guard let self else { return }
                do {
                    let port = try await self.commandPort()
                    self.send(.sdkClient, try ClipboardFeature.accept(local: self.profile.localAddress, networks: self.advertisedNetworks(), commandPort: port), via: route)
                } catch {
                    Log.clipboard.error("Clipboard session accept failed: \(LoggableError.describe(error), privacy: .public)")
                }
            }
            return
        }
        if let accepted = ClipboardFeature.accepted(command), packet.handler == CommandPacket.Handler.sdkClient.rawValue {
            Log.clipboard.info("Clipboard core session reply: \(accepted ? "accepted" : "refused", privacy: .public)")
            let pending = featureReply
            featureReply = nil
            pending?.resume(returning: accepted)
            return
        }
        #if DEBUG
        if research.observe(packet, command, fingerprint: profile.accountFingerprint) { return }
        #endif
        observeHandoff(packet.extendedContext)
        // No return: the clipboard engine still reads the context these packets carry.
        if let reply = Handoff.reply(handler: packet.handler, command: command) {
            handoffWaiters.removeValue(forKey: reply.app)?.waiters.forEach { $0.resume(returning: reply.result) }
        }
        if packet.handler == RemoteMedia.handler {
            if let event = RemoteMedia.parse(handler: packet.handler, command: command) { handleRemoteMedia(event, via: route) }
            return
        }
        if packet.handler == DeviceResources.handler {
            if let reply = resources.reply(to: command) {
                Log.link.info("Resources requested (command \(command.id, privacy: .public)), replying \(reply.payload.count, privacy: .public) bytes")
                send(.resources, reply, via: route)
            }
            return
        }
        if let request = MyDeviceCommand.request(handler: packet.handler, command: command) {
            Log.link.info("My devices: feature \(request.feature, privacy: .public) \(request.on ? "on" : "off", privacy: .public)")
            Task { [weak self] in
                guard let self else { return }
                let ok = await self.onFeatureRequest?(request) ?? false
                Log.link.info("My devices: feature \(request.feature, privacy: .public) \(ok ? "done" : "failed", privacy: .public)")
                self.send(.myDevice, request.reply(success: ok), via: route)
            }
            return
        }
        if let reply = AutoHotspot.parse(handler: packet.handler, command: command) {
            switch reply {
            case .credentials(let credentials): onHotspot?(credentials)
            case .status(let status):
                statusCheck?.cancel()
                statusCheck = nil
                if let battery = status.battery { onBattery?(battery) }
            }
            return
        }
        if packet.handler == CommandPacket.Handler.clipboard.rawValue, command.id == 1, command.kind == Command.Kind.request.rawValue {
            Log.clipboard.info("Phone requested the Mac clip (GET_CLIP)")
        }
        let outputs: [ClipboardEngine.Output]
        do {
            outputs = try engine.handle(handler: packet.handler, command: command, context: packet.extendedContext)
        } catch {
            // The packet itself was authentic: a clip we can't read (e.g. too large) is no reason to drop the link.
            Log.clipboard.error("Clipboard command \(command.id, privacy: .public) ignored: \(LoggableError.describe(error), privacy: .public)")
            return
        }
        perform(clipboardEnabled ? outputs : outputs.filter { !$0.isClipboard }, via: route)
    }

    // MARK: Sending

    /// Sends on `route`, or on Wi-Fi when available, else Bluetooth.
    private func send(_ handler: CommandPacket.Handler, _ command: Command, via route: Route? = nil) {
        let context = engine.nextContext()
        let via: String = switch route {
        case .some(.wifi(let link)) where link.ready: "wifi"
        case .some(.bluetooth): "ble"
        default: readyWifi != nil ? "wifi" : "ble"
        }
        if DebugLog.verbose { Log.link.info("TX[\(self.logTag, privacy: .public)/\(via, privacy: .public)] handler \(handler.rawValue, privacy: .public) command \(command.id, privacy: .public) kind \(command.kind, privacy: .public) bytes \(command.payload.count, privacy: .public)") }
        switch route {
        case .some(.wifi(let link)) where link.ready:
            link.send(handler, command, context: context)
        case .some(.bluetooth):
            sendBluetooth(handler, command, context: context)
        default:
            if let link = readyWifi { link.send(handler, command, context: context) } else { sendBluetooth(handler, command, context: context) }
        }
    }

    private func sendBluetooth(_ handler: CommandPacket.Handler, _ command: Command, context: Data) {
        guard var session else { return }
        if let data = try? session.frame(handler: handler, command: command, extendedContext: context) {
            self.session = session
            transport?.send(data)
        }
    }

    /// Asks a Galaxy Tab to start (or stop) Second screen for this Mac.
    @discardableResult
    func requestSecondScreen(start: Bool, usb: Bool) -> Bool {
        guard session != nil else { return false }
        // The tablet finds us again by MCF_ID = hash of our lower-case address (as the id).
        let id = SecondScreen.deviceID(profile.localAddress)
        send(.sdkClient, SecondScreen.request(start: start, deviceID: id,
                                              deviceName: MacName.current, mcfID: String(id), usb: usb))
        return true
    }

    // MARK: Remote media (photo or document scan taken on the device)

    enum RemoteMediaUpdate {
        /// The device opened its camera: the user takes the picture there.
        case cameraOpen
        case file(Data, name: String)
        /// A document scan returned as text, already on the clipboard.
        case text(String)
        /// Every file arrived.
        case done
        case failed(String)
    }

    var onRemoteMedia: ((RemoteMediaUpdate) -> Void)?
    private var mediaRequest: (id: Int, kind: RemoteMedia.Kind)?
    private var mediaFilesReceived = 0

    /// Asks the device to take a photo or scan a document. Progress arrives through `onRemoteMedia`.
    @discardableResult
    func requestRemoteMedia(_ kind: RemoteMedia.Kind) -> Bool {
        guard session != nil else { return false }
        if let previous = mediaRequest { send(.remoteMedia, RemoteMedia.cancel(id: previous.id)) }
        let id = Int.random(in: 1...30_000)
        mediaRequest = (id, kind)
        mediaFilesReceived = 0
        Log.link.info("Remote media: asking for kind \(kind.rawValue, privacy: .public)")
        send(.remoteMedia, RemoteMedia.request(id: id, kind: kind))
        return true
    }

    func cancelRemoteMedia() {
        guard let request = mediaRequest else { return }
        send(.remoteMedia, RemoteMedia.cancel(id: request.id))
        imageChannel?.stopMedia()
        mediaRequest = nil
    }

    private func handleRemoteMedia(_ event: RemoteMedia.Event, via route: Route) {
        Log.link.info("Remote media: \(String(describing: event), privacy: .public)")
        guard let request = mediaRequest else { return }
        switch event {
        case .answer(code: RemoteMedia.Code.accepted):
            onRemoteMedia?(.cameraOpen)
            openMediaChannel()
        case .answer(let code):
            failRemoteMedia(RemoteMedia.reason(code))
        case .media(code: RemoteMedia.Code.mediaReady, let files) where !files.isEmpty:
            send(.remoteMedia, RemoteMedia.ready(id: request.id, kind: request.kind), via: route)
        case .media(let code, _):
            failRemoteMedia(RemoteMedia.reason(code))
        case .cancelled:
            break
        }
    }

    private func failRemoteMedia(_ reason: String) {
        guard mediaRequest != nil else { return }
        mediaRequest = nil
        imageChannel?.stopMedia()
        onRemoteMedia?(.failed(reason))
    }

    /// The channel the device sends its photo or scan on (handler 10 data channel).
    private func openMediaChannel() {
        let channel = dataChannel()
        Task { [weak self] in
            guard let self else { return }
            do {
                let port = try await channel.port()
                let networks = self.advertisedNetworks()
                guard !networks.isEmpty else {
                    self.failRemoteMedia(String(localized: "Il Mac non è collegato a una rete: la foto arriva via Wi-Fi."))
                    return
                }
                let name = ClipboardData.channelName()
                channel.expectMedia(name: name)
                self.send(.communication, try ClipboardData.channelRequest(local: self.profile.localAddress, name: name, networks: networks,
                                                                           port: port, handler: RemoteMedia.handler))
            } catch {
                self.failRemoteMedia(String(localized: "Impossibile ricevere la foto: \(error.localizedDescription)"))
            }
        }
    }

    #if DEBUG
    // MARK: Research hooks (Research/README.md)

    /// Asks the device for its whole resource tree; `research` saves the answer.
    func requestResources() {
        guard session != nil else { return }
        send(.resources, Command(id: 1, kind: .request, payload: Data()))
    }

    /// Sends any command on a handler the device registers (`debug.rawCommand`).
    func sendRaw(handler: UInt64, command: UInt64, kind: Command.Kind, payload: Data) {
        guard session != nil, let target = CommandPacket.Handler(rawValue: handler) else { return }
        research.sent(handler: handler, command: command, kind: kind, payload: payload)
        send(target, Command(id: command, kind: kind, payload: payload))
    }
    #endif

    // MARK: Continue apps (Handoff, handler 3)

    private func observeHandoff(_ context: Data) {
        guard continueAppsEnabled, !context.isEmpty, let change = handoff.observe(context) else { return }
        report(change)
    }

    private func report(_ change: HandoffTracker.Change) {
        switch change {
        case .offer(let announcement):
            Log.link.info("Handoff: \(self.logTag, privacy: .public) offers app \(announcement.app, privacy: .public) sequence \(announcement.sequence, privacy: .public) version \(announcement.version, privacy: .public)")
            watchHandoff()
            onHandoff?(announcement)
        case .withdraw:
            Log.link.info("Handoff: \(self.logTag, privacy: .public) stopped offering")
            stopWatchingHandoff()
            onHandoff?(nil)
        }
    }

    /// While something is offered: withdraws it once the device stops announcing it, even when no new context arrives.
    private func watchHandoff() {
        guard handoffTimer == nil else { return }
        handoffTimer = .repeatingInMenus(every: 2, tolerance: 0.5) { [weak self] in
            guard let self, let change = self.handoff.expire() else { return }
            self.report(change)
        }
    }

    private func stopWatchingHandoff() {
        handoffTimer?.invalidate()
        handoffTimer = nil
    }

    private func withdrawHandoff() {
        stopWatchingHandoff()
        guard handoff.current != nil else { return }
        handoff.reset()
        onHandoff?(nil)
    }

    /// Asks the device for the data of the app it offers (`GET_DATA`). Nil when it does not answer.
    func fetchHandoff(_ announcement: Handoff.Announcement) async -> Handoff.Result? {
        let app = announcement.app
        // Answers carry only the app: one asked for the page before may bring that page. Wait for it, then ask.
        while let pending = handoffWaiters[app], pending.announcement != announcement {
            _ = await withCheckedContinuation { handoffWaiters[app]?.waiters.append($0) }
        }
        guard session != nil else { return nil }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Handoff.Result?, Never>) in
            // A request already on its way for the same page answers this one too.
            if handoffWaiters[app] != nil {
                handoffWaiters[app]?.waiters.append(continuation)
                return
            }
            let id = UUID()
            handoffWaiters[app] = (id, announcement, [continuation])
            send(.handoff, Handoff.getData(app: app))
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard let self, self.handoffWaiters[app]?.id == id else { return }
                self.handoffWaiters.removeValue(forKey: app)?.waiters.forEach { $0.resume(returning: nil) }
            }
        }
    }

    /// Tells the device its data was used here (`DATA_RECEIVED`).
    func acknowledgeHandoff(app: UInt8) {
        guard session != nil else { return }
        send(.handoff, Handoff.dataReceived(app: app))
    }

    /// Asks for the status, which carries the battery. The answer arrives through `onBattery`.
    func requestStatus() {
        guard session != nil else { return }
        heardSinceStatusRequest = false
        send(.sdkClient, AutoHotspot.statusRequest())
        statusCheck?.cancel()
        statusCheck = Task { [weak self] in
            try? await Task.sleep(for: Self.statusTimeout)
            guard let self, !Task.isCancelled, self.session != nil else { return }
            self.statusCheck = nil
            guard self.heardSinceStatusRequest else { return }
            Log.link.info("No status reply from \(self.logTag, privacy: .public): Auto Hotspot is probably off")
            self.onBattery?(nil)
        }
    }

    /// Asks the phone to turn on its hotspot. The answer arrives through `onHotspot`.
    @discardableResult
    func requestHotspot() -> Bool {
        guard session != nil else { return false }
        send(.sdkClient, AutoHotspot.activationRequest())
        return true
    }

    /// Announces this Mac on the LAN as `_mcfds._tcp`, like a Galaxy Book, so the
    /// phone can list it among nearby devices and connect to it over Wi-Fi.
    private var presence: NWListener?

    private func startPresence() {
        guard hostsPresence, presence == nil, let record = try? LANRecord.make(profile: profile) else { return }
        do {
            let listener = try NWListener(using: .phoneLink, on: .any)
            listener.service = NWListener.Service(name: record.name, type: LANRecord.serviceType, domain: "local.",
                                                  txtRecord: NWTXTRecord(["DEVICE_ID": record.deviceID]))
            listener.newConnectionHandler = { [weak self] connection in
                MainActor.assumeIsolated {
                    guard let self, self.admitInboundLink(limit: 4) else { connection.cancel(); return }
                    Log.link.info("A device connected through the LAN announcement")
                    self.adopt(CommandLink(socket: FramedSocket(connection: connection), profile: self.profile, role: .responder), label: "lan")
                }
            }
            listener.serviceRegistrationUpdateHandler = { change in
                if case .add = change { Log.link.info("LAN announcement published") }
            }
            listener.start(queue: .main)
            presence = listener
        } catch {
            Log.link.error("LAN announcement failed: \(LoggableError.describe(error), privacy: .public)")
        }
    }

    private func didConnect() {
        startPresence()
        perform(ClipboardEngine.opening, via: .bluetooth)
        #if DEBUG
        if ResearchRecorder.dumpResources { requestResources() }
        #endif
        // Status replies carry the phone battery; refresh every few minutes.
        requestStatus()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.requestStatus() }
        }
        linkedAt = .now
        // From the first link on, also while it is down: see `offlineCopy`.
        MacClipboard.shared.add(self) { [weak self] content, count in self?.copied(content, changeCount: count) }
        // The phone drops a Bluetooth peer it has not heard from for 25 s
        // ("onDeviceLost"), and with it our place in its "My devices" panel.
        // Keep-alives (command 3) do not refresh it; a ping (command 9) goes
        // through the normal path and updates our context.
        keepAliveTimer = .repeatingInMenus(every: 10) { [weak self] in
            guard let self, var session = self.session,
                  let data = try? session.frame(handler: .communication, command: Command(id: 9, kind: .request),
                                                extendedContext: self.engine.nextContext()) else { return }
            self.session = session
            self.transport?.send(data)
        }
    }

    private func teardown() {
        linkWatchdog?.cancel()
        linkWatchdog = nil
        // The photo or scan would come back on the channel closed below: end the
        // request now, or the Mac keeps waiting once the camera has opened.
        failRemoteMedia(String(localized: "Il collegamento con il dispositivo si è interrotto. Riprova quando è di nuovo collegato."))
        imageChannel?.stop()
        imageChannel = nil
        wifiLinks.forEach { $0.close() }
        wifiLinks = []
        commandListener?.cancel()
        commandListener = nil
        sdkListener?.cancel()
        sdkListener = nil
        sdkKeys = []
        presence?.cancel()
        presence = nil
        inboundFeatures.forEach { $0.close() }
        inboundFeatures = []
        let pending = featureReply
        featureReply = nil
        pending?.resume(returning: false)
        let waiters = featureWaiters
        featureWaiters = [:]
        waiters.values.forEach { $0.resume(returning: .refused(String(localized: "connessione chiusa"))) }
        keepAliveTimer?.invalidate()
        keepAliveTimer = nil
        statusTimer?.invalidate()
        statusTimer = nil
        withdrawHandoff()
        let handoffs = handoffWaiters
        handoffWaiters = [:]
        handoffs.values.flatMap(\.waiters).forEach { $0.resume(returning: nil) }
        statusCheck?.cancel()
        statusCheck = nil
        session = nil
        initiator = nil
    }

    // MARK: Wi-Fi command links

    private func adopt(_ link: CommandLink, label: String, start: Bool = true) {
        link.onReady = { [weak self, weak link] in
            Log.link.info("Wi-Fi command link up (\(label, privacy: .public))")
            // Links accepted on our listeners may belong to another device of the account.
            guard let self, let link, let peer = link.peer, let target = self.target, peer != target, let handoff = self.onForeignLink else { return }
            self.wifiLinks.removeAll { $0 === link }
            handoff(link, peer)
        }
        link.onCommand = { [weak self, weak link] packet, command in
            guard let self, let link else { return }
            do { try self.process(packet, command, via: .wifi(link)) } catch {
                Log.link.error("Wi-Fi command failed: \(LoggableError.describe(error), privacy: .public)")
            }
        }
        link.onClose = { [weak self, weak link] reason in
            Log.link.info("Wi-Fi command link closed (\(label, privacy: .public)): \(reason, privacy: .public)")
            self?.wifiLinks.removeAll { $0 === link }
        }
        wifiLinks.append(link)
        if start { link.start() }
    }

    /// Whether a listener may take another inbound command link. Only authenticated links count
    /// toward `limit`: anyone on the LAN can open sockets, and idle ones must not keep the device out.
    private func admitInboundLink(limit: Int) -> Bool {
        let pending = wifiLinks.filter { $0.isInbound && !$0.ready }
        switch InboundAdmission.decide(authenticated: wifiLinks.count { $0.ready }, pending: pending.count, limit: limit) {
        case .accept:
            return true
        case .acceptClosingOldestPending:
            Log.link.info("Too many Wi-Fi links in the handshake; closing the oldest")
            pending.first?.close()
            return true
        case .refuse:
            return false
        }
    }

    /// Takes over a Wi-Fi link that authenticated our device on another connection's listener.
    func adoptHandedOver(_ link: CommandLink) {
        Log.link.info("Wi-Fi command link handed over from another connection")
        adopt(link, label: "lan", start: false)
    }

    /// The phone offered to move commands to Wi-Fi.
    private func accept(offer channel: String?, endpoints: [WifiOffer.Endpoint], via route: Route) {
        let local = LocalNetworks.current()
        let chosen = WifiOffer.choose(endpoints, local: local, allowRouted: allowRouted)
        Log.link.info("Handover offer: \(chosen == nil ? "declined" : "accepted", privacy: .public)")
        send(.communication, Command(id: 1, kind: .response, payload: WifiOffer.reply(channel: channel, accepted: chosen != nil)), via: route)
        guard let chosen, readyWifi == nil else { return }
        adopt(CommandLink(socket: FramedSocket(host: chosen.ip, port: chosen.port), profile: profile,
                          role: .initiator(channel: channel, expectedPeer: target)), label: "handover")
    }

    /// Listener the phone may connect to for the clipboard core session.
    /// Concurrent callers wait on the listener already being set up instead of creating another.
    private func commandPort() async throws -> UInt16 {
        let listener: NWListener
        if let existing = commandListener {
            listener = existing
        } else {
            listener = try NWListener(using: .phoneLink, on: .any)
            commandListener = listener
            listener.newConnectionHandler = { [weak self] connection in
                MainActor.assumeIsolated {
                    guard let self, self.admitInboundLink(limit: 3) else { connection.cancel(); return }
                    self.adopt(CommandLink(socket: FramedSocket(connection: connection), profile: self.profile, role: .responder), label: "inbound")
                }
            }
            listener.start(queue: .main)
        }
        guard let port = try await Self.port(of: listener) else {
            // Drop it so the next attempt starts over; teardown may already have replaced it.
            if commandListener === listener { listener.cancel(); commandListener = nil }
            throw GalaxyError.rejected(String(localized: "Nessuna porta per il canale di comando."))
        }
        return port
    }

    /// Waits up to 5 s for a started listener to be ready; nil if it fails or is stopped meanwhile.
    /// Until it is ready, `port` reads 0 rather than nil, so the state is what tells it is bound.
    private static func port(of listener: NWListener) async throws -> UInt16? {
        for _ in 0..<500 {
            switch listener.state {
            case .ready:
                if let port = listener.port?.rawValue, port != 0 { return port }
            case .failed, .cancelled: return nil
            default: break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    /// Asks the phone to open an SDK feature (Storage Share = 10, Multi Control = 1).
    /// Returns where to connect and the app key for its handshake.
    func startFeature(appID: UInt8) async throws -> (ip: String, port: UInt16, keys: [Data]) {
        guard let bleKey = session?.sessionKey else { throw GalaxyError.rejected(String(localized: "Il telefono non è collegato.")) }
        // The app key derives from a command key; try the Wi-Fi link's first, then Bluetooth's.
        let keys = try [readyWifi?.sessionKey, bleKey].compactMap { $0 }.map { try FeatureProtocol.appKey(sessionKey: $0, appID: appID) }
        // Samsung's own client always offers an SDK listener port; the phone refuses PT 0 for some features.
        sdkKeys = keys
        let sdkPort = try await sdkListenerPort()
        let request = try FeatureProtocol.request(appID: appID, local: profile.localAddress, networks: advertisedNetworks(),
                                                  sdkPort: sdkPort, commandPort: try await commandPort())
        let reply = await withCheckedContinuation { (continuation: CheckedContinuation<FeatureProtocol.Reply, Never>) in
            featureWaiters[appID]?.resume(returning: .refused(String(localized: "richiesta sostituita")))
            featureWaiters[appID] = continuation
            let token = (featureWaiterTokens[appID] ?? 0) &+ 1
            featureWaiterTokens[appID] = token
            send(.sdkClient, request)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(45))
                guard let self, self.featureWaiterTokens[appID] == token,
                      let waiter = self.featureWaiters.removeValue(forKey: appID) else { return }
                waiter.resume(returning: .refused(String(localized: "il telefono non ha risposto (controlla la richiesta sul telefono)")))
            }
        }
        switch reply {
        case .endpoint(let ip, let port):
            Log.link.info("Feature \(appID, privacy: .public) endpoint received")
            return (ip, port, keys)
        case .refused(let reason):
            Log.link.info("Feature \(appID, privacy: .public) refused: \(reason, privacy: .public)")
            throw GalaxyError.rejected(String(localized: "Il telefono ha rifiutato: \(reason)."))
        }
    }

    private var sdkListener: NWListener?
    /// App keys of the latest feature request: the listener is shared, so inbound sockets use these.
    private var sdkKeys: [Data] = []
    private var inboundFeatures: [FeatureConnection] = []

    /// Listener the phone may use for feature sockets; inbound sockets are authenticated and logged.
    /// Concurrent callers wait on the listener already being set up instead of creating another.
    private func sdkListenerPort() async throws -> UInt16 {
        let listener: NWListener
        if let existing = sdkListener {
            listener = existing
        } else {
            listener = try NWListener(using: .tcp, on: .any)
            sdkListener = listener
            listener.newConnectionHandler = { [weak self] connection in
                MainActor.assumeIsolated {
                    guard let self else { connection.cancel(); return }
                    let pending = self.inboundFeatures.filter { !$0.isAuthenticated }
                    switch InboundAdmission.decide(authenticated: self.inboundFeatures.count - pending.count, pending: pending.count, limit: 3) {
                    case .accept: break
                    case .acceptClosingOldestPending: pending.first?.close()
                    case .refuse: connection.cancel(); return
                    }
                    Log.link.info("Phone opened an inbound feature socket")
                    let feature = FeatureConnection(socket: FramedSocket(connection: connection), keys: self.sdkKeys)
                    feature.onClose = { [weak self, weak feature] _ in self?.inboundFeatures.removeAll { $0 === feature } }
                    self.inboundFeatures.append(feature)
                    feature.start()
                }
            }
            listener.start(queue: .main)
        }
        guard let port = try await Self.port(of: listener) else {
            // Drop it so the next attempt starts over; teardown may already have replaced it.
            if sdkListener === listener { listener.cancel(); sdkListener = nil }
            throw GalaxyError.rejected(String(localized: "Nessuna porta per la funzione."))
        }
        return port
    }

    /// The phone wants our image: open the clipboard core session (app 102) first.
    private func prepareImageSession(sequence: UInt8, via route: Route) {
        Task { [weak self] in
            guard let self else { return }
            let transport = self.transport
            var ready = readyWifi != nil
            if !ready {
                do {
                    let networks = advertisedNetworks()
                    let port = try await commandPort()
                    let request = try ClipboardFeature.request(local: profile.localAddress, networks: networks, commandPort: port)
                    let accepted = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                        self.featureReply?.resume(returning: false)
                        self.featureReply = continuation
                        self.featureReplyToken &+= 1
                        let token = self.featureReplyToken
                        self.send(.sdkClient, request, via: route)
                        Task { [weak self] in
                            try? await Task.sleep(for: .seconds(10))
                            guard let self, self.featureReplyToken == token, let pending = self.featureReply else { return }
                            self.featureReply = nil
                            pending.resume(returning: false)
                        }
                    }
                    // Give the phone time to open its Wi-Fi command link. If it refused, it opens none.
                    for _ in 0..<150 where accepted && readyWifi == nil { try await Task.sleep(for: .milliseconds(100)) }
                    ready = accepted
                    Log.clipboard.info("Image session: feature \(accepted ? "ok" : "refused", privacy: .public), wifi link \(self.readyWifi == nil ? "missing" : "up", privacy: .public)")
                } catch {
                    Log.clipboard.error("Image session failed: \(LoggableError.describe(error), privacy: .public)")
                }
            }
            // The answer belongs to the link the question came on, not to one opened since.
            guard session != nil, transport === self.transport else { return }
            perform(engine.imageSession(sequence: sequence, ready: ready), via: route)
        }
    }

    /// The phone opened a data channel request for our image.
    private func upload(channel: String, endpoints: [WifiOffer.Endpoint], sequence: UInt8, data: Data, via route: Route) {
        let chosen = WifiOffer.choose(endpoints, local: LocalNetworks.current(), allowRouted: allowRouted)
        Log.clipboard.info("Upload channel request: \(chosen == nil ? "no reachable endpoint" : "connecting", privacy: .public), \(data.count, privacy: .public) bytes")
        send(.communication, Command(id: 2, kind: .response, payload: WifiOffer.reply(channel: channel, accepted: chosen != nil)), via: route)
        guard let chosen else { return }
        let connection = UploadConnection(host: chosen.ip, port: chosen.port, channel: channel, profile: profile, sequence: sequence, data: data)
        let id = ObjectIdentifier(connection)
        connection.onFinish = { [weak self] result in
            self?.uploads[id] = nil
            switch result {
            case .success: Log.clipboard.info("Image delivered to the phone")
            case .failure(let error): Log.clipboard.error("Image upload failed: \(LoggableError.describe(error), privacy: .public)")
            }
        }
        uploads[id] = connection
        connection.start()
    }

    // MARK: Clipboard

    /// Something was copied on this Mac.
    private func copied(_ content: MacClipboard.Content, changeCount: Int) {
        guard session != nil else {
            offlineCopy = (content, changeCount, .now)
            return
        }
        offlineCopy = nil
        announce(content)
    }

    /// Linked again after something was copied on this Mac: announces it now, unless the phone also copied
    /// something, which must not be replaced. Waits until what the phone sends tells.
    private func settleOfflineCopy(context: Data, fromAdvertisement: Bool) {
        guard let copy = offlineCopy, session != nil,
              let decision = engine.offlineCopy(madeAgo: copy.madeAt.duration(to: .now) / .seconds(1), context: context,
                                                fromAdvertisement: fromAdvertisement,
                                                linkedFor: linkedAt.duration(to: .now) / .seconds(1)) else { return }
        offlineCopy = nil
        // Cleared or replaced since, for example by another device or a password manager.
        let current = NSPasteboard.general.changeCount == copy.changeCount
        let outcome = switch decision {
        case .phoneCopied: "not sent, the device copied something too"
        case .tooOld: "not sent, too old to tell whether the device copied something later"
        case .send: current ? "announcing it" : "not sent, no longer on the clipboard"
        }
        Log.clipboard.info("Copy made while \(self.logTag, privacy: .public) was away: \(outcome, privacy: .public)")
        if decision == .send, current { announce(copy.content) }
    }

    private func announce(_ content: MacClipboard.Content) {
        guard clipboardEnabled, session != nil else { return }
        switch content {
        case .text(let text, let html):
            guard text.utf8.count <= 900_000 else { return }
            let html = html.flatMap { $0.isEmpty || $0.utf8.count > 900_000 ? nil : $0 }
            perform((try? engine.copied(text: text, html: html)) ?? [], via: nil)
        case .image(let data, let name):
            guard imagesEnabled else { return }
            Log.clipboard.info("Announcing Mac image, \(data.count, privacy: .public) bytes")
            perform((try? engine.copied(image: data, fileName: name)) ?? [], via: nil)
        }
    }

    /// The listener the phone connects to for images and remote media.
    private func dataChannel() -> ImageChannel {
        if let imageChannel { return imageChannel }
        let channel = ImageChannel(profile: profile)
        channel.onImage = { [weak self] data, name in self?.deliverImage(data, name: name) }
        channel.onMedia = { [weak self] data, name in
            guard let self, self.mediaRequest != nil else { return }
            self.mediaFilesReceived += 1
            // Photos and image scans also go to the clipboard (and its history), like a copied image.
            if let text = RemoteMedia.text(data, name: name) {
                // Document scan returned as text (OCR): paste it directly.
                Self.writeToPasteboard(.text(text, html: nil))
                self.onRemoteMedia?(.text(text))
                return
            }
            if NSImage(data: data) != nil { self.deliverImage(data, name: name, report: false) }
            self.onRemoteMedia?(.file(data, name: name))
        }
        channel.onMediaEnd = { [weak self] error in
            guard let self, self.mediaRequest != nil else { return }
            if let error, self.mediaFilesReceived == 0 {
                self.failRemoteMedia(String(localized: "La foto non è arrivata: \(error)"))
            } else {
                self.mediaRequest = nil
                self.onRemoteMedia?(.done)
            }
        }
        imageChannel = channel
        return channel
    }

    /// Asks the phone to connect to our image listener over Wi-Fi.
    private func openImageChannel(sequence: UInt8, via route: Route?) {
        let channel = dataChannel()
        Task { [weak self] in
            guard let self else { return }
            do {
                let port = try await channel.port()
                let networks = self.advertisedNetworks()
                guard !networks.isEmpty else {
                    Log.clipboard.info("No local network for images")
                    return
                }
                let summary = networks.map { "\($0.isWiFi ? "wlan" : "ethernet") \($0.subnet ?? "?")/\($0.mask)" }.joined(separator: ", ")
                Log.clipboard.info("Asking phone for image channel; Mac networks: \(summary, privacy: .public)")
                let name = ClipboardData.channelName()
                channel.expect(name: name, sequence: sequence)
                self.send(.communication, try ClipboardData.channelRequest(local: self.profile.localAddress, name: name, networks: networks, port: port), via: route)
            } catch {
                Log.clipboard.error("Image channel failed: \(LoggableError.describe(error), privacy: .public)")
            }
        }
    }

    /// `report` false: the caller announces the image itself (remote media).
    private func deliverImage(_ data: Data, name: String, report: Bool = true) {
        Self.writeToPasteboard(.image(data, name: name))
        if report { onImage?(data, name) }
    }

    /// Puts something received on the Mac pasteboard, noted as ours so it is not announced back.
    private static func writeToPasteboard(_ content: ClipItem.Content) {
        let pasteboard = NSPasteboard.general
        ClipItem(content: content, source: nil).write(to: pasteboard)
        PasteboardWrites.record(pasteboard.changeCount)
    }

    private func perform(_ outputs: [ClipboardEngine.Output], via route: Route?) {
        for output in outputs {
            switch output {
            case .send(let handler, let command):
                send(handler, command, via: route)
            case .received(let clip):
                Self.writeToPasteboard(.text(clip.text, html: clip.html))
                Log.clipboard.info("Received \(clip.type, privacy: .public) clip, \(clip.text.count, privacy: .public) chars")
                onClip?(clip)
            case .unsupported(let kind):
                Log.clipboard.info("Phone copied unsupported kind \(kind, privacy: .public)")
            case .openImageChannel(let sequence):
                guard imagesEnabled else { break }
                openImageChannel(sequence: sequence, via: route)
            case .channelRefused(let code):
                Log.clipboard.info("Phone refused data channel, code \(code, privacy: .public)")
            case .handoverOffer(let channel, let endpoints):
                accept(offer: channel, endpoints: endpoints, via: route ?? .bluetooth)
            case .prepareImageSession(let sequence):
                prepareImageSession(sequence: sequence, via: route ?? .bluetooth)
            case .uploadChannel(let channel, let endpoints, let sequence, let data):
                upload(channel: channel, endpoints: endpoints, sequence: sequence, data: data, via: route ?? .bluetooth)
            }
        }
        // Runs for every advertisement too, which rarely changes them.
        let defaults = UserDefaults.standard
        for (key, value) in [(Self.localSequenceKey, Int(engine.localSequence)), (Self.contextSequenceKey, Int(engine.contextSequence))]
        where defaults.object(forKey: key) as? Int != value {
            defaults.set(value, forKey: key)
        }
    }
}

/// Pasteboard changes made by Galaxy Connect itself (received clips), shared by
/// all device connections so a clip from one device is not re-announced to the others.
@MainActor
enum PasteboardWrites {
    private static var counts: [Int] = []

    static func record(_ changeCount: Int) {
        counts.append(changeCount)
        if counts.count > 16 { counts.removeFirst() }
    }

    static func contains(_ changeCount: Int) -> Bool { counts.contains(changeCount) }
}
