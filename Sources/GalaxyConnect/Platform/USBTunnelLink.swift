import Foundation
import GalaxyCore
import IOKit
import IOKit.usb
import IOUSBHost
import Network
import os

/// Second screen over Samsung's own USB channel (the tablet's `ss_conn_daemon2`),
/// no adb needed. Gives the controller the same local endpoints adb did:
/// - `toDevice` TCP ports: we listen on 127.0.0.1:port, connections reach the tablet's 127.0.0.1:port;
/// - `fromDevice` TCP ports: the tablet's 127.0.0.1:port reaches our 127.0.0.1:port;
/// - video datagrams go straight to the tablet's RTP port with `send(datagram:to:)`.
///
/// Everything runs on one serial queue; `onReady`/`onEnd` are called on the main queue.
final class USBTunnelLink: @unchecked Sendable {
    typealias Port = USBTunnel.Port

    var onReady: (() -> Void)?
    var onEnd: ((String) -> Void)?

    let queue = DispatchQueue(label: "galaxyconnect.usbtunnel", qos: .userInteractive)
    private var session: USBTunnelSession
    private var interface: IOUSBHostInterface?
    private var inPipe: IOUSBHostPipe?
    /// Queues one OUT transfer and calls back on `queue` once it has left.
    typealias Transfer = (_ message: Data, _ done: @escaping (IOReturn) -> Void) throws -> Void
    private var transfer: Transfer?
    private var outbox: [Data] = []
    private var outboxHead = 0
    private var skipEvents = 0
    /// OUT transfers queued / completed so far; the difference is still in flight.
    private var transfersQueued = 0
    private var transfersDone = 0
    private var sentWaiters: [(Int, () -> Void)] = []
    private var keepAlive: DispatchSourceTimer?
    private var listeners: [NWListener] = []
    private var connections: [USBTunnel.StreamID: NWConnection] = [:]
    /// The local port of each connection this link opened to our own `fromDevice` servers. Any
    /// local process can connect to those servers too: this is how they tell the tablet's
    /// connections apart. Read from the main queue, hence the lock.
    private let localPorts = OSAllocatedUnfairLock<[USBTunnel.StreamID: UInt16]>(initialState: [:])
    private var portWaiters: [Port: [(Bool) -> Void]] = [:]
    /// Set by `stop()`: only what the local connections already sent still goes out.
    private var stopping = false
    private var finished = false
    private var reportedDrops = 0
    /// Bytes the tablet has not confirmed yet, for `isBehind` (read from the capture queue).
    private let unconfirmed = OSAllocatedUnfairLock(initialState: 0)
    /// About 30 ms of video at the ~13 MB/s the tablet's daemon takes.
    private static let behindThreshold = 400 * 1024
    /// So much is waiting that another video frame would only arrive late.
    var isBehind: Bool { unconfirmed.withLock { $0 > Self.behindThreshold } }

    /// Large enough for many messages per read; the daemon batches small ones.
    private static let readSize = 64 * 1024
    private static let maxTransfersInFlight = 8
    private static let sourcePort: UInt16 = 40_000
    /// kIOMessageServiceIsTerminated (a macro Swift does not import).
    private static let serviceTerminated: UInt32 = 0xE000_0010
    private static let samsungVendorID = 0x04E8

    init(ports: [Port]) {
        session = USBTunnelSession(ports: ports)
    }

    // MARK: Finding the tablet

    /// The tablet's conn_gadget interface (vendor class FF/40/03), if it is in that USB mode.
    static func interfaceService() -> io_service_t? {
        let matching = IOServiceMatching("IOUSBHostInterface") as NSMutableDictionary
        matching[kIOPropertyMatchKey] = [
            kUSBVendorID: samsungVendorID,
            kUSBInterfaceClass: 0xFF,
            kUSBInterfaceSubClass: 0x40,
            kUSBInterfaceProtocol: 0x03,
        ]
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        return service == 0 ? nil : service
    }

    /// Re-enumerates the tablet: a restarted daemon reads nothing until the
    /// gadget binds again. Best effort; drivers of other interfaces reattach.
    static func resetDevice() -> Bool {
        guard let interfaceService = interfaceService() else { return false }
        defer { IOObjectRelease(interfaceService) }
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(interfaceService, kIOServicePlane, &parent) == KERN_SUCCESS else { return false }
        // IOUSBHost objects retain the service themselves and release only that reference.
        defer { IOObjectRelease(parent) }
        do {
            let device = try IOUSBHostDevice(__ioService: parent, options: [.deviceSeize], queue: nil, interestHandler: nil)
            defer { device.destroy() }
            try device.reset()
            Log.link.notice("Second screen: USB device reset")
            return true
        } catch {
            Log.link.error("Second screen: USB reset failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    // MARK: Lifecycle

    func start() throws {
        guard let service = Self.interfaceService() else { throw GalaxyError.rejected(String(localized: "Canale USB non trovato.")) }
        defer { IOObjectRelease(service) } // the interface object keeps its own reference
        let interface = try IOUSBHostInterface(__ioService: service, options: [], queue: queue) { [weak self] _, type, _ in
            guard type == Self.serviceTerminated else { return }
            self?.queue.async { self?.finish(String(localized: "il tablet è stato scollegato o ha cambiato modalità USB")) }
        }
        var inPipe: IOUSBHostPipe?
        var outPipe: IOUSBHostPipe?
        // Endpoint addresses as described by the tablet (0x85 / 0x03 on the Tab S9).
        for address in [0x81, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88] where inPipe == nil {
            inPipe = try? interface.copyPipe(withAddress: address)
        }
        for address in 1...8 where outPipe == nil {
            outPipe = try? interface.copyPipe(withAddress: address)
        }
        guard let inPipe, let outPipe else {
            interface.destroy()
            throw GalaxyError.rejected(String(localized: "Il canale USB non ha i canali dati necessari."))
        }
        queue.sync {
            self.interface = interface
            self.inPipe = inPipe
            for _ in 0..<2 {
                // Kernel-backed: their length is fixed at the capacity and must not change.
                guard let buffer = try? interface.ioData(withCapacity: Self.readSize) else { return finish(String(localized: "impossibile preparare i buffer USB")) }
                read(into: buffer)
            }
            begin { message, done in
                try outPipe.enqueueIORequest(with: NSMutableData(data: message), completionTimeout: 2) { status, _ in done(status) }
                if message.count % 512 == 0 { try outPipe.enqueueIORequest(with: nil, completionTimeout: 2, completionHandler: nil) }
            }
        }
    }

    /// Starts the session, on `queue`. Apart from `start`, so tests can stand in for the USB cable.
    func begin(over transfer: @escaping Transfer) {
        self.transfer = transfer
        perform(session.start())
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 3, repeating: 3)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.perform(self.session.keepAliveTick())
            if self.session.droppedDatagrams != self.reportedDrops {
                Log.link.error("Second screen: \(self.session.droppedDatagrams - self.reportedDrops, privacy: .public) video datagrams dropped (USB channel backed up)")
                self.reportedDrops = self.session.droppedDatagrams
            }
        }
        timer.resume()
        keepAlive = timer
    }

    func stop() {
        queue.async { [self] in
            guard !finished else { return }
            stopping = true
            // The controller has just written its goodbye to the local connections: let it
            // through before the ports close, within the time the pipes stay open anyway.
            queue.asyncAfter(deadline: .now() + (connections.isEmpty ? 0 : 0.1)) { self.perform(self.session.stop()) }
            // Let the port closes reach the tablet before the pipes go away.
            queue.asyncAfter(deadline: .now() + 0.2) { self.finish(nil) }
        }
    }

    private func finish(_ reason: String?) {
        guard !finished else { return }
        finished = true
        keepAlive?.cancel()
        keepAlive = nil
        listeners.forEach { $0.cancel() }
        listeners.removeAll()
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
        localPorts.withLock { $0.removeAll() }
        for waiters in portWaiters.values { waiters.forEach { $0(false) } }
        portWaiters.removeAll()
        interface?.destroy()
        interface = nil
        inPipe = nil
        transfer = nil
        if let reason {
            Log.link.notice("Second screen: USB channel ended: \(reason, privacy: .public)")
            DispatchQueue.main.async { self.onEnd?(reason) }
        }
    }

    // MARK: Ports

    /// Opens one more port once the session is up (the RTP port is known only after RTSP).
    func open(_ port: Port) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard !finished else { return continuation.resume(returning: false) }
                portWaiters[port, default: []].append { continuation.resume(returning: $0) }
                perform(session.addPort(port))
            }
        }
    }

    /// One RTP datagram for the tablet. Dropped if the channel is backed up.
    func send(datagram: Data, to port: UInt16) {
        queue.async { [self] in
            guard !finished else { return }
            perform(session.sendDatagram(datagram, to: port, from: Self.sourcePort))
        }
    }

    /// Calls `done` (on the link's queue) once everything queued so far has left over USB.
    func whenSent(_ done: @escaping () -> Void) {
        queue.async { [self] in
            let target = transfersQueued + outbox.count - outboxHead
            if transfersDone >= target { done() } else { sentWaiters.append((target, done)) }
        }
    }

    private func startListeners() {
        for port in session.ports where port.direction == .toDevice && port.transport == .tcp {
            do {
                let parameters = NWParameters.tcp
                parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port.port)!)
                parameters.allowLocalEndpointReuse = true
                let listener = try NWListener(using: parameters)
                listener.newConnectionHandler = { [weak self] connection in self?.acceptLocal(connection, to: port.port) }
                listener.start(queue: queue)
                listeners.append(listener)
            } catch {
                Log.link.error("Second screen: cannot listen on \(port.port, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// A local client of a `toDevice` port: open a stream to the tablet.
    /// If nothing listens there the client is closed at once, as with a real server.
    private func acceptLocal(_ connection: NWConnection, to port: UInt16) {
        let (id, outputs) = session.openStream(to: port)
        connections[id] = connection
        connection.start(queue: queue)
        perform(outputs)
    }

    /// A connection to one of our `fromDevice` servers comes from this link (so from the tablet)
    /// when its remote port is the local port of a connection the link opened.
    func carries(localPort port: UInt16) -> Bool {
        localPorts.withLock { $0.values.contains(port) }
    }

    /// The tablet connected to a `fromDevice` port: connect to our local server.
    private func connectLocal(_ id: USBTunnel.StreamID, port: UInt16) {
        let options = NWProtocolTCP.Options()
        options.noDelay = true
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: nil, tcp: options))
        connections[id] = connection
        var answered = false
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !answered else { return }
            switch state {
            case .ready:
                answered = true
                if case .hostPort(_, let local)? = connection.currentPath?.localEndpoint {
                    self.localPorts.withLock { $0[id] = local.rawValue }
                }
                self.perform(self.session.acceptIncoming(id, connected: true))
                self.pump(id, connection)
            case .failed, .waiting, .cancelled:
                answered = true
                connection.cancel()
                self.connections[id] = nil
                self.perform(self.session.acceptIncoming(id, connected: false))
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    /// Copies a local connection's bytes into its stream until it closes.
    private func pump(_ id: USBTunnel.StreamID, _ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, complete, error in
            guard let self, self.connections[id] === connection else { return }
            if let data, !data.isEmpty { self.perform(self.session.send(data, on: id)) }
            if complete || error != nil {
                self.drop(id)
                // Closing the stream would drop a goodbye still waiting behind the video.
                if !self.stopping { self.perform(self.session.close(id)) }
                return
            }
            self.pump(id, connection)
        }
    }

    private func drop(_ id: USBTunnel.StreamID) {
        connections.removeValue(forKey: id)?.cancel()
        localPorts.withLock { $0[id] = nil }
    }

    // MARK: Session outputs

    private func perform(_ outputs: [USBTunnelSession.Output]) {
        for output in outputs {
            switch output {
            case .write(let data):
                outbox.append(data)
            case .ready:
                Log.link.notice("Second screen: USB channel ready (daemon \(self.session.deviceVersion ?? "?", privacy: .public))")
                startListeners()
                DispatchQueue.main.async { self.onReady?() }
            case .streamOpened(let id):
                if let connection = connections[id] { pump(id, connection) }
            case .streamFailed(let id), .streamClosed(let id):
                drop(id)
            case .incomingStream(let id, let port):
                // Our server on that port may already be a new session's.
                if !stopping { connectLocal(id, port: port) }
            case .received(let id, let data):
                connections[id]?.send(content: data, completion: .idempotent)
            case .portOpened(let port), .portFailed(let port):
                let ok = if case .portOpened = output { true } else { false }
                portWaiters.removeValue(forKey: port)?.forEach { $0(ok) }
            case .sessionEnded(let reason):
                finish(reason)
            }
        }
        unconfirmed.withLock { [inFlight = session.inFlight] in $0 = inFlight }
        write()
    }

    // MARK: USB I/O

    private func read(into buffer: NSMutableData) {
        guard let inPipe, !finished else { return }
        do {
            try inPipe.enqueueIORequest(with: buffer, completionTimeout: 0) { [weak self] status, transferred in
                guard let self, !self.finished else { return }
                guard status == kIOReturnSuccess else {
                    if status != kIOReturnAborted { self.finish(String(localized: "lettura USB non riuscita (\(String(format: "0x%08x", status)))")) }
                    return
                }
                let data = Data(bytes: buffer.bytes, count: transferred)
                self.read(into: buffer)
                self.receive(data)
            }
        } catch {
            finish(String(localized: "lettura USB non riuscita: \(error.localizedDescription)"))
        }
    }

    /// Bytes read from the tablet, on `queue`.
    func receive(_ data: Data) {
        let skipped = session.skippedBytes
        do { perform(try session.receive(data)) } catch { finish(String(describing: error)) }
        if session.skippedBytes != skipped, let skip = session.lastSkip {
            // The daemon pads some video acks with a stray 0x5a, dozens per second:
            // log the first few, then a running total now and then.
            skipEvents += 1
            if skipEvents <= 3 || skipEvents % 1000 == 0 {
                Log.link.info("Second screen: USB channel skipped \(skip, privacy: .public) (read of \(data.count, privacy: .public) bytes; \(self.session.skippedBytes, privacy: .public) bytes so far)")
            }
        }
    }

    /// One message per OUT transfer, a few transfers queued on the pipe
    /// (which keeps their order). Packing several messages into one transfer
    /// made the daemon lose one now and then: single RTP packets went missing.
    /// A transfer that ends on a packet boundary is followed by a zero-length
    /// packet: otherwise the gadget holds it until more bytes arrive.
    private func write() {
        guard let transfer, !finished else { return }
        while transfersQueued - transfersDone < Self.maxTransfersInFlight, outboxHead < outbox.count {
            let message = outbox[outboxHead]
            outboxHead += 1
            transfersQueued += 1
            do {
                try transfer(message) { [weak self] status in
                    guard let self, !self.finished else { return }
                    guard status == kIOReturnSuccess else {
                        return self.finish(String(localized: "scrittura USB non riuscita (\(String(format: "0x%08x", status)))"))
                    }
                    self.transfersDone += 1
                    // Targets never decrease, so the waiters that are due come first.
                    while let first = self.sentWaiters.first, first.0 <= self.transfersDone { self.sentWaiters.removeFirst().1() }
                    self.write()
                }
            } catch {
                return finish(String(localized: "scrittura USB non riuscita: \(error.localizedDescription)"))
            }
        }
        if outboxHead == outbox.count {
            outbox.removeAll(keepingCapacity: true)
            outboxHead = 0
        } else if outboxHead > 1024 {
            outbox.removeFirst(outboxHead)
            outboxHead = 0
        }
    }
}
