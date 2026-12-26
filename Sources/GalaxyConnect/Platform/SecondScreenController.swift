import AppKit
import CoreMedia
import CVirtualDisplay
import GalaxyCore
import Network
import os
import ScreenCaptureKit
import VideoToolbox

/// Galaxy Tab as a second display: a virtual display on the Mac, captured,
/// encoded (HEVC at 120 Hz, else H.264) and sent as a Miracast stream to the tablet's Second
/// screen app.
///
/// Everything goes over the USB cable, through Samsung's own USB channel
/// (`USBTunnelLink`): MS-MICE to the tablet's 127.0.0.1:7250, RTSP and touch
/// back to us, and the video as UDP to the player's port. When the channel
/// does not open and adb is installed, adb carries the same connections
/// (`adb reverse`), with the video through a small relay on the tablet that
/// turns it back into UDP; without the relay, video falls back to Wi-Fi.
@MainActor
final class SecondScreenController {
    enum State: Equatable {
        case off
        case starting(String)
        case streaming
        case failed(String)
    }

    var onState: ((State) -> Void)?
    private(set) var state: State = .off { didSet { onState?(state) } }
    /// The tablet took SOURCE_READY but never connected for RTSP. Return true
    /// when the caller restarts the whole session (asking the tablet again).
    var onStalled: (() -> Bool)?

    /// Size of the virtual display and stream. Overridable while we look for
    /// the tablet's native 16:10 mode: `experimental.secondScreen.size` = "2560x1600".
    static var size: (width: Int, height: Int) {
        let parts = (UserDefaults.standard.string(forKey: "experimental.secondScreen.size") ?? "").split(separator: "x").compactMap { Int($0) }
        return parts.count == 2 ? (parts[0], parts[1]) : (1920, 1080)
    }
    /// Refresh rate to aim for on this tablet model.
    /// `experimental.secondScreen.fps` (30...120) overrides it.
    static func refreshRate(model: String?) -> Int {
        let value = UserDefaults.standard.integer(forKey: "experimental.secondScreen.fps")
        return (30...120).contains(value) ? value : SecondScreen.refreshRate(model: model)
    }
    static var width: Int { size.width }
    static var height: Int { size.height }
    static let rtspPort: UInt16 = 7236
    static let micePort: UInt16 = 7250
    static let uibcPort: UInt16 = 7239
    static let relayPort: UInt16 = 19002

    private var display: CGVirtualDisplay?
    private var listener: NWListener?
    private var uibcListener: NWListener?
    private var uibc: NWConnection?
    private var uibcParser = UIBCParser()
    private var touching = false
    private var rtsp: NWConnection?
    private var mice: NWConnection?
    private var source = WFDSource()
    private var refreshRate = 60
    /// Frames per second of the virtual display, capture and encoder. Above 60
    /// only with HEVC: the H.264 encoder cannot keep up.
    private var fps: Int { source.codec == .hevc ? refreshRate : min(60, refreshRate) }
    private var streamer: SecondScreenStreamer?
    private var keepAlive: Timer?
    private var videoTarget: SecondScreenStreamer.Target?
    /// Samsung's USB channel, when it replaces adb.
    private var tunnel: USBTunnelLink?
    /// The tablet's connections come through adb (the USB channel did not open).
    private var usingADB = false
    private var sourceID = UUID()
    private var loggedSinkParameters = false
    /// Set while the virtual display is coming online; cleared by `stop()`.
    private var displayRequest: UUID?
    /// Set by `start()`, cleared by `stop()`. The start task checks it after
    /// every await, so a session stopped or replaced meanwhile touches nothing.
    private var session: UUID?

    /// The start task of `session` may go on: not stopped, not replaced.
    private func isCurrent(_ session: UUID) -> Bool {
        guard self.session == session, case .starting = state else { return false }
        return true
    }

    /// Starts a session and our servers, then calls `reachTablet`. The tests use other ports.
    func start(model: String?, rtspPort: UInt16, uibcPort: UInt16, reachTablet: @escaping (_ session: UUID) async -> Void) {
        stop()
        source = WFDSource()
        loggedSinkParameters = false
        let defaults = UserDefaults.standard
        if let format = defaults.string(forKey: "experimental.secondScreen.videoFormat") { source.videoFormat = format }
        source.extraParameters = defaults.stringArray(forKey: "experimental.secondScreen.m4") ?? []
        if let audio = defaults.string(forKey: "experimental.secondScreen.audioCodecs") { source.audioCodecs = audio }
        source.uibcPort = Int(uibcPort)
        refreshRate = Self.refreshRate(model: model)
        source.preferHEVC = refreshRate > 60
        source.hevcSize = Self.size
        sourceID = UUID()
        let session = UUID()
        self.session = session
        state = .starting(String(localized: "Aspetto il tablet…"))
        Task {
            do {
                try await listen(session: session) { try rtspListener(port: rtspPort, session: session) }
                try await listen(session: session) { try inputListener(port: uibcPort, session: session) }
            } catch {
                guard isCurrent(session) else { return }
                Log.link.error("Second screen: cannot listen on the Mac: \(String(describing: error), privacy: .public)")
                fail(String(localized: "Nessuna porta per la funzione."))
                return
            }
            guard isCurrent(session) else { return }
            await reachTablet(session)
        }
    }

    /// Call right after asking the tablet to start Second screen (USB mode).
    /// `model`: the tablet's ("SM-X710"), which tells its panel's refresh rate.
    func start(tabletIP: String?, model: String?) {
        start(model: model, rtspPort: Self.rtspPort, uibcPort: Self.uibcPort) { [self] session in
            if Self.prefersUSBTunnel, let link = await openTunnel(session: session) {
                tunnel = link
                videoTarget = .tunnel(link)
                Log.link.notice("Second screen: video over USB (Samsung channel)")
                await connectMICE(session: session)
                return
            }
            guard isCurrent(session) else { return }
            usingADB = true
            // The tablet re-enumerates on USB when it switches to its Second
            // screen mode: wait until adb sees it again.
            await ADBBridge.waitForDevice()
            guard isCurrent(session) else { return }
            // A single failed push/shell right after re-enumeration used to
            // drop us silently onto Wi-Fi, where 10 Mbps of video cannot work.
            var relayReady = false
            for attempt in 0..<3 {
                if await ADBBridge.startRelay(port: Self.relayPort) { relayReady = true; break }
                guard isCurrent(session) else { return }
                if attempt < 2 { try? await Task.sleep(for: .milliseconds(700)) }
            }
            guard isCurrent(session) else { return }
            if relayReady {
                videoTarget = .relay(port: Self.relayPort)
                Log.link.notice("Second screen: video over USB (relay)")
            } else {
                var address = tabletIP
                if address == nil { address = await ADBBridge.wifiAddress() }
                guard isCurrent(session) else { return }
                guard let address else {
                    fail(String(localized: "Indirizzo Wi‑Fi del tablet sconosciuto."))
                    return
                }
                videoTarget = .udp(host: address)
                Log.link.error("Second screen: USB relay unavailable, video over the network to \(address, privacy: .public)")
            }
            await connectMICE(session: session)
        }
    }

    func stop() {
        keepAlive?.invalidate()
        keepAlive = nil
        if let rtsp, case .streaming = state {
            for case .send(let data) in source.stop() { Self.close(rtsp, after: data) }
        } else {
            rtsp?.cancel()
        }
        rtsp = nil
        streamer?.stop()
        streamer = nil
        if let mice { Self.close(mice, after: MICE.stopProjection(sourceID: sourceID)) }
        mice = nil
        listener?.cancel()
        listener = nil
        uibc?.cancel()
        uibc = nil
        uibcListener?.cancel()
        uibcListener = nil
        releaseTouch()
        ADBBridge.stopRelay()
        tunnel?.onEnd = nil
        tunnel?.stop()
        tunnel = nil
        usingADB = false
        displayRequest = nil
        session = nil
        display = nil
        if state != .off { state = .off }
    }

    /// Closes the connection once `message` is out: a `cancel()` right after `send` drops it.
    static func close(_ connection: NWConnection, after message: Data) {
        connection.send(content: message, completion: .contentProcessed { _ in connection.cancel() })
    }

    // MARK: Samsung USB channel

    /// Samsung's USB channel comes first; adb is the fallback when the channel
    /// does not open. `experimental.secondScreen.usbTunnel` = NO skips the
    /// channel while adb is installed.
    static var prefersUSBTunnel: Bool {
        ADBBridge.adb == nil || UserDefaults.standard.object(forKey: "experimental.secondScreen.usbTunnel") as? Bool ?? true
    }

    /// Opens Samsung's USB channel with our ports forwarded. The tablet may
    /// re-enumerate while it switches USB mode, so keep trying for a while.
    /// Returns nil, with any link it opened closed, once `session` is stopped or replaced.
    private func openTunnel(session: UUID) async -> USBTunnelLink? {
        var resetTried = false
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            guard isCurrent(session) else { return nil }
            guard USBTunnelLink.interfaceService().map({ IOObjectRelease($0); return true }) ?? false else {
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }
            let link = USBTunnelLink(ports: [
                .init(.toDevice, .tcp, Self.micePort),
                .init(.fromDevice, .tcp, Self.rtspPort),
                .init(.fromDevice, .tcp, Self.uibcPort),
            ])
            let result = await Self.waitUntilReady(link)
            // Stopped (or restarted) while the channel was opening: nobody
            // else knows about this link, so close it here.
            guard isCurrent(session) else {
                link.onEnd = nil
                link.stop()
                Log.link.notice("Second screen: stopped while the USB channel was opening, channel closed")
                return nil
            }
            switch result {
            case .ready:
                link.onEnd = { [weak self] reason in
                    guard let self, self.tunnel === link else { return }
                    self.fail(String(localized: "Collegamento USB interrotto: \(reason)"))
                }
                return link
            case .ended(let reason):
                Log.link.error("Second screen: USB channel failed: \(reason, privacy: .public)")
                link.stop()
                // An earlier session over adb may still hold our ports on the
                // tablet: the channel cannot open them until adb lets go.
                await ADBBridge.releaseReverse([Self.rtspPort, Self.uibcPort])
            case .silent:
                // A daemon restarted by Android reads nothing until the gadget binds again.
                link.stop()
                guard !resetTried else { return nil }
                resetTried = true
                Log.link.error("Second screen: USB channel silent, resetting the device")
                _ = USBTunnelLink.resetDevice()
                try? await Task.sleep(for: .seconds(3))
                continue
            }
            try? await Task.sleep(for: .milliseconds(700))
        }
        return nil
    }

    private enum TunnelStart { case ready, ended(String), silent }

    private static func waitUntilReady(_ link: USBTunnelLink) async -> TunnelStart {
        await withCheckedContinuation { continuation in
            let finished = OneShot()
            let finish: (TunnelStart) -> Void = { result in
                guard finished.set() else { return }
                link.onReady = nil
                continuation.resume(returning: result)
            }
            link.onReady = { finish(.ready) }
            link.onEnd = { finish(.ended($0)) }
            do { try link.start() } catch { finish(.ended(String(describing: error))) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { finish(.silent) }
        }
    }

    // MARK: MS-MICE

    /// The tablet opens its MICE server a moment after the user's confirmation; retry.
    private func connectMICE(session: UUID) async {
        if tunnel == nil { await ADBBridge.prepare(micePort: Self.micePort, reverse: [Self.rtspPort, Self.uibcPort]) }
        for attempt in 0..<40 {
            guard isCurrent(session) else { return }
            // adb accepts the forwarded connection even when nothing listens on
            // the tablet, so first check that its MICE server is really up.
            // The USB channel closes the connection at once in that case.
            let listening = tunnel != nil ? true : await ADBBridge.isListening(port: Self.micePort)
            if listening, isCurrent(session), await sendSourceReady(session: session) {
                Log.link.info("Second screen: SOURCE_READY sent (attempt \(attempt, privacy: .public))")
                if await waitForRTSP(session: session) { return }
                // A MICE server left over from the previous session (the app quit
                // mid-session) accepts SOURCE_READY and then goes away: the tablet
                // has to be asked again.
                Log.link.error("Second screen: no RTSP after SOURCE_READY")
                if onStalled?() == true { return }
                mice?.cancel()
                mice = nil
                continue
            }
            try? await Task.sleep(for: .milliseconds(750))
        }
        if isCurrent(session) { state = .failed(String(localized: "Il tablet non ha aperto il secondo schermo. Conferma sul tablet e riprova.")) }
    }

    /// The tablet connects for RTSP within a second of SOURCE_READY.
    private func waitForRTSP(session: UUID, timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            guard isCurrent(session) else { return true }
            if rtsp != nil { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        // A stale session must not reach `onStalled`, which restarts everything.
        return rtsp != nil || !isCurrent(session)
    }

    private func sendSourceReady(session: UUID) async -> Bool {
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Self.micePort)!, using: .tcp)
        let name = MacName.current
        let message = MICE.sourceReady(name: name, rtspPort: Self.rtspPort, sourceID: sourceID)
        var closedByPeer = false
        let ok: Bool = await withCheckedContinuation { continuation in
            let finished = OneShot()
            let finish: @Sendable (Bool) -> Void = { value in
                if finished.set() { continuation.resume(returning: value) }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    // A dead end (nothing listening behind the forwarder) closes right away.
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, complete, error in
                        if complete || error != nil { DispatchQueue.main.async { closedByPeer = true } }
                    }
                    connection.send(content: message, completion: .contentProcessed { error in finish(error == nil) })
                case .failed, .waiting:
                    finish(false)
                default: break
                }
            }
            connection.start(queue: .main)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { finish(false) }
        }
        // adb accepts the forwarded connection even when nothing listens on the tablet;
        // a real server keeps it open, a dead end closes it at once.
        if ok { try? await Task.sleep(for: .milliseconds(300)) }
        if ok, connection.state == .ready, !closedByPeer, isCurrent(session) {
            mice?.cancel()
            mice = connection
            return true
        }
        connection.cancel()
        return false
    }

    // MARK: Servers on the Mac

    /// Starts the listener that `make` creates and stores, and returns once it is ready, or once
    /// `session` is over: `stop()` cancels the stored listener. macOS frees the port of a cancelled
    /// listener only a moment later, so right after a stop it is still in use: keep trying for a while.
    private func listen(session: UUID, make: () throws -> NWListener) async throws {
        var retries = 100 // a little over 2 s
        while isCurrent(session) {
            let listener = try make()
            guard let error = await Self.start(listener) else { return }
            listener.cancel()
            guard error == .posix(.EADDRINUSE), retries > 0 else { throw error }
            retries -= 1
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Returns nil once the listener is ready or cancelled, or the error that stopped it.
    private static func start(_ listener: NWListener) async -> NWError? {
        await withCheckedContinuation { continuation in
            let finished = OneShot()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready, .cancelled:
                    if finished.set() { continuation.resume(returning: nil) }
                case .failed(let error), .waiting(let error):
                    if finished.set() { continuation.resume(returning: error) }
                default: break
                }
            }
            listener.start(queue: .main)
        }
    }

    // MARK: RTSP

    private func rtspListener(port: UInt16, session: UUID) throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated { self?.accept(connection, session: session) }
        }
        self.listener = listener
        return listener
    }

    /// Any local process can connect to the RTSP and touch ports, and touch events become real
    /// clicks posted with this app's Accessibility permission. Through Samsung's USB channel the
    /// tablet's connections are opened by the link itself, from local ports it knows: anything else
    /// is refused, and so is everything before the session has chosen its path. Through adb they
    /// come from the adb server, which cannot be told apart from another local process.
    private func isFromTablet(_ connection: NWConnection) async -> Bool {
        if usingADB { return true }
        guard let tunnel, case .hostPort(_, let port) = connection.endpoint else { return false }
        // The listener may see the connection a moment before the link sees it ready.
        for _ in 0..<20 {
            if tunnel.carries(localPort: port.rawValue) { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    private func accept(_ connection: NWConnection, session: UUID) {
        guard rtsp == nil, self.session == session else { connection.cancel(); return }
        Task {
            guard await isFromTablet(connection), self.session == session, rtsp == nil else {
                Log.link.error("Second screen: RTSP connection refused (not from the tablet)")
                connection.cancel()
                return
            }
            open(rtsp: connection)
        }
    }

    private func open(rtsp connection: NWConnection) {
        Log.link.info("Second screen: tablet connected for RTSP")
        rtsp = connection
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, connection === self.rtsp else { return }
                if case .ready = state { self.perform(self.source.start()) }
                if case .failed(let error) = state { self.fail("RTSP: \(error)") }
            }
        }
        connection.start(queue: .main)
        receive(on: connection)
    }

    private func receive(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, connection === self.rtsp else { return }
                if let data, !data.isEmpty {
                    do { self.perform(try self.source.receive(data)) } catch { self.fail(String(describing: error)); return }
                }
                if complete || error != nil {
                    Log.link.info("Second screen: RTSP closed by the tablet")
                    self.stop()
                    return
                }
                self.receive(on: connection)
            }
        }
    }

    private func perform(_ outputs: [WFDSource.Output]) {
        for output in outputs {
            switch output {
            case .send(let data):
                let line = String(decoding: data.prefix(60), as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
                Log.link.info("Second screen RTSP TX: \(line, privacy: .public)")
                if !loggedSinkParameters, !source.sinkParameters.isEmpty {
                    loggedSinkParameters = true
                    for (key, value) in source.sinkParameters.sorted(by: { $0.key < $1.key }) {
                        Log.link.info("Second screen sink: \(key, privacy: .public) = \(value, privacy: .public)")
                    }
                }
                rtsp?.send(content: data, completion: .idempotent)
            case .play(let port):
                startStreaming(port: port)
            case .keyFrameRequested:
                streamer?.requestKeyFrame()
            case .teardown:
                Log.link.info("Second screen: the tablet ended the session (RTSP teardown)")
                stop()
            }
        }
    }

    private func fail(_ reason: String) {
        Log.link.error("Second screen failed: \(reason, privacy: .public)")
        stop()
        state = .failed(reason)
    }

    // MARK: Touch (UIBC)

    private func inputListener(port: UInt16, session: UUID) throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                // Any local process can reach this port and its events become
                // real clicks: only one input connection, only once the
                // tablet's RTSP session is up, and only from the tablet.
                guard let self, self.session == session, let rtsp = self.rtsp, self.uibc == nil else {
                    Log.link.error("Second screen: input connection refused")
                    connection.cancel()
                    return
                }
                Task {
                    guard await self.isFromTablet(connection), self.rtsp === rtsp, self.uibc == nil else {
                        Log.link.error("Second screen: input connection refused (not from the tablet)")
                        connection.cancel()
                        return
                    }
                    Log.link.info("Second screen: tablet connected for touch input")
                    self.uibc = connection
                    self.uibcParser = UIBCParser()
                    connection.start(queue: .main)
                    self.receiveInput(on: connection)
                }
            }
        }
        uibcListener = listener
        return listener
    }

    private func receiveInput(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, connection === self.uibc else { return }
                if let data, !data.isEmpty {
                    for event in self.uibcParser.receive(data) { self.inject(event) }
                }
                if complete || error != nil {
                    self.releaseTouch()
                    self.uibc = nil
                    connection.cancel()
                    return
                }
                self.receiveInput(on: connection)
            }
        }
    }

    /// One finger drives the Mac pointer: down/move/up become click and drag on the virtual display.
    private func inject(_ event: UIBCEvent) {
        guard let display else { return }
        let bounds = CGDisplayBounds(display.displayID)
        func point(_ x: Int, _ y: Int) -> CGPoint {
            CGPoint(x: bounds.minX + CGFloat(x) * bounds.width / CGFloat(Self.width),
                    y: bounds.minY + CGFloat(y) * bounds.height / CGFloat(Self.height))
        }
        switch event {
        case .down(0, let x, let y):
            touching = true
            post(.leftMouseDown, at: point(x, y))
        case .move(0, let x, let y):
            post(touching ? .leftMouseDragged : .mouseMoved, at: point(x, y))
        case .up(0, let x, let y):
            touching = false
            post(.leftMouseUp, at: point(x, y))
        case .scroll(let vertical, let horizontal):
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(vertical * 10), wheel2: Int32(horizontal * 10), wheel3: 0)?
                .post(tap: .cghidEventTap)
        default:
            break
        }
    }

    private func post(_ type: CGEventType, at point: CGPoint) {
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    }

    private func releaseTouch() {
        guard touching else { return }
        touching = false
        post(.leftMouseUp, at: CGEvent(source: nil)?.location ?? .zero)
    }

    // MARK: Display and stream

    private func startStreaming(port: Int) {
        guard streamer == nil, displayRequest == nil, videoTarget != nil else { return }
        let request = UUID()
        displayRequest = request
        Task {
            if case .tunnel(let link) = videoTarget {
                guard await link.open(.init(.toDevice, .udp, UInt16(port))) else {
                    if displayRequest == request { fail(String(localized: "Il tablet non ha aperto la porta video sul cavo USB.")) }
                    return
                }
            }
            let display = await Self.makeDisplay(fps: fps)
            // Stopped (or restarted) while macOS was bringing the display up.
            guard displayRequest == request, let videoTarget else { return }
            displayRequest = nil
            guard let display else {
                fail(String(localized: "macOS non ha creato lo schermo virtuale."))
                return
            }
            startStreaming(on: display, target: videoTarget, port: port)
        }
    }

    private func startStreaming(on display: CGVirtualDisplay, target videoTarget: SecondScreenStreamer.Target, port: Int) {
        self.display = display
        let streamer = SecondScreenStreamer(displayID: display.displayID, width: Self.width, height: Self.height,
                                            fps: fps, codec: source.codec, target: videoTarget, port: UInt16(port))
        self.streamer = streamer
        streamer.onError = { [weak self, weak streamer] message in
            DispatchQueue.main.async {
                // Late errors from a streamer we already stopped must not end a newer session.
                guard let self, let streamer, self.streamer === streamer else { return }
                self.fail(message)
            }
        }
        Task {
            do {
                try await streamer.start()
                // Stopped (or restarted) while the capture was starting: this
                // session is gone, so its outcome must not touch the state.
                guard self.streamer === streamer else {
                    streamer.stop()
                    return
                }
                Log.link.info("Second screen: streaming display \(display.displayID, privacy: .public) at \(self.fps, privacy: .public) Hz (\(String(describing: videoTarget), privacy: .public), port \(port, privacy: .public))")
                self.state = .streaming
            } catch {
                guard self.streamer === streamer else {
                    streamer.stop()
                    return
                }
                self.fail(String(describing: error))
            }
        }
        keepAlive = .repeatingInMenus(every: 20) { [weak self] in
            guard let self else { return }
            self.perform(self.source.keepAlive())
        }
    }

    private static func makeDisplay(fps: Int) async -> CGVirtualDisplay? {
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.queue = DispatchQueue.main
        descriptor.name = "Galaxy Tab"
        descriptor.maxPixelsWide = UInt32(width)
        descriptor.maxPixelsHigh = UInt32(height)
        // An 11-inch panel, physical size in the requested aspect ratio.
        descriptor.sizeInMillimeters = CGSize(width: 244, height: 244 * CGFloat(height) / CGFloat(width))
        descriptor.vendorID = 0x4C2D   // Samsung's EDID manufacturer id
        descriptor.productID = 0x5EC0
        descriptor.serialNum = 1
        guard let display = CGVirtualDisplay(descriptor: descriptor) else { return nil }
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 0
        settings.modes = [CGVirtualDisplayMode(width: UInt32(width), height: UInt32(height), refreshRate: Double(fps))]
        guard display.apply(settings) else { return nil }
        // macOS brings the display online asynchronously: until then it
        // reports 0x0 and has no modes to select. Wait for it (up to ~3 s).
        for _ in 0..<30 {
            if CGDisplayPixelsWide(display.displayID) > 0 { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        // `apply` only publishes the modes: macOS keeps its default mode (half
        // the requested size) as the current one. ScreenCaptureKit would then
        // capture 1280x800 and scale it up to 2560x1600, wasting four times the
        // bandwidth for no extra detail. Select the mode we actually asked for.
        // The switch is asynchronous too, and one made too early is lost: repeat until it holds.
        var actual = (CGDisplayPixelsWide(display.displayID), CGDisplayPixelsHigh(display.displayID))
        for _ in 0..<20 where actual != (width, height) {
            if let modes = CGDisplayCopyAllDisplayModes(display.displayID, nil) as? [CGDisplayMode],
               let mode = modes.first(where: { $0.width == width && $0.height == height }) {
                CGDisplaySetDisplayMode(display.displayID, mode, nil)
            }
            try? await Task.sleep(for: .milliseconds(100))
            actual = (CGDisplayPixelsWide(display.displayID), CGDisplayPixelsHigh(display.displayID))
        }
        guard actual == (width, height) else {
            Log.link.error("Second screen: virtual display is \(actual.0, privacy: .public)x\(actual.1, privacy: .public), wanted \(width, privacy: .public)x\(height, privacy: .public)")
            return nil
        }
        return display
    }
}

/// Captures one display and sends it as H.264 or HEVC/MPEG-TS/RTP. Runs on its own queues.
final class SecondScreenStreamer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    var onError: ((String) -> Void)?

    private let displayID: CGDirectDisplayID
    private let width: Int
    private let height: Int
    private let fps: Int
    private let codec: WFDVideoCodec
    /// Capture and encoder input.
    private let queue = DispatchQueue(label: "galaxyconnect.secondscreen", qos: .userInteractive)
    /// Encoder output. Apart from `queue`: submitting a frame blocks while the encoder is busy,
    /// and finished frames must not wait behind it.
    private let sendQueue = DispatchQueue(label: "galaxyconnect.secondscreen.send", qos: .userInteractive)
    /// Frames submitted to the encoder and not out yet.
    private let encoding = OSAllocatedUnfairLock(initialState: 0)
    /// More than this and new frames are skipped: a queue would only add delay.
    private static let maxEncoding = 3
    enum Target {
        /// Length-framed over TCP to our relay on the tablet (adb forward), which sends UDP locally.
        case relay(port: UInt16)
        /// Straight UDP over the network.
        case udp(host: String)
        /// Datagrams through Samsung's USB channel.
        case tunnel(USBTunnelLink)
    }

    private let udp: NWConnection?
    private let tunnel: USBTunnelLink?
    private let port: UInt16
    private let framed: Bool
    private var overCable: Bool { tunnel != nil || framed }
    /// Guards `stopped`, `stream` and `refresh`: `stop()` runs on the main
    /// actor while `start()` is still awaiting ScreenCaptureKit elsewhere.
    private let lifecycle = NSLock()
    /// Set by `stop()`. `start()` checks it after every await and tears down
    /// what it built instead of handing a live capture to nobody.
    private var stopped = false
    private var stream: SCStream?
    private var encoder: VTCompressionSession?
    private var packetizer: MPEGTSPacketizer = {
        var packetizer = MPEGTSPacketizer()
        if let delay = UserDefaults.standard.object(forKey: "experimental.secondScreen.ptsDelayMs") as? Int, (0...500).contains(delay) {
            packetizer.presentationDelay = UInt64(delay) * 90
        }
        return packetizer
    }()
    private var forceKeyFrame = true
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastFrameAt = Date.distantPast
    private var refresh: DispatchSourceTimer?
    private var start = CACurrentMediaTime()
    private var frames = 0
    /// Per-stage timings, logged every 2 s with `experimental.secondScreen.stats`.
    private let statsEnabled = UserDefaults.standard.bool(forKey: "experimental.secondScreen.stats")
    private var stats = PipelineStats()
    private var lastStamp = 0.0
    /// Used on `sendQueue` only. 28 ms is what a Tab S9 needs; less and frames miss their refresh
    /// now and then (`experimental.secondScreen.leadMs`).
    private var pacing: SinkPacing = {
        let value = UserDefaults.standard.integer(forKey: "experimental.secondScreen.leadMs")
        return SinkPacing(lead: (1...200).contains(value) ? Double(value) / 1000 : 0.028)
    }()

    init(displayID: CGDirectDisplayID, width: Int, height: Int, fps: Int, codec: WFDVideoCodec, target: Target, port: UInt16) {
        self.fps = fps
        self.codec = codec
        packetizer.codec = codec
        self.displayID = displayID
        self.width = width
        self.height = height
        self.port = port
        tunnel = if case .tunnel(let link) = target { link } else { nil }
        switch target {
        case .tunnel:
            udp = nil
            framed = false
        case .relay(let relayPort):
            let options = NWProtocolTCP.Options()
            options.noDelay = true
            udp = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: relayPort)!, using: NWParameters(tls: nil, tcp: options))
            framed = true
        case .udp(let host):
            let parameters = NWParameters.udp
            parameters.serviceClass = .interactiveVideo
            udp = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: parameters)
            framed = false
        }
    }

    /// Throws `CancellationError` when `stop()` ran before the capture was up;
    /// whatever was started by then has been torn down.
    func start() async throws {
        try abortIfStopped()
        // If the USB relay (or the Wi-Fi path) goes away, stop pretending to
        // stream: the caller shows the error instead of a frozen picture.
        udp?.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state { self?.onError?("Video: \(error.localizedDescription)") }
        }
        udp?.start(queue: queue)
        try makeEncoder()
        try abortIfStopped()
        // The display needs a moment before ScreenCaptureKit lists it.
        var target: SCDisplay?
        for _ in 0..<20 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            try abortIfStopped()
            target = content.displays.first { $0.displayID == displayID }
            if target != nil { break }
            try await Task.sleep(for: .milliseconds(150))
            try abortIfStopped()
        }
        guard let target else { throw GalaxyError.rejected(String(localized: "Schermo virtuale non trovato da ScreenCaptureKit.")) }
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        // Half the display's frame period: at exactly 1/60 ScreenCaptureKit skips
        // a refresh now and then (57-58 fps, a visible stutter on the tablet);
        // the display itself still caps delivery at its refresh rate.
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps * 2))
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.showsCursor = true
        configuration.queueDepth = fps > 60 ? 8 : 4
        let stream = SCStream(filter: SCContentFilter(display: target, excludingWindows: []), configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        // Hand the stream over only if nobody stopped us meanwhile: `stop()`
        // takes it under the same lock, so it is either kept or torn down here.
        let kept = lifecycle.withLock { () -> Bool in
            guard !stopped else { return false }
            self.stream = stream
            // ScreenCaptureKit sends nothing while the screen is still: repeat the last frame.
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 0.5, repeating: 0.25)
            timer.setEventHandler { [weak self] in
                guard let self, let buffer = self.lastPixelBuffer, Date().timeIntervalSince(self.lastFrameAt) > 0.25 else { return }
                self.encode(buffer)
            }
            timer.resume()
            refresh = timer
            return true
        }
        guard kept else {
            releaseEncoder()
            try? await stream.stopCapture()
            throw CancellationError()
        }
    }

    func stop() {
        let (stream, refresh) = lifecycle.withLock {
            stopped = true
            defer { self.stream = nil; self.refresh = nil }
            return (self.stream, self.refresh)
        }
        refresh?.cancel()
        stream?.stopCapture { _ in }
        releaseEncoder()
    }

    /// Stopped while `start()` was still running: undo what it built so far.
    private func abortIfStopped() throws {
        guard lifecycle.withLock({ stopped }) else { return }
        releaseEncoder()
        throw CancellationError()
    }

    private func releaseEncoder() {
        queue.async { [self] in
            if let encoder { VTCompressionSessionInvalidate(encoder) }
            encoder = nil
            udp?.cancel()
        }
    }

    func requestKeyFrame() {
        queue.async { [self] in
            forceKeyFrame = true
            if let lastPixelBuffer { encode(lastPixelBuffer) }
        }
    }

    // MARK: Capture

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: status) == .complete,
              let buffer = sampleBuffer.imageBuffer else { return }
        lastPixelBuffer = buffer
        // ScreenCaptureKit stamps frames with the host clock: how long since the display composed it.
        let captured = sampleBuffer.presentationTimeStamp.seconds
        encode(buffer, capturedAt: captured > 0 ? captured : nil)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError?(String(localized: "Cattura dello schermo interrotta: \(error.localizedDescription)"))
    }

    // MARK: Encode

    private func makeEncoder() throws {
        var session: VTCompressionSession?
        // Low-latency rate control encodes one frame at a time, ~9 ms each at 2560x1600: at most
        // ~108 fps, and past that it blocks. HEVC without it keeps 120 fps up to 2960x1848
        // at the same ~8-10 ms per frame (M4 Pro).
        let hevc = codec == .hevc
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                                                encoderSpecification: hevc ? nil : [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                                compressionSessionOut: &session)
        guard status == noErr, let session else { throw GalaxyError.rejected(String(localized: "Encoder video non disponibile (\(status)).")) }
        // 0.18 bit per pixel at 30 fps: 12 Mbps at 1080p, ~22 Mbps at 2560x1600.
        // The old fixed 10 Mbps is below what a 2560x1600 desktop needs, and the
        // tablet compensates by smearing chroma ("colours change").
        var bitrate = min(40_000_000, max(12_000_000, Int(Double(width * height) * 30 * 0.18)))
        // The fast HEVC encoder needs more to look as good, above all in dark gradients such as the
        // menu bar, which flickered at 22 Mbps: 60 Mbps for 2560x1600 at 120 fps. The cable takes
        // ~100, but at 80 a Tab S9 no longer decodes 2960x1848 in time.
        if hevc, overCable { bitrate = min(60_000_000, max(25_000_000, Int(Double(width * height * fps) * 0.122))) }
        // A key frame every second (~120 KB for a busy 2560x1600 desktop) took
        // ~15-20 ms through the tablet's USB daemon and made the picture skip.
        // With HEVC they reach 1 MB: 90 ms without a new picture. Nothing is lost on
        // the cable, and the sink asks for one when it needs it (wfd_idr_request), so
        // there we send no others. Over Wi-Fi one every 10 s repairs what is lost.
        let keyFrameSeconds = overCable ? 3600 : 10
        var properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            // 10 bits, also from 8-bit frames: gradients keep their steps apart at the same bitrate.
            kVTCompressionPropertyKey_ProfileLevel: hevc ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_H264_ConstrainedHigh_AutoLevel,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            // One reference frame: the SPS then declares max_dec_frame_buffering 1.
            // With VideoToolbox's default (11) the tablet's Qualcomm decoder
            // sizes its output delay to 17 frames and holds pictures back.
            kVTCompressionPropertyKey_ReferenceBufferCount: 1,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: fps * keyFrameSeconds,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: keyFrameSeconds,
            kVTCompressionPropertyKey_AverageBitRate: bitrate,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            // ScreenCaptureKit hands us BT.709 video-range 4:2:0. Without
            // these the SPS leaves the colour space unspecified and the sink
            // guesses (green/magenta casts).
            kVTCompressionPropertyKey_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCMFormatDescriptionTransferFunction_ITU_R_709_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
        ]
        // Low-latency rate control refuses it, and is as fast already.
        if hevc { properties[kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality] = true }
        for (key, value) in properties { VTSessionSetProperty(session, key: key, value: value as CFTypeRef) }
        VTCompressionSessionPrepareToEncodeFrames(session)
        encoder = session
    }

    /// `capturedAt`: the display's composition time (host clock), evenly spaced
    /// at the refresh rate. Repeats of the last frame have none and use "now".
    private func encode(_ buffer: CVPixelBuffer, capturedAt: Double? = nil) {
        guard let encoder else { return }
        // Skip whole frames while USB is behind: dropped packets would break the picture.
        if let tunnel, tunnel.isBehind { return }
        guard encoding.withLock({ count in
            guard count < Self.maxEncoding else { return false }
            count += 1
            return true
        }) else { return }
        let submitted = CACurrentMediaTime()
        lastFrameAt = Date()
        // PTS from the composition time, not from when the frame reached us:
        // callback jitter put two frames in one tablet refresh now and then
        // (a dropped frame, then a gap). Strictly increasing for the sink.
        let stamp = max(capturedAt ?? submitted, lastStamp + 0.001)
        lastStamp = stamp
        let captureDelay = capturedAt.map { submitted - $0 }
        // Only orders the frames for the encoder: `pacing` makes the PTS the sink sees.
        let pts = CMTime(seconds: stamp - start, preferredTimescale: 90_000)
        var options: CFDictionary?
        if forceKeyFrame {
            options = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            forceKeyFrame = false
        }
        let status = VTCompressionSessionEncodeFrame(encoder, imageBuffer: buffer, presentationTimeStamp: pts, duration: .invalid,
                                                     frameProperties: options, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard let self else { return }
            self.encoding.withLock { $0 -= 1 }
            guard status == noErr, let sample else { return }
            let encoded = CACurrentMediaTime()
            self.sendQueue.async {
                if self.statsEnabled {
                    self.stats.add(capture: captureDelay, encode: encoded - submitted, queued: CACurrentMediaTime() - encoded,
                                   bytes: sample.totalSampleSize, keyFrame: !((CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]])?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false))
                }
                self.send(sample, captured: stamp, isRepeat: capturedAt == nil)
                if self.statsEnabled { self.measureSend(since: encoded) }
            }
        }
        // Refused outright: the handler above never runs.
        if status != noErr { encoding.withLock { $0 -= 1 } }
    }

    private func send(_ sample: CMSampleBuffer, captured: Double, isRepeat: Bool) {
        guard let block = sample.dataBuffer, let format = sample.formatDescription else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let keyFrame = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)

        var annexB = Data()
        let startCode: [UInt8] = [0, 0, 0, 1]
        if keyFrame {
            for parameterSet in parameterSets(of: format) { annexB += startCode + parameterSet }
        }
        // AVCC (4-byte big-endian lengths) -> Annex B.
        var length = 0
        var pointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer) == noErr,
              let pointer else { return }
        let bytes = UnsafeRawPointer(pointer).assumingMemoryBound(to: UInt8.self)
        var offset = 0
        while offset + 4 <= length {
            let size = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            offset += 4
            guard size > 0, offset + size <= length else { break }
            annexB += startCode
            annexB += Data(bytes: bytes + offset, count: size)
            offset += size
        }

        let pts = pacing.timestamp(captured: captured, sent: CACurrentMediaTime(), bytes: length, isRepeat: isRepeat)
        for datagram in packetizer.packetize(accessUnit: annexB, pts90k: pts, keyFrame: keyFrame) {
            if let tunnel {
                tunnel.send(datagram: datagram, to: port)
                continue
            }
            udp?.send(content: framed ? Data([UInt8(datagram.count >> 8), UInt8(datagram.count & 0xFF)]) + datagram : datagram,
                     completion: .idempotent)
        }
        frames += 1
        if frames % 600 == 1 { Log.link.info("Second screen: \(self.frames, privacy: .public) frames sent") }
    }

    /// SPS and PPS (HEVC: VPS too), sent before every key frame.
    private func parameterSets(of format: CMFormatDescription) -> [Data] {
        let read = codec == .hevc ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex : CMVideoFormatDescriptionGetH264ParameterSetAtIndex
        var count = 0
        _ = read(format, 0, nil, nil, &count, nil)
        return (0..<count).compactMap { index in
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            guard read(format, index, &pointer, &size, nil, nil) == noErr, let pointer else { return nil }
            return Data(bytes: pointer, count: size)
        }
    }

    /// Time from the encoder's output until the frame's last USB transfer completed.
    private func measureSend(since encoded: Double) {
        let done: () -> Void = { [weak self] in
            let elapsed = CACurrentMediaTime() - encoded
            self?.sendQueue.async {
                guard let self else { return }
                self.stats.addSent(elapsed)
                if let line = self.stats.report() { Log.link.info("Second screen stats: \(line, privacy: .public); shown \(Int(self.pacing.delay * 1000), privacy: .public) ms after capture") }
            }
        }
        if let tunnel { tunnel.whenSent(done) } else { done() }
    }
}

/// Development transport: forwards the tablet's MICE port and our RTSP port
/// over the USB cable with adb. Fallback while Samsung's own USB channel
/// (`USBTunnelLink`) proves itself; used only when it is unavailable.
enum ADBBridge {
    static var adb: String? {
        ["/opt/homebrew/bin/adb", "/usr/local/bin/adb", "\(NSHomeDirectory())/Library/Android/sdk/platform-tools/adb"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) })
    }

    static func prepare(micePort: UInt16, reverse ports: [UInt16]) async {
        guard let adb else {
            Log.link.error("Second screen: adb not found")
            return
        }
        for arguments in [["-d", "forward", "tcp:\(micePort)", "tcp:\(micePort)"]] + ports.map({ ["-d", "reverse", "tcp:\($0)", "tcp:\($0)"] }) {
            let (status, _) = await run(adb, arguments)
            Log.link.info("Second screen: adb \(arguments.joined(separator: " "), privacy: .public) -> \(status, privacy: .public)")
        }
    }

    /// Removes the reverse forwards `prepare` made. They outlive the session, and the app.
    static func releaseReverse(_ ports: [UInt16]) async {
        guard let adb else { return }
        for port in ports {
            let (status, _) = await run(adb, ["-d", "reverse", "--remove", "tcp:\(port)"])
            if status == 0 { Log.link.notice("Second screen: adb still held port \(port, privacy: .public) on the tablet, released") }
        }
    }

    nonisolated(unsafe) private static var relay: Process?

    /// Waits (up to ~10 s) until the tablet is visible to adb over USB.
    static func waitForDevice() async {
        guard let adb else { return }
        for _ in 0..<20 {
            let (status, output) = await run(adb, ["-d", "get-state"])
            if status == 0, output.contains("device") { return }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    /// Pushes our UDP relay to the tablet, starts it (kept alive by this adb
    /// process) and forwards `port` to it. Returns false if anything is missing.
    static func startRelay(port: UInt16) async -> Bool {
        guard let adb, let binary = Bundle.main.url(forResource: "udprelay-arm64", withExtension: nil) else { return false }
        stopRelay()
        let remote = "/data/local/tmp/galaxyconnect-udprelay"
        guard await run(adb, ["-d", "push", binary.path, remote]).0 == 0,
              await run(adb, ["-d", "shell", "chmod 755 \(remote); pkill -f \(remote)"]).0 != -1 else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: adb)
        process.arguments = ["-d", "shell", remote, "-listen", "127.0.0.1:\(port)"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        relay = process
        for _ in 0..<10 {
            if await isListening(port: port) {
                return await run(adb, ["-d", "forward", "tcp:\(port)", "tcp:\(port)"]).0 == 0
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        stopRelay()
        return false
    }

    static func stopRelay() {
        relay?.terminate()
        relay = nil
    }

    /// Whether something on the tablet listens on 127.0.0.1:`port`.
    static func isListening(port: UInt16) async -> Bool {
        guard let adb else { return true }
        let (_, output) = await run(adb, ["-d", "shell", "cat", "/proc/net/tcp", "/proc/net/tcp6"])
        let needle = String(format: "0100007F:%04X", port)
        return output.split(separator: "\n").contains { $0.contains(needle) && $0.contains(" 0A ") }
    }

    /// The tablet's Wi-Fi IPv4 address, read over the cable.
    static func wifiAddress() async -> String? {
        guard let adb else { return nil }
        let (status, output) = await run(adb, ["-d", "shell", "ip", "-4", "-o", "addr", "show", "wlan0"])
        guard status == 0, let range = output.range(of: #"inet (\d+\.\d+\.\d+\.\d+)"#, options: .regularExpression) else { return nil }
        return String(output[range].dropFirst(5))
    }

    /// Runs adb and returns its exit status and output; -1 if it cannot start
    /// or takes longer than `timeout` (it is then killed).
    ///
    /// Completion comes from `terminationHandler` and the end of stdout, never
    /// from `waitUntilExit()`: on a background thread that call sometimes kept
    /// waiting after adb had exited, freezing Second screen in "starting".
    private static func run(_ path: String, _ arguments: [String], timeout: Duration = .seconds(30)) async -> (Int32, String) {
        await withCheckedContinuation { continuation in
            let process = Process()
            let pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            let finished = OneShot()
            let finish: @Sendable (Int32, Data) -> Void = { status, data in
                if finished.set() { continuation.resume(returning: (status, String(decoding: data, as: UTF8.self))) }
            }
            let exited = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in exited.signal() }
            do { try process.run() } catch {
                finish(-1, Data())
                return
            }
            // Drain stdout while the process runs: reading only after it exits
            // deadlocks once the output fills the pipe buffer (64 KB).
            DispatchQueue.global(qos: .userInitiated).async {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                exited.wait()
                finish(process.terminationStatus, data)
            }
            let seconds = Double(timeout.components.seconds)
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
                guard process.isRunning else { return }
                Log.link.error("Second screen: adb \(arguments.first ?? "", privacy: .public) timed out")
                process.terminate()
                finish(-1, Data())
            }
        }
    }
}

/// Rolling per-stage timings of the Second screen pipeline (milliseconds).
struct PipelineStats {
    private struct Series {
        var sum = 0.0, max = 0.0, count = 0
        mutating func add(_ value: Double) { sum += value; max = Swift.max(max, value); count += 1 }
        var text: String { count == 0 ? "-" : String(format: "%.1f/%.1f", sum / Double(count), max) }
    }
    private var capture = Series(), encode = Series(), queued = Series(), sent = Series()
    private var interval = Series(), shortIntervals = 0
    private var lastFrame: Double?
    private var bytes = Series(), keyBytes = Series()
    private var windowStart = CACurrentMediaTime()

    mutating func add(capture delay: Double?, encode: Double, queued: Double, bytes: Int, keyFrame: Bool) {
        if let delay { capture.add(delay * 1000) }
        let now = CACurrentMediaTime()
        if let lastFrame {
            interval.add((now - lastFrame) * 1000)
            if now - lastFrame < 0.012 { shortIntervals += 1 }
        }
        lastFrame = now
        self.encode.add(encode * 1000)
        self.queued.add(queued * 1000)
        if keyFrame { keyBytes.add(Double(bytes) / 1024) } else { self.bytes.add(Double(bytes) / 1024) }
    }

    mutating func addSent(_ elapsed: Double) { sent.add(elapsed * 1000) }

    /// A line every 2 s (avg/max), then a fresh window.
    mutating func report() -> String? {
        let now = CACurrentMediaTime()
        guard now - windowStart >= 2 else { return nil }
        let fps = Double(encode.count) / (now - windowStart)
        let line = String(format: "%.0f fps", fps) + " capture \(capture.text) encode \(encode.text) queue \(queued.text) usb \(sent.text) ms; "
            + "P \(bytes.text) KB, IDR \(keyBytes.count)x \(keyBytes.text) KB; interval \(interval.text) ms, \(shortIntervals) under 12 ms"
        let last = lastFrame
        self = PipelineStats()
        lastFrame = last
        return line
    }
}

