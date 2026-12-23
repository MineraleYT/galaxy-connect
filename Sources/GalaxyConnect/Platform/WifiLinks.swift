import Foundation
import Network
import GalaxyCore

extension NWParameters {
    /// TCP for links to a device on the LAN. A device that leaves the network
    /// (airplane mode, Wi-Fi off) never closes its socket: without these
    /// limits the link stays "up" for minutes and swallows every command.
    /// Dropped after 6 s of unacknowledged data, or 3 failed probes when idle.
    static var phoneLink: NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        tcp.connectionDropTime = 6
        return NWParameters(tls: nil, tcp: tcp)
    }
}

/// A TCP socket carrying varint-framed messages. Main queue only.
final class FramedSocket {
    var onFrame: ((Data) -> Void)?
    var onClose: ((String) -> Void)?

    private let connection: NWConnection
    private var reader = FrameReader(maximumFrame: FrameReader.handshakeLimit)
    private var closed = false
    /// Closes the socket if the peer has not authenticated in time (see `InboundAdmission`).
    private var handshakeDeadline: DispatchWorkItem?

    init(connection: NWConnection) { self.connection = connection }

    convenience init(host: String, port: UInt16) {
        self.init(connection: NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .phoneLink))
    }

    func start(onReady: @escaping () -> Void) {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: onReady()
            case .failed(let error): self?.close("TCP: \(error)")
            case .waiting(let error): self?.close(String(localized: "TCP in attesa: \(String(describing: error))"))
            default: break
            }
        }
        // The Mac lost the network (Wi-Fi off): give up now, so commands go back to Bluetooth.
        connection.viabilityUpdateHandler = { [weak self] viable in
            if !viable { self?.close(String(localized: "Rete non disponibile.")) }
        }
        let deadline = DispatchWorkItem { [weak self] in
            self?.close(String(localized: "Il dispositivo non si è autenticato in tempo."))
        }
        handshakeDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + InboundAdmission.handshakeTimeout, execute: deadline)
        connection.start(queue: .main)
        receive()
    }

    /// The peer has authenticated: from now on it may send frames of any allowed size, and
    /// the socket stays open past the handshake deadline.
    func authenticated() {
        handshakeDeadline?.cancel()
        handshakeDeadline = nil
        reader.maximumFrame = ProtoWire.maximumMessage
    }

    func send(_ message: Data) {
        guard !closed else { return }
        connection.send(content: FrameReader.frame(message), completion: .contentProcessed { [weak self] error in
            if let error { self?.close(String(localized: "Invio TCP: \(String(describing: error))")) }
        })
    }

    func close(_ reason: String) {
        guard !closed else { return }
        closed = true
        handshakeDeadline?.cancel()
        handshakeDeadline = nil
        connection.cancel()
        onClose?(reason)
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                self.reader.append(data)
                do {
                    while !self.closed, let frame = try self.reader.next() { self.onFrame?(frame) }
                } catch {
                    self.close(String(localized: "Dati non validi."))
                    return
                }
            }
            if let error { self.close(String(localized: "Ricezione TCP: \(String(describing: error))")); return }
            if complete { self.close(String(localized: "Il telefono ha chiuso la connessione.")); return }
            self.receive()
        }
    }
}

/// An account-authenticated command channel over Wi-Fi, either opened by the
/// Mac (accepting the phone's handover offer) or by the phone (to our listener).
@MainActor
final class CommandLink {
    enum Role {
        case initiator(channel: String?, expectedPeer: BluetoothAddress?)
        case responder
    }

    var onReady: (() -> Void)?
    var onCommand: ((CommandPacket, Command) -> Void)?
    var onClose: ((String) -> Void)?
    private(set) var ready = false
    /// Whether the device opened this link to one of our listeners.
    var isInbound: Bool { if case .responder = role { true } else { false } }
    /// The account device that authenticated on this link.
    private(set) var peer: BluetoothAddress?
    var sessionKey: Data? { session?.sessionKey }

    private let socket: FramedSocket
    private let profile: AccountProfile
    private let role: Role
    private var initiator: Handshake.Initiator?
    private var responder: Handshake.Responder?
    private var session: CommandSession?

    init(socket: FramedSocket, profile: AccountProfile, role: Role) {
        self.socket = socket
        self.profile = profile
        self.role = role
    }

    func start() {
        socket.onFrame = { [weak self] frame in MainActor.assumeIsolated { self?.handle(frame) } }
        socket.onClose = { [weak self] reason in MainActor.assumeIsolated { self?.closed(reason) } }
        socket.start { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                do {
                    switch self.role {
                    case .initiator(let channel, let expected):
                        let initiator = try Handshake.Initiator(profile: self.profile, expectedPeer: expected)
                        self.initiator = initiator
                        self.socket.send(try initiator.hello(channel: channel).encoded)
                    case .responder:
                        self.responder = try Handshake.Responder(profile: self.profile)
                    }
                } catch {
                    self.socket.close(String(describing: error))
                }
            }
        }
    }

    func send(_ handler: CommandPacket.Handler, _ command: Command, context: Data) {
        guard var session else { return }
        if let packet = try? session.frame(handler: handler, command: command, extendedContext: context) {
            self.session = session
            // `frame` adds the varint prefix; FramedSocket adds its own, so strip ours.
            var reader = FrameReader()
            reader.append(packet)
            if let message = try? reader.next() { socket.send(message) }
        }
    }

    func close() { socket.close(String(localized: "Chiuso.")) }

    private func closed(_ reason: String) {
        keepAlive?.invalidate()
        keepAlive = nil
        ready = false
        session = nil
        onClose?(reason)
    }

    private func handle(_ frame: Data) {
        do {
            let packet = try CommandPacket(decoding: frame)
            if let session {
                onCommand?(packet, try session.open(packet))
                return
            }
            if let initiator {
                let (confirmation, result) = try initiator.finish(packet)
                socket.send(confirmation.encoded)
                self.initiator = nil
                becomeReady(result)
            } else if let responder {
                if !answered {
                    socket.send(try responder.answer(packet).encoded)
                    answered = true
                } else {
                    becomeReady(try responder.confirm(packet))
                }
            }
        } catch {
            socket.close(String(describing: error))
        }
    }

    private var answered = false
    private var keepAlive: Timer?

    private func becomeReady(_ result: Handshake.Result) {
        session = CommandSession(result: result, revision: profile.revision)
        socket.authenticated()
        peer = result.peer.address
        ready = true
        // The phone drops an idle link after ~25 s.
        keepAlive = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.send(.communication, Command(id: 3, kind: .request, payload: Data([1])), context: Data())
            }
        }
        Log.link.info("Wi-Fi command link ready")
        onReady?()
    }
}

/// Uploads one image archive to a data channel the phone opened for it.
@MainActor
final class UploadConnection {
    var onFinish: ((Result<Void, Error>) -> Void)?

    private let socket: FramedSocket
    private let profile: AccountProfile
    private let channel: String
    private var upload: ImageUpload
    private var initiator: Handshake.Initiator?
    private var key = Data()
    private var finished = false
    private var deadline: Task<Void, Never>?

    init(host: String, port: UInt16, channel: String, profile: AccountProfile, sequence: UInt8, data: Data) {
        socket = FramedSocket(host: host, port: port)
        self.profile = profile
        self.channel = channel
        upload = ImageUpload(sequence: sequence, data: data)
    }

    func start() {
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled else { return }
            self?.finish(.failure(GalaxyError.rejected(String(localized: "Invio dell'immagine scaduto."))))
        }
        socket.onFrame = { [weak self] frame in MainActor.assumeIsolated { self?.handle(frame) } }
        socket.onClose = { [weak self] reason in MainActor.assumeIsolated { self?.finish(.failure(GalaxyError.rejected(reason))) } }
        socket.start { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                do {
                    let initiator = try Handshake.Initiator(profile: self.profile)
                    self.initiator = initiator
                    self.socket.send(try initiator.hello(channel: self.channel).encoded)
                } catch {
                    self.finish(.failure(error))
                }
            }
        }
    }

    private func handle(_ frame: Data) {
        do {
            if let initiator {
                let (confirmation, result) = try initiator.finish(CommandPacket(decoding: frame))
                socket.send(confirmation.encoded)
                self.initiator = nil
                socket.authenticated()
                key = result.sessionKey
                Log.clipboard.info("Upload channel authenticated; sending image")
                try perform(upload.start())
                return
            }
            for item in try ClipboardData.decode(frame, key: key) {
                try perform(try upload.receive(item))
            }
        } catch {
            finish(.failure(error))
        }
    }

    private func perform(_ outputs: [ImageUpload.Output]) throws {
        for output in outputs {
            switch output {
            case .send(.command(let command)):
                socket.send(try ClipboardData.encode(command: command, key: key))
            case .send(.chunk(let data)):
                socket.send(try ClipboardData.encode(chunk: data, key: key))
            case .finished:
                finish(.success(()))
            }
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        guard !finished else { return }
        finished = true
        deadline?.cancel()
        onFinish?(result)
        Task { [socket] in
            try? await Task.sleep(for: .seconds(1))
            socket.close("Fine.")
        }
    }
}
