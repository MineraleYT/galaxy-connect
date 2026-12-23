import Foundation
import Network
import GalaxyCore

/// TLS to a Samsung P-CSCF. Certificates are validated by the system: there is no insecure fallback.
final class SIPTLSTransport: SIPTransport, @unchecked Sendable {
    /// How long the path may stay unusable (interface down, Wi-Fi lost) before the connection is given up.
    static let viabilityGrace: TimeInterval = 20

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "sip.tls")
    private var stream = SIPStream()
    private let lock = NSLock()
    private var pongs = 0
    /// Pending give-up after the path became unviable. Touched only on `queue`.
    private var unviable: DispatchWorkItem?

    /// `server` is `host:port` as Samsung returns it. Anything else is refused.
    private init(server: String) throws {
        guard let endpoint = URLComponents(string: "tls://" + server), let host = endpoint.host, !host.isEmpty,
              let raw = endpoint.port, let port = UInt16(exactly: raw), port > 0,
              endpoint.user == nil, endpoint.password == nil, endpoint.path.isEmpty,
              endpoint.query == nil, endpoint.fragment == nil, let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw GalaxyError.malformed(String(localized: "Indirizzo del server chiamate non valido."))
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        // A peer that vanished is noticed even when the server never answers SIP keepalives.
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 60
        tcp.keepaliveInterval = 10
        tcp.keepaliveCount = 3
        connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: NWParameters(tls: NWProtocolTLS.Options(), tcp: tcp))
    }

    /// Connects and returns once TLS is established. Use as the registrar's `SIPConnector`.
    /// The handlers stay installed afterwards: a connection that fails, or whose path stays unviable, is
    /// cancelled, so the pending `receive()` throws and the registrar learns the connection is gone.
    static func connect(_ server: String) async throws -> SIPTLSTransport {
        let transport = try SIPTLSTransport(server: server)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (pending: CheckedContinuation<Void, Error>) in
                let finished = Flag()
                transport.connection.stateUpdateHandler = { [weak transport] state in
                    switch state {
                    case .ready: if finished.set() { pending.resume() }
                    case .failed(let error):
                        if finished.set() { pending.resume(throwing: error) } else { transport?.connection.cancel() }
                    case .cancelled:
                        if finished.set() { pending.resume(throwing: GalaxyError.rejected(String(localized: "Connessione alle chiamate chiusa."))) }
                    default: break
                    }
                }
                transport.connection.viabilityUpdateHandler = { [weak transport] viable in transport?.viabilityChanged(viable) }
                transport.connection.start(queue: transport.queue)
            }
        } onCancel: {
            transport.connection.cancel()
        }
        return transport
    }

    /// Runs on `queue`.
    private func viabilityChanged(_ viable: Bool) {
        unviable?.cancel()
        unviable = nil
        guard !viable else { return }
        let giveUp = DispatchWorkItem { [weak self] in self?.connection.cancel() }
        unviable = giveUp
        queue.asyncAfter(deadline: .now() + Self.viabilityGrace, execute: giveUp)
    }

    /// Gives the connection up now if its path is unusable, without waiting for `viabilityGrace`.
    func closeIfUnviable() {
        queue.async { if self.unviable != nil { self.connection.cancel() } }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (pending: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { pending.resume(throwing: error) } else { pending.resume() }
            })
        }
    }

    var pongsReceived: Int { lock.withLock { pongs } }

    func receive() async throws -> SIPMessage {
        while true {
            let message = try stream.next()
            let seen = stream.keepalives
            lock.withLock { pongs = seen }
            if let message { return message }
            let data: Data = try await withCheckedThrowingContinuation { pending in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, error in
                    if let error { pending.resume(throwing: error) }
                    else if let data, !data.isEmpty { pending.resume(returning: data) }
                    else { pending.resume(throwing: GalaxyError.rejected(String(localized: "Il server delle chiamate ha chiuso la connessione."))) }
                }
            }
            try stream.append(data)
        }
    }

    func close() { connection.cancel() }

    /// One-shot flag so a continuation is resumed exactly once.
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func set() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
    }
}
