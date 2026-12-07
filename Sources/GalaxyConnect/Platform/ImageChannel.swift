import Foundation
import Network
import CoreWLAN
import GalaxyCore

/// Receives images the phone copied. The Mac listens on a TCP port, asks the
/// phone (over Bluetooth) to connect to it with a one-time channel name, then
/// authenticates the socket with the account key before any data flows.
@MainActor
final class ImageChannel {
    var onImage: ((Data, String) -> Void)?

    private let profile: AccountProfile
    private var listener: NWListener?
    private var pending: [String: (sequence: UInt8, expires: Date)] = [:]
    private var connections: [ObjectIdentifier: ImageConnection] = [:]

    init(profile: AccountProfile) { self.profile = profile }

    /// Registers a channel name for `sequence`; the phone has 20 s to connect.
    func expect(name: String, sequence: UInt8) {
        pending = pending.filter { $0.value.expires > .now }
        pending[name] = (sequence, .now.addingTimeInterval(20))
    }

    func port() async throws -> UInt16 {
        if let port = listener?.port?.rawValue { return port }
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated { self?.accept(connection) }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            // The handler runs on the main queue (see start(queue:)), so the flag is not shared across threads.
            let once = ResumeOnce(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume(nil)
                case .failed(let error): once.resume(error)
                case .cancelled: once.resume(CancellationError())
                default: break
                }
            }
            listener.start(queue: .main)
        }
        guard let port = listener.port?.rawValue else { throw GalaxyError.rejected("Nessuna porta disponibile per le immagini.") }
        Log.clipboard.info("Image listener on port \(port, privacy: .public)")
        return port
    }

    func stop() {
        listener?.cancel()
        listener = nil
        connections.values.forEach { $0.cancel() }
        connections = [:]
        pending = [:]
    }

    private func accept(_ connection: NWConnection) {
        guard connections.count < 2, !pending.isEmpty else { connection.cancel(); return }
        let handler = ImageConnection(connection: connection, profile: profile) { [weak self] name in
            guard let self, let entry = self.pending.removeValue(forKey: name), entry.expires > .now else { return nil }
            return entry.sequence
        }
        let id = ObjectIdentifier(handler)
        handler.onFinish = { [weak self] result in
            guard let self else { return }
            self.connections[id] = nil
            switch result {
            case .success(let (data, name)):
                Log.clipboard.info("Received image, \(data.count, privacy: .public) bytes")
                self.onImage?(data, name)
            case .failure(let error):
                Log.clipboard.error("Image transfer failed: \(String(describing: error), privacy: .public)")
            }
        }
        connections[id] = handler
        handler.start()
    }
}

/// One inbound data socket: responder handshake, then an `ImageDownload`.
@MainActor
private final class ImageConnection {
    var onFinish: ((Result<(Data, String), Error>) -> Void)?

    private let connection: NWConnection
    private let responder: Handshake.Responder?
    private let claim: (String) -> UInt8?
    private var reader = FrameReader()
    private var stage = 0  // 0 hello, 1 confirm, 2 data
    private var key = Data()
    private var download: ImageDownload?
    private var finished = false
    private var deadline: Task<Void, Never>?

    init(connection: NWConnection, profile: AccountProfile, claim: @escaping (String) -> UInt8?) {
        self.connection = connection
        self.responder = try? Handshake.Responder(profile: profile)
        self.claim = claim
    }

    func start() {
        connection.start(queue: .main)
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled else { return }
            self?.fail(GalaxyError.rejected("Trasferimento dell'immagine scaduto."))
        }
        receive()
    }

    func cancel() {
        deadline?.cancel()
        connection.cancel()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, !self.finished else { return }
                if let data, !data.isEmpty {
                    self.reader.append(data)
                    do {
                        while let frame = try self.reader.next() { try self.handle(frame) }
                    } catch {
                        self.fail(error)
                        return
                    }
                }
                if let error { self.fail(error); return }
                if complete { self.fail(GalaxyError.rejected("Il telefono ha chiuso il trasferimento.")); return }
                if !self.finished { self.receive() }
            }
        }
    }

    private func handle(_ frame: Data) throws {
        guard let responder else { throw GalaxyError.rejected("Profilo non valido.") }
        switch stage {
        case 0:
            let reply = try responder.answer(CommandPacket(decoding: frame))
            guard let name = responder.channel, ClipboardData.isValidChannelName(name), let sequence = claim(name) else {
                throw GalaxyError.rejected("Connessione non richiesta.")
            }
            download = ImageDownload(sequence: sequence)
            send(reply.framed)
            stage = 1
        case 1:
            key = try responder.confirm(CommandPacket(decoding: frame)).sessionKey
            stage = 2
            try perform(download?.start() ?? [])
        default:
            for item in try ClipboardData.decode(frame, key: key) {
                guard var download else { return }
                let outputs = try download.receive(item)
                self.download = download
                try perform(outputs)
            }
        }
    }

    private func perform(_ outputs: [ImageDownload.Output]) throws {
        for output in outputs {
            switch output {
            case .send(let command):
                send(FrameReader.frame(try ClipboardData.encode(command: command, key: key)))
            case .finished(let data, let name):
                finished = true
                deadline?.cancel()
                onFinish?(.success((data, name)))
                // Let the final "done" command leave before closing.
                Task { [connection] in
                    try? await Task.sleep(for: .seconds(1))
                    connection.cancel()
                }
            }
        }
    }

    private func send(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    private func fail(_ error: Error) {
        guard !finished else { return }
        finished = true
        deadline?.cancel()
        connection.cancel()
        onFinish?(.failure(error))
    }
}

enum LocalNetworks {
    /// IPv4 addresses of active en* interfaces, in the shape Samsung expects.
    static func current() -> [ClipboardData.Network] {
        let wifi = CWWiFiClient.shared().interface()
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }

        var hardware: [String: String] = [:]
        var cursor = head
        while let entry = cursor?.pointee {
            defer { cursor = entry.ifa_next }
            guard let addr = entry.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_LINK) else { continue }
            let link = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_dl.self).pointee
            guard link.sdl_alen == 6 else { continue }
            let mac = withUnsafeBytes(of: link.sdl_data) { bytes in
                bytes.dropFirst(Int(link.sdl_nlen)).prefix(6).map { String(format: "%02x", $0) }.joined(separator: ":")
            }
            hardware[String(cString: entry.ifa_name)] = mac
        }

        var result: [ClipboardData.Network] = []
        cursor = head
        while let entry = cursor?.pointee {
            defer { cursor = entry.ifa_next }
            let name = String(cString: entry.ifa_name)
            guard name.hasPrefix("en"), entry.ifa_flags & UInt32(IFF_UP) != 0,
                  let addr = entry.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET),
                  let mask = entry.ifa_netmask else { continue }
            let isWiFi = wifi?.interfaceName == name
            result.append(ClipboardData.Network(
                isWiFi: isWiFi, ip: numeric(addr), mask: numeric(mask),
                hardwareAddress: hardware[name] ?? "",
                bssid: isWiFi ? wifi?.bssid() ?? "" : "",
                ssid: isWiFi ? wifi?.ssid() ?? "" : ""))
        }
        return result
    }

    private static func numeric(_ address: UnsafeMutablePointer<sockaddr>) -> String {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
        return String(cString: host)
    }
}

/// Resumes a continuation at most once.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    init(_ continuation: CheckedContinuation<Void, Error>) { self.continuation = continuation }
    func resume(_ error: Error?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        if let error { pending?.resume(throwing: error) } else { pending?.resume() }
    }
}
