import Foundation
import GalaxyCore

/// One connection to one of the account's phones or tablets over Bluetooth: handshake, encrypted command session
/// and clipboard (text, and images over Wi-Fi links). The Linux counterpart of the Mac's
/// PhoneConnection, without features. Everything runs on the main queue.
final class Phone {
    var onClip: ((String) -> Void)?
    /// An image the phone copied: its bytes and file name (image.png, .jpg or .heic).
    var onImage: ((Data, String) -> Void)? {
        get { images.onImage }
        set { images.onImage = newValue }
    }
    /// Called with true when the encrypted session is up, false when the link ends.
    var onLinked: ((Bool) -> Void)?
    /// The phone's answer to `requestHotspot`: its hotspot's name and password, or why it failed.
    var onHotspot: ((AutoHotspot.Credentials) -> Void)?
    /// The battery percentage from a status reply (asked on link and every 5 minutes, as on the Mac);
    /// nil when the phone answers other commands but not that one: Auto Hotspot is off.
    var onBattery: ((Int?) -> Void)?
    /// Called with the device's address when a link to it ends, to drop what bluetoothd keeps.
    var onUnlinked: ((BluetoothAddress) -> Void)?

    private let profile: AccountProfile
    let target: AccountProfile.Peer
    private let fingerprint: Data
    private var engine: ClipboardEngine
    private let resources = DeviceResources.computer(features: [])
    private let images: ImageReceiver
    /// Where a command arrived, so its answer goes back the same way.
    private enum Route {
        case bluetooth
        case wifi(CommandLink)
        var name: String { if case .wifi = self { "wifi" } else { "ble" } }
    }
    /// Authenticated command links over the LAN, used before Bluetooth once ready.
    private var wifiLinks: [CommandLink] = []
    private var readyWifi: CommandLink? { wifiLinks.first { $0.ready } }
    /// The port the phone connects to for a command link (clipboard core session), opened on first use.
    private var commandPort: UInt16?
    /// An outbound Wi-Fi link is being opened.
    private var dialing = false
    /// Waiting for the phone's answer to our clipboard core session request.
    private var featureReply: ((Bool) -> Void)?
    private var uploads: [ObjectIdentifier: ImageUploader] = [:]
    private var link: SocketLink?
    private var connecting = false
    private var reader = FrameReader(maximumFrame: FrameReader.handshakeLimit)
    private var initiator: Handshake.Initiator?
    private var session: CommandSession?
    private var keepAlive: DispatchSourceTimer?
    private var statusTimer: DispatchSourceTimer?
    /// Waits for the answer to the latest status request.
    private var statusCheck: DispatchWorkItem?
    /// Whether the phone sent anything since the latest status request: a phone that answers
    /// nothing at all says nothing about its status setting.
    private var heardSinceStatusRequest = false
    private var retryAfter = Date.distantPast
    /// The address the current link was opened to (the phone rotates it).
    private var linkedAddress: BluetoothAddress?

    /// Last saved [local, context] sequence numbers. Both must survive restarts: the phone ignores
    /// a copy event it has seen, and a context whose counter is behind the last one it saw.
    private var savedSequences: [UInt8] = []
    private let sequences: URL

    init(profile: AccountProfile, target: AccountProfile.Peer) throws {
        guard let fingerprint = profile.accountFingerprint else { throw GalaxyError.rejected("Il profilo non ha l'impronta dell'account: accedi di nuovo.") }
        self.profile = profile
        self.target = target
        self.fingerprint = fingerprint
        images = ImageReceiver(profile: profile)
        // First run: a random start, so we don't reuse numbers the phone saw from an earlier install.
        sequences = Files.sequences(for: target)
        // The shared file of older versions, until this device has its own.
        let saved = [sequences, Files.sequences].lazy.compactMap { try? JSONDecoder().decode([UInt8].self, from: Data(contentsOf: $0)) }.first ?? []
        engine = ClipboardEngine(
            local: profile.localAddress,
            localSequence: saved.count == 2 ? saved[0] : UInt8.random(in: 1...254),
            contextSequence: saved.count == 2 ? saved[1] : UInt8.random(in: 1...62)
        )
        engine.contextExtras = resources.contextItems
    }

    // MARK: Bluetooth

    func sighted(_ sighting: BlueZ.Sighting) {
        guard let context = Advertisement.decode(sighting.data, fingerprint: fingerprint, target: target.address) else { return }
        if session != nil {
            // A copy event announced in the advertisement.
            let outputs = (try? engine.observed(advertisement: Data(context.raw))) ?? []
            if verbose && !outputs.isEmpty { log("Evento di copia dalla pubblicità BLE") }
            perform(outputs, via: .bluetooth)
            return
        }
        guard link == nil, !connecting, Date() >= retryAfter, let psm = context.cocPSM else { return }
        connecting = true
        linkedAddress = sighting.address
        log("\(target.name) trovato, mi collego…")
        DispatchQueue.global().async {
            let result = Result { try SocketLink.l2cap(address: sighting.address, random: sighting.random, psm: psm) }
            DispatchQueue.main.async { self.opened(result) }
        }
    }

    private func opened(_ result: Result<SocketLink, Error>) {
        connecting = false
        let link: SocketLink
        do { link = try result.get() } catch { return closed(String(describing: error)) }
        self.link = link
        log("Canale L2CAP aperto, MTU \(link.mtu).")
        link.start(
            onData: { data in DispatchQueue.main.async { [weak link] in if let link, link === self.link { self.received(data) } } },
            onClose: { reason in DispatchQueue.main.async { [weak link] in if let link, link === self.link { self.closed(reason) } } }
        )
        do {
            let initiator = try Handshake.Initiator(profile: profile, expectedPeer: target.address)
            self.initiator = initiator
            write(try initiator.hello().framed)
        } catch {
            return fail(String(describing: error))
        }
        // The phone may stop answering mid-handshake: don't wait for it forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak link] in
            guard let link, link === self.link, self.session == nil else { return }
            self.fail("Il telefono non ha completato il collegamento in tempo.")
        }
    }

    private func received(_ data: Data) {
        reader.append(data)
        do {
            while let frame = try reader.next() { try receive(frame) }
        } catch {
            fail(String(describing: error))
        }
    }

    private func receive(_ frame: Data) throws {
        let packet = try CommandPacket(decoding: frame)
        guard let session else {
            guard let initiator else { return }
            let (confirmation, result) = try initiator.finish(packet)
            write(confirmation.framed)
            reader.maximumFrame = ProtoWire.maximumMessage
            self.initiator = nil
            self.session = CommandSession(result: result, revision: profile.revision)
            log("Collegato a \(result.peer.name).")
            onLinked?(true)
            didConnect()
            return
        }
        let command = try session.open(packet)
        try process(packet, command, via: .bluetooth)
    }

    private func didConnect() {
        perform(ClipboardEngine.opening, via: .bluetooth)
        // The phone drops a Bluetooth peer it has not heard from for 25 s; a ping (command 9) keeps us listed.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 10, repeating: 10)
        timer.setEventHandler { self.send(.communication, Command(id: 9, kind: .request), via: .bluetooth) }
        timer.resume()
        keepAlive = timer
        // Status replies carry the battery. Phones answer only while Auto Hotspot is on.
        let status = DispatchSource.makeTimerSource(queue: .main)
        status.schedule(deadline: .now(), repeating: 300)
        status.setEventHandler { self.requestStatus() }
        status.resume()
        statusTimer = status
    }

    /// The Mac's check: no status reply within 15 s, while other commands arrive, means Auto Hotspot is off.
    private func requestStatus() {
        heardSinceStatusRequest = false
        send(.sdkClient, AutoHotspot.statusRequest())
        statusCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in
            guard let self, self.session != nil, self.heardSinceStatusRequest else { return }
            self.onBattery?(nil)
        }
        statusCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: check)
    }

    private func fail(_ reason: String) {
        link?.close()
        closed(reason)
    }

    private func closed(_ reason: String) {
        log("Scollegato: \(reason) Riprovo tra 5 s.")
        keepAlive?.cancel()
        keepAlive = nil
        statusTimer?.cancel()
        statusTimer = nil
        statusCheck?.cancel()
        statusCheck = nil
        wifiLinks.forEach { $0.close() }
        wifiLinks = []
        featureReply = nil
        link = nil
        session = nil
        initiator = nil
        reader = FrameReader(maximumFrame: FrameReader.handshakeLimit)
        retryAfter = Date() + 5
        if let address = linkedAddress { onUnlinked?(address) }
        linkedAddress = nil
        onLinked?(false)
    }

    /// Closes the link before the process exits.
    func stop() {
        guard link != nil || linkedAddress != nil else { return }
        fail("Chiusura richiesta.")
    }

    // MARK: Commands

    private func process(_ packet: CommandPacket, _ command: Command, via route: Route) throws {
        heardSinceStatusRequest = true
        if verbose { log("RX[\(route.name)] handler \(packet.handler) comando \(command.id) tipo \(command.kind) byte \(command.payload.count)") }
        if packet.handler == DeviceResources.handler {
            if let reply = resources.reply(to: command) { send(.resources, reply, via: route) }
            return
        }
        if let request = MyDeviceCommand.request(handler: packet.handler, command: command) {
            // No feature runs on Linux yet: say so, rather than leave the phone waiting.
            send(.myDevice, request.reply(success: false), via: route)
            return
        }
        if packet.handler == CommandPacket.Handler.sdkClient.rawValue, ClipboardFeature.isPhoneRequest(command) {
            // The phone opens the clipboard core session itself (for an image copy). Accept, or it
            // stays "busy" and never sends the image.
            do {
                send(.sdkClient, try ClipboardFeature.accept(local: profile.localAddress, networks: LocalNetworks.current(),
                                                              commandPort: try listenForCommands()), via: route)
            } catch {
                log("Sessione appunti non accettata: \(error)")
            }
            return
        }
        if packet.handler == CommandPacket.Handler.sdkClient.rawValue, let accepted = ClipboardFeature.accepted(command) {
            let reply = featureReply
            featureReply = nil
            reply?(accepted)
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
        // Media, photos and scans: not on Linux yet.
        if packet.handler == RemoteMedia.handler { return }
        perform(try engine.handle(handler: packet.handler, command: command, context: packet.extendedContext), via: route)
    }

    /// Asks the phone to turn on its hotspot; the answer arrives through `onHotspot`.
    /// False when there is no session to ask on.
    func requestHotspot() -> Bool {
        guard session != nil else { return false }
        send(.sdkClient, AutoHotspot.activationRequest())
        return true
    }

    /// Text copied on this computer.
    func copied(_ text: String) {
        if verbose { log("Copia locale, \(text.count) caratteri") }
        guard session != nil, !text.isEmpty, text.utf8.count <= 900_000 else { return }
        perform((try? engine.copied(text: text)) ?? [], via: nil)
    }

    /// An image copied on this computer (image.png or image.jpg).
    func copied(image: Data, name: String) {
        guard session != nil else { return }
        log("Immagine copiata sul computer: \(image.count / 1024) KB, la annuncio al telefono.")
        do { perform(try engine.copied(image: image, fileName: name), via: nil) } catch {
            log("Immagine non annunciata: \(error)")
        }
    }

    private func perform(_ outputs: [ClipboardEngine.Output], via route: Route?) {
        for output in outputs {
            switch output {
            case .send(let handler, let command):
                send(handler, command, via: route)
            case .received(let clip):
                log("Appunti dal telefono: \(clip.text.count) caratteri.")
                onClip?(clip.text)
            case .unsupported(let kind):
                log("Il telefono ha copiato un tipo non ancora supportato (\(kind)).")
            case .handoverOffer(let channel, let endpoints):
                accept(offer: channel, endpoints: endpoints, via: route ?? .bluetooth)
            case .uploadChannel(let channel, let endpoints, let sequence, let data):
                upload(channel: channel, endpoints: endpoints, sequence: sequence, data: data, via: route)
            case .prepareImageSession(let sequence):
                prepareImageSession(sequence, via: route ?? .bluetooth)
            case .openImageChannel(let sequence):
                openImageChannel(sequence, via: route)
            case .channelRefused(let code):
                log("Il telefono non ha aperto il canale dell'immagine (codice \(code)\(code == 3 ? ": nessuna rete in comune" : "")).")
            }
        }
        saveSequences()
    }

    private func saveSequences() {
        let current = [engine.localSequence, engine.contextSequence]
        guard current != savedSequences, let data = try? JSONEncoder().encode(current) else { return }
        savedSequences = current
        try? Files.write(data, to: sequences)
    }

    /// The phone copied an image: ask it to send the image to our listener over the LAN.
    private func openImageChannel(_ sequence: UInt8, via route: Route?) {
        do {
            let port = try images.listen()
            let networks = LocalNetworks.current()
            guard !networks.isEmpty else { return log("Nessuna rete locale: le immagini arrivano solo via Wi-Fi o Ethernet.") }
            let name = ClipboardData.channelName()
            images.expect(name: name, sequence: sequence)
            if verbose { log("Chiedo l'immagine sulla porta \(port), reti: \(networks.map { "\($0.isWiFi ? "wlan" : "ethernet") \($0.subnet ?? "?")" }.joined(separator: ", "))") }
            send(.communication, try ClipboardData.channelRequest(local: profile.localAddress, name: name, networks: networks, port: port), via: route)
        } catch {
            log("Canale dell'immagine non aperto: \(error)")
        }
    }

    /// The phone wants our image: it needs the clipboard core session (app 102) and a Wi-Fi
    /// command link first, then asks for a data channel we connect to.
    private func prepareImageSession(_ sequence: UInt8, via route: Route) {
        let answer = { (ready: Bool) in self.perform(self.engine.imageSession(sequence: sequence, ready: ready), via: route) }
        if readyWifi != nil { return answer(true) }
        let request: Command
        do {
            request = try ClipboardFeature.request(local: profile.localAddress, networks: LocalNetworks.current(), commandPort: try listenForCommands())
        } catch {
            log("Sessione appunti non aperta: \(error)")
            return answer(false)
        }
        featureReply?(false)
        var waiting = true
        let reply = { (accepted: Bool) in
            guard waiting else { return }
            waiting = false
            if verbose { log("Sessione appunti \(accepted ? "accettata" : "rifiutata") dal telefono.") }
            guard accepted else { return answer(false) }
            // Give the phone up to 15 s to open its Wi-Fi command link.
            func poll(_ left: Int) {
                if self.readyWifi != nil || left == 0 {
                    if self.readyWifi == nil { log("Il telefono non ha aperto il collegamento Wi-Fi per l'immagine.") }
                    return answer(self.readyWifi != nil)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { poll(left - 1) }
            }
            poll(150)
        }
        featureReply = reply
        send(.sdkClient, request, via: route)
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { reply(false) }
    }

    /// The phone opened a data channel for our image: connect to it and send the archive.
    private func upload(channel: String, endpoints: [WifiOffer.Endpoint], sequence: UInt8, data: Data, via route: Route?) {
        let chosen = WifiOffer.choose(endpoints, local: LocalNetworks.current(), allowRouted: false)
        send(.communication, Command(id: 2, kind: .response, payload: WifiOffer.reply(channel: channel, accepted: chosen != nil)), via: route)
        guard let chosen else { return log("Immagine non inviata: il telefono non è su una rete in comune.") }
        let uploader = ImageUploader(host: chosen.ip, port: chosen.port, channel: channel, profile: profile, sequence: sequence, data: data)
        let id = ObjectIdentifier(uploader)
        uploader.onFinish = { [weak self] result in
            self?.uploads[id] = nil
            switch result {
            case .success: log("Immagine consegnata al telefono.")
            case .failure(let error): log("Immagine non inviata: \(error)")
            }
        }
        uploads[id] = uploader
        uploader.start()
    }

    // MARK: Wi-Fi command links

    /// The phone offered to move commands to Wi-Fi: connect to it if it is on one of our networks.
    private func accept(offer channel: String?, endpoints: [WifiOffer.Endpoint], via route: Route) {
        // shortcut: same-subnet endpoints only; the Mac's routed-LAN bridge is not ported.
        let chosen = WifiOffer.choose(endpoints, local: LocalNetworks.current(), allowRouted: false)
        if verbose { log("Offerta Wi-Fi \(chosen == nil ? "rifiutata: nessuna rete in comune" : "accettata")") }
        send(.communication, Command(id: 1, kind: .response, payload: WifiOffer.reply(channel: channel, accepted: chosen != nil)), via: route)
        // The phone repeats its offer: one outbound link at a time.
        guard let chosen, readyWifi == nil, !wifiLinks.contains(where: { !$0.isInbound }), !dialing else { return }
        dialing = true
        let profile = self.profile, target = self.target.address
        DispatchQueue.global().async {
            let result = Result { try SocketLink.tcp(host: chosen.ip, port: chosen.port) }
            DispatchQueue.main.async {
                self.dialing = false
                guard self.session != nil else { return }
                switch result {
                case .success(let link):
                    self.adopt(CommandLink(link: link, profile: profile, role: .initiator(channel: channel, expectedPeer: target)))
                case .failure(let error):
                    log("Collegamento Wi-Fi non riuscito: \(error)")
                }
            }
        }
    }

    /// The port for links the phone opens to us; links beyond the admission limit are refused.
    private func listenForCommands() throws -> UInt16 {
        if let commandPort { return commandPort }
        let port = try SocketLink.listen { [weak self] link in
            guard let self, self.session != nil else { return link.close() }
            let pending = self.wifiLinks.filter { $0.isInbound && !$0.ready }
            switch InboundAdmission.decide(authenticated: self.wifiLinks.count { $0.ready }, pending: pending.count, limit: 3) {
            case .accept: break
            case .acceptClosingOldestPending: pending.first?.close()
            case .refuse: return link.close()
            }
            self.adopt(CommandLink(link: link, profile: self.profile, role: .responder(expectedPeer: self.target.address)))
        }
        commandPort = port
        return port
    }

    private func adopt(_ link: CommandLink) {
        link.onReady = { if verbose { log("Collegamento Wi-Fi pronto.") } }
        link.onCommand = { [weak self, weak link] packet, command in
            guard let self, let link else { return }
            do { try self.process(packet, command, via: .wifi(link)) } catch {
                log("Comando Wi-Fi non valido: \(error)")
            }
        }
        link.onClose = { [weak self, weak link] reason in
            if verbose { log("Collegamento Wi-Fi chiuso: \(reason)") }
            self?.wifiLinks.removeAll { $0 === link }
        }
        wifiLinks.append(link)
        link.start()
    }

    // MARK: Sending

    /// Sends on `route`; without one, on Wi-Fi when a link is ready, else Bluetooth.
    private func send(_ handler: CommandPacket.Handler, _ command: Command, via route: Route? = nil) {
        guard session != nil else { return }
        let context = engine.nextContext()
        // The phone drops contexts whose counter is not newer than the last one it saw.
        saveSequences()
        let wifi: CommandLink? = switch route {
        case .wifi(let link) where link.ready: link
        case .bluetooth: nil
        default: readyWifi
        }
        if verbose { log("TX[\(wifi == nil ? "ble" : "wifi")] handler \(handler.rawValue) comando \(command.id) tipo \(command.kind) byte \(command.payload.count)") }
        if let wifi { return wifi.send(handler, command, context: context) }
        guard var session, let data = try? session.frame(handler: handler, command: command, extendedContext: context) else { return }
        self.session = session
        write(data)
    }

    private func write(_ data: Data) {
        guard let link, link.send(data) else { return fail("Scrittura Bluetooth non riuscita.") }
    }
}
