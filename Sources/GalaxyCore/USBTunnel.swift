import Foundation

/// Samsung's USB port forwarder ("CSSVC"), what Windows' Second Screen uses
/// instead of adb. With `conn_gadget` in its USB configuration the tablet runs
/// `ss_conn_daemon2`, which forwards TCP and UDP between a vendor bulk
/// interface (class FF/40/03) and the tablet's 127.0.0.1.
///
/// Every message starts with five little-endian u32: "CONN", type, total
/// length, kind, sequence number. Responses echo the request's sequence number
/// and start their body with a status (0 = ok). See Research/README.md.
public enum USBTunnel {
    public static let headerSize = 20
    /// The daemon stops reading (until the device is reset) after a longer message.
    public static let maxMessageSize = 4095
    static let dataHeaderSize = 0x38
    public static let maxPayload = maxMessageSize - dataHeaderSize
    static let magic: UInt32 = 0x4E4E_4F43   // "CONN"
    static let familyIPv4: UInt32 = 4
    static let loopback = "127.0.0.1"

    public enum Kind: UInt32, Sendable {
        case request = 1, response = 2, indication = 3
    }

    public enum MessageType: UInt32, Sendable {
        case version = 0x02
        case openStream = 0x03
        case closeStream = 0x04
        case data = 0x05
        case deviceInfo = 0x09
        case keepAlive = 0x0A
        case hostAttached = 0x0B
        case sessionClosed = 0x0D
        case openPort = 0x14
        case closePort = 0x15
    }

    public struct Message: Equatable, Sendable {
        public var type: UInt32
        public var kind: UInt32
        public var sequence: UInt32
        public var body: Data

        public init(_ type: MessageType, kind: Kind, sequence: UInt32, body: Data = Data()) {
            self.init(type: type.rawValue, kind: kind.rawValue, sequence: sequence, body: body)
        }

        public init(type: UInt32, kind: UInt32, sequence: UInt32, body: Data) {
            self.type = type
            self.kind = kind
            self.sequence = sequence
            self.body = body
        }

        public var encoded: Data {
            var data = Data(capacity: USBTunnel.headerSize + body.count)
            data.appendLE(USBTunnel.magic)
            data.appendLE(type)
            data.appendLE(UInt32(USBTunnel.headerSize + body.count))
            data.appendLE(kind)
            data.appendLE(sequence)
            return data + body
        }

        /// The status that starts a response's body.
        var status: UInt32 { body.u32(at: 0) ?? .max }
    }

    /// Splits the byte stream read from the bulk IN pipe into messages.
    public struct Decoder: Sendable {
        private var buffer = Data()
        private var previous = "none"
        /// Bytes dropped to find the next header, and where (for the logs).
        public private(set) var skippedBytes = 0
        public private(set) var lastSkip: String?
        public init() {}

        private static let magicBytes = Data("CONN".utf8)

        public mutating func feed(_ data: Data) throws -> [Message] {
            buffer += data
            var messages: [Message] = []
            while buffer.count >= 12 {
                guard buffer.u32(at: 0) == USBTunnel.magic, let type = buffer.u32(at: 4), let length = buffer.u32(at: 8),
                      length >= 16, length <= 1 << 20 else {
                    // Stray bytes: skip to the next header instead of dropping the session.
                    let next = buffer.dropFirst().range(of: Self.magicBytes)?.lowerBound
                    let count = next.map { $0 - buffer.startIndex } ?? max(1, buffer.count - 3)
                    let head = buffer.prefix(min(count, 32)).map { String(format: "%02x", $0) }.joined()
                    lastSkip = "\(count) byte(s) \(head) after \(previous)"
                    skippedBytes += count
                    buffer = Data(buffer.dropFirst(count))
                    continue
                }
                guard buffer.count >= Int(length) else { break }
                let message = buffer.prefix(Int(length))
                buffer = Data(buffer.dropFirst(Int(length)))
                // Indications such as "session closed" are a bare 16-byte header.
                let kind = message.u32(at: 12) ?? 0
                let sequence = length >= 20 ? message.u32(at: 16) ?? 0 : 0
                let body = length > 20 ? Data(message.dropFirst(20)) : Data()
                previous = "type 0x\(String(type, radix: 16)) kind \(kind) length \(length)"
                messages.append(Message(type: type, kind: kind, sequence: sequence, body: body))
            }
            return messages
        }
    }

    public enum Transport: UInt32, Sendable {
        case tcp = 6, udp = 17
    }

    /// A port forwarded through the tablet's daemon.
    public struct Port: Hashable, Sendable {
        public enum Direction: UInt32, Sendable {
            /// The daemon listens on the tablet's 127.0.0.1 and hands us its clients.
            case fromDevice = 1
            /// We reach a server on the tablet's 127.0.0.1.
            case toDevice = 2
        }
        public var direction: Direction
        public var transport: Transport
        public var port: UInt16

        public init(_ direction: Direction, _ transport: Transport, _ port: UInt16) {
            self.direction = direction
            self.transport = transport
            self.port = port
        }
    }

    public typealias StreamID = UInt32
}

/// One session with the tablet's daemon, without I/O: feed it what the USB
/// pipe reads and local events, write out the `.write` outputs in order.
public struct USBTunnelSession: Sendable {
    public typealias Port = USBTunnel.Port
    public typealias StreamID = USBTunnel.StreamID

    public enum Output: Equatable, Sendable {
        /// Bytes for the bulk OUT pipe.
        case write(Data)
        /// Every port is open: streams and datagrams can flow.
        case ready
        /// A stream we opened to the tablet is connected.
        case streamOpened(StreamID)
        /// The tablet refused a stream we opened (nothing listens there yet).
        case streamFailed(StreamID)
        /// Something on the tablet connected to a `.fromDevice` port: connect
        /// locally, then answer with `acceptIncoming`.
        case incomingStream(StreamID, port: UInt16)
        case received(StreamID, Data)
        case streamClosed(StreamID)
        /// A port added with `addPort` after the session was ready.
        case portOpened(Port)
        case portFailed(Port)
        /// The tablet ended the session (or stopped answering); everything is closed.
        case sessionEnded(String)
    }

    enum Pending: Equatable {
        case version, deviceInfo, hostAttached, keepAlive
        case openPort(UInt32)
        case closePort
        case openStream(StreamID)
        case closeStream
        case data(bytes: Int)
    }

    struct Stream {
        var handle: UInt32
        var port: UInt16
        /// The tablet's id for this stream (0 until it answers our open).
        var remote: UInt32
        var queue: [Data] = []
    }

    public private(set) var ports: [Port]
    /// Unacknowledged bytes allowed in flight before TCP data waits.
    public var window = 256 * 1024
    /// Above this many unacknowledged bytes, video datagrams are dropped, which breaks the picture
    /// until the next key frame. A last resort: the sender already waits when `inFlight` grows, but
    /// a full-screen change can be over 1 MB per frame, with a few frames in the encoder.
    public var datagramWindow = 16 * 1024 * 1024
    public private(set) var deviceVersion: String?
    public private(set) var isReady = false
    public private(set) var droppedDatagrams = 0
    public var skippedBytes: Int { decoder.skippedBytes }
    public var lastSkip: String? { decoder.lastSkip }

    private var nextSequence: UInt32 = 1
    private var nextStream: StreamID = 1
    private var pending: [UInt32: Pending] = [:]
    private var uuid = Data(count: 64)
    private var handles: [UInt32: Port] = [:]
    private var portsToOpen = 0
    private var nextHandle: UInt32 = 0x100
    /// Handles the tablet has confirmed.
    private var confirmed: Set<UInt32> = []
    private var streams: [StreamID: Stream] = [:]
    /// Streams with queued data, in the order they asked to send.
    private var waiting: [StreamID] = []
    /// Bytes sent and not acknowledged yet.
    public private(set) var inFlight = 0
    private var unansweredKeepAlives = 0
    private var ended = false
    private var attached = false
    private var decoder = USBTunnel.Decoder()

    public init(ports: [Port]) {
        self.ports = ports
    }

    // MARK: Driving the session

    /// Opens the session: version, device info, "host attached", then every port.
    public mutating func start() -> [Output] {
        [request(.version, as: .version), request(.deviceInfo, as: .deviceInfo)]
    }

    /// Call every ~3 s: the daemon ends a session after ~11 s of silence.
    public mutating func keepAliveTick() -> [Output] {
        guard !ended else { return [] }
        if unansweredKeepAlives >= 3 { return end("the tablet stopped answering on USB") }
        unansweredKeepAlives += 1
        return [request(.keepAlive, as: .keepAlive)]
    }

    public mutating func receive(_ data: Data) throws -> [Output] {
        var outputs: [Output] = []
        for message in try decoder.feed(data) where !ended {
            outputs += try handle(message)
        }
        return outputs
    }

    /// Closes every port; the daemon keeps running for the next session.
    public mutating func stop() -> [Output] {
        guard !ended else { return [] }
        var outputs: [Output] = []
        for handle in handles.keys.sorted() {
            var body = uuid
            body.appendLE(handle)
            outputs.append(request(.closePort, body: body, as: .closePort))
        }
        ended = true
        streams.removeAll()
        waiting.removeAll()
        return outputs
    }

    // MARK: Streams

    /// Opens a TCP stream to a `.toDevice` port. Answered by `.streamOpened` or `.streamFailed`.
    public mutating func openStream(to port: UInt16) -> (StreamID, [Output]) {
        let id = allocateStream()
        guard isReady, let handle = confirmedHandle(for: Port(.toDevice, .tcp, port)) else { return (id, [.streamFailed(id)]) }
        streams[id] = Stream(handle: handle, port: port, remote: 0)
        var body = Data()
        body.appendLE(handle)
        body += Self.address
        body.appendLE(id)
        return (id, [request(.openStream, body: body, as: .openStream(id))])
    }

    /// Answers an `.incomingStream` once the local side is connected (or not).
    public mutating func acceptIncoming(_ id: StreamID, connected: Bool) -> [Output] {
        guard let stream = streams[id], let sequence = incoming.removeValue(forKey: id) else { return [] }
        var body = Data()
        body.appendLE(UInt32(connected ? 0 : 4))
        body.appendLE(UInt32(connected ? 0 : 111))   // ECONNREFUSED
        body.appendLE(stream.handle)
        body += Self.address
        body.appendLE(id)
        if !connected { streams[id] = nil }
        return [response(.openStream, sequence: sequence, body: body)]
    }

    private var incoming: [StreamID: UInt32] = [:]

    /// Queues bytes for a stream; they go out as the window allows.
    public mutating func send(_ data: Data, on id: StreamID) -> [Output] {
        guard streams[id] != nil, !data.isEmpty else { return [] }
        var offset = 0
        while offset < data.count {
            let end = min(data.count, offset + USBTunnel.maxPayload)
            streams[id]!.queue.append(data.subdata(in: data.startIndex + offset ..< data.startIndex + end))
            offset = end
        }
        if !waiting.contains(id) { waiting.append(id) }
        return flush()
    }

    public mutating func close(_ id: StreamID) -> [Output] {
        guard let stream = streams.removeValue(forKey: id) else { return [] }
        waiting.removeAll { $0 == id }
        incoming[id] = nil
        guard stream.remote != 0 else { return [] }
        var body = Data()
        body.appendLE(stream.handle)
        body += Self.address
        body.appendLE(stream.remote)
        return [request(.closeStream, body: body, as: .closeStream)]
    }

    /// Sends a datagram to a `.toDevice` UDP port. Dropped (like any UDP)
    /// when too much is unacknowledged or it does not fit one message.
    public mutating func sendDatagram(_ data: Data, to port: UInt16, from sourcePort: UInt16) -> [Output] {
        guard isReady, let handle = confirmedHandle(for: Port(.toDevice, .udp, port)),
              data.count <= USBTunnel.maxPayload, inFlight < datagramWindow else {
            droppedDatagrams += 1
            return []
        }
        // The sender id picks the daemon's socket on the tablet: the port itself.
        return [dataMessage(.udp, handle: handle, sender: UInt32(port), receiver: UInt32(sourcePort), port: port, payload: data)]
    }

    // MARK: Incoming messages

    private mutating func handle(_ message: USBTunnel.Message) throws -> [Output] {
        switch USBTunnel.Kind(rawValue: message.kind) {
        case .response:
            return try handleResponse(message)
        case .request:
            return handleRequest(message)
        case .indication:
            // The previous session's "closed" can still sit in the pipe: only
            // an indication after our attach is about this session.
            if message.type == USBTunnel.MessageType.sessionClosed.rawValue, attached { return end("the tablet closed the USB session") }
            return []
        case nil:
            return []
        }
    }

    private mutating func handleResponse(_ message: USBTunnel.Message) throws -> [Output] {
        guard let what = pending.removeValue(forKey: message.sequence) else { return [] }
        let ok = message.status == 0
        switch what {
        case .version:
            deviceVersion = message.body.cString(at: 12, length: 64)
            return []
        case .deviceInfo:
            guard ok, message.body.count >= 4 + 64 else { return end("the tablet sent no device info") }
            uuid = message.body.subdata(in: message.body.startIndex + 4 ..< message.body.startIndex + 68)
            return [request(.hostAttached, as: .hostAttached)]
        case .hostAttached:
            guard ok else { return end("the tablet refused the USB session (status \(message.status))") }
            attached = true
            return openPorts()
        case .openPort(let handle) where isReady:
            guard let port = handles[handle] else { return [] }
            guard ok else {
                handles[handle] = nil
                return [.portFailed(port)]
            }
            confirmed.insert(handle)
            return [.portOpened(port)]
        case .openPort(let handle):
            guard ok else {
                let port = handles[handle]?.port ?? 0
                return end("the tablet could not open port \(port) (status \(message.status))")
            }
            confirmed.insert(handle)
            portsToOpen -= 1
            guard portsToOpen == 0, !isReady else { return [] }
            isReady = true
            return [.ready]
        case .keepAlive:
            unansweredKeepAlives = 0
            return []
        case .openStream(let id):
            guard streams[id] != nil else { return [] }
            guard ok, let remote = message.body.u32(at: 28) else {
                streams[id] = nil
                return [.streamFailed(id)]
            }
            streams[id]!.remote = remote
            return [.streamOpened(id)] + flush()
        case .data(let bytes):
            inFlight -= bytes
            return flush()
        case .closePort, .closeStream:
            return []
        }
    }

    private mutating func handleRequest(_ message: USBTunnel.Message) -> [Output] {
        let body = message.body
        switch USBTunnel.MessageType(rawValue: message.type) {
        case .openStream:
            // handle, address (16), the tablet's stream id
            guard let handle = body.u32(at: 0), let remote = body.u32(at: 20), let port = handles[handle],
                  port.direction == .fromDevice, port.transport == .tcp else {
                return [response(.openStream, sequence: message.sequence, body: Self.failure)]
            }
            let id = allocateStream()
            streams[id] = Stream(handle: handle, port: port.port, remote: remote)
            incoming[id] = message.sequence
            return [.incomingStream(id, port: port.port)]
        case .data:
            // proto, handle, family, sender id, receiver id, port, port, header size, length
            var ack = Data()
            ack.appendLE(UInt32(0))
            ack.appendLE(UInt32(USBTunnel.headerSize + body.count))
            ack.appendLE(UInt32(0))
            var outputs: [Output] = [response(.data, sequence: message.sequence, body: ack)]
            guard let proto = body.u32(at: 0), let receiver = body.u32(at: 16),
                  let headerSize = body.u32(at: 28), let length = body.u32(at: 32),
                  Int(headerSize) >= USBTunnel.headerSize + 36,
                  body.count >= Int(headerSize) - USBTunnel.headerSize + Int(length) else { return outputs }
            // Datagrams only go to the tablet: one it sends has nowhere to go.
            if proto != USBTunnel.Transport.udp.rawValue, streams[receiver] != nil {
                let start = body.startIndex + Int(headerSize) - USBTunnel.headerSize
                outputs.append(.received(receiver, body.subdata(in: start ..< start + Int(length))))
            }
            return outputs
        case .closeStream:
            // handle, address (16), our stream id
            var outputs = [response(.closeStream, sequence: message.sequence, body: Data(count: 4))]
            if let id = body.u32(at: 20), streams.removeValue(forKey: id) != nil {
                waiting.removeAll { $0 == id }
                incoming[id] = nil
                outputs.append(.streamClosed(id))
            }
            return outputs
        default:
            return [response(message.type, sequence: message.sequence, body: Self.failure)]
        }
    }

    // MARK: Helpers

    private static let failure: Data = {
        var data = Data()
        data.appendLE(UInt32(1))
        return data
    }()

    private static let address: Data = {
        var data = Data(USBTunnel.loopback.utf8)
        data.count = 16
        return data
    }()

    private mutating func openPorts() -> [Output] {
        guard !ports.isEmpty else {
            isReady = true
            return [.ready]
        }
        portsToOpen = ports.count
        return ports.map { openPortRequest($0) }
    }

    /// Forwards one more port. Before the session is ready it joins the
    /// initial ones; afterwards it is answered by `.portOpened` or `.portFailed`.
    public mutating func addPort(_ port: Port) -> [Output] {
        guard !ended else { return [.portFailed(port)] }
        if handleID(for: port) != nil { return isReady ? [.portOpened(port)] : [] }
        ports.append(port)
        if !isReady {
            // Not attached yet: opened with the others. Attaching: join them now.
            guard !handles.isEmpty else { return [] }
            portsToOpen += 1
        }
        return [openPortRequest(port)]
    }

    private mutating func openPortRequest(_ port: Port) -> Output {
        let handle = nextHandle
        nextHandle += 1
        handles[handle] = port
        var body = Data()
        body.appendLE(handle)
        body += uuid
        // CONN_CONNECTION_PARAM: type 1, revision 1, size 28, operation, family, protocol, port, dynamic, client port
        body += Data([1, 1])
        body.appendLE(UInt16(28))
        body.appendLE(port.direction.rawValue)
        body.appendLE(USBTunnel.familyIPv4)
        body.appendLE(port.transport.rawValue)
        body.appendLE(UInt32(port.port))
        body.appendLE(UInt32(0))
        body.appendLE(UInt32(0))
        return request(.openPort, body: body, as: .openPort(handle))
    }

    private func handleID(for port: Port) -> UInt32? {
        handles.first { $0.value == port }?.key
    }

    private func confirmedHandle(for port: Port) -> UInt32? {
        handleID(for: port).flatMap { confirmed.contains($0) ? $0 : nil }
    }

    private mutating func allocateStream() -> StreamID {
        defer { nextStream = nextStream == .max ? 1 : nextStream + 1 }
        return nextStream
    }

    /// Sends queued stream data while the window allows.
    private mutating func flush() -> [Output] {
        var outputs: [Output] = []
        while let id = waiting.first {
            guard let stream = streams[id], stream.remote != 0 else {
                waiting.removeFirst()
                if streams[id] != nil { waiting.append(id) }   // still opening: keep its turn for later
                if waiting.allSatisfy({ streams[$0]?.remote == 0 }) { break }
                continue
            }
            guard let chunk = stream.queue.first else {
                waiting.removeFirst()
                continue
            }
            guard inFlight == 0 || inFlight + chunk.count + USBTunnel.dataHeaderSize <= window else { break }
            streams[id]!.queue.removeFirst()
            outputs.append(dataMessage(.tcp, handle: stream.handle, sender: id, receiver: stream.remote, port: stream.port, payload: chunk))
            if streams[id]!.queue.isEmpty { waiting.removeFirst() }
        }
        return outputs
    }

    private mutating func dataMessage(_ transport: USBTunnel.Transport, handle: UInt32, sender: UInt32, receiver: UInt32,
                                      port: UInt16, payload: Data) -> Output {
        var body = Data(capacity: USBTunnel.dataHeaderSize - USBTunnel.headerSize + payload.count)
        body.appendLE(transport.rawValue)
        body.appendLE(handle)
        body.appendLE(USBTunnel.familyIPv4)
        body.appendLE(sender)
        body.appendLE(receiver)
        body.appendLE(UInt32(port))
        body.appendLE(UInt32(port))
        body.appendLE(UInt32(USBTunnel.dataHeaderSize))
        body.appendLE(UInt32(payload.count))
        body += payload
        let size = USBTunnel.headerSize + body.count
        inFlight += size
        return request(.data, body: body, as: .data(bytes: size))
    }

    private mutating func request(_ type: USBTunnel.MessageType, body: Data = Data(), as what: Pending) -> Output {
        let sequence = nextSequence
        nextSequence = nextSequence == .max ? 1 : nextSequence + 1
        pending[sequence] = what
        return .write(USBTunnel.Message(type, kind: .request, sequence: sequence, body: body).encoded)
    }

    private func response(_ type: USBTunnel.MessageType, sequence: UInt32, body: Data) -> Output {
        response(type.rawValue, sequence: sequence, body: body)
    }

    private func response(_ type: UInt32, sequence: UInt32, body: Data) -> Output {
        .write(USBTunnel.Message(type: type, kind: USBTunnel.Kind.response.rawValue, sequence: sequence, body: body).encoded)
    }

    private mutating func end(_ reason: String) -> [Output] {
        guard !ended else { return [] }
        ended = true
        isReady = false
        streams.removeAll()
        waiting.removeAll()
        incoming.removeAll()
        return [.sessionEnded(reason)]
    }
}

extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    func u32(at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= count else { return nil }
        let base = startIndex + offset
        return UInt32(self[base]) | UInt32(self[base + 1]) << 8 | UInt32(self[base + 2]) << 16 | UInt32(self[base + 3]) << 24
    }

    func cString(at offset: Int, length: Int) -> String? {
        guard offset >= 0, offset < count else { return nil }
        let slice = self[(startIndex + offset) ..< (startIndex + Swift.min(count, offset + length))]
        return String(decoding: slice.prefix { $0 != 0 }, as: UTF8.self)
    }
}
