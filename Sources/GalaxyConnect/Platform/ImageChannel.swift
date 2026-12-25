import Foundation
import Network
import CoreWLAN
import GalaxyCore

/// Receives files from the phone: images it copied, and photos or document
/// scans we asked for (remote media). The Mac listens on a TCP port, asks the
/// phone (over Bluetooth) to connect to it with a one-time channel name, then
/// authenticates the socket with the account key before any data flows.
@MainActor
final class ImageChannel {
    /// What a channel name was handed out for.
    enum Purpose {
        case clipboardImage(sequence: UInt8)
        case remoteMedia
    }

    var onImage: ((Data, String) -> Void)?
    /// A remote media file arrived.
    var onMedia: ((Data, String) -> Void)?
    /// A remote media channel ended: nil when every file arrived, else why it failed.
    var onMediaEnd: ((String?) -> Void)?

    var profile: AccountProfile
    private var listener: NWListener?
    private var pending: [String: (purpose: Purpose, expires: Date)] = [:]
    /// Oldest first.
    private var connections: [ImageConnection] = []

    init(profile: AccountProfile) { self.profile = profile }

    /// Registers a channel name for `sequence`; the phone has 20 s to connect.
    func expect(name: String, sequence: UInt8) {
        pending = pending.filter { $0.value.expires > .now }
        pending[name] = (.clipboardImage(sequence: sequence), .now.addingTimeInterval(20))
    }

    /// Registers a channel name for remote media. The phone connects once it is
    /// ready, which can take a while (the user is framing the picture).
    func expectMedia(name: String) {
        pending = pending.filter { $0.value.expires > .now }
        pending[name] = (.remoteMedia, .now.addingTimeInterval(600))
    }

    /// Closes remote media transfers still open (the request was cancelled).
    func stopMedia() {
        pending = pending.filter { if case .remoteMedia = $0.value.purpose { false } else { true } }
        connections.filter(\.isMedia).forEach { $0.cancel() }
    }

    /// The port of the image listener, started on first use. Callers that arrive while it is
    /// starting wait for the same listener; a listener that failed is replaced on the next call.
    func port() async throws -> UInt16 {
        try await startup.value { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.startListener()
        }
    }

    private let startup = SharedStartup<UInt16>()

    private func startListener() async throws -> UInt16 {
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated { self?.accept(connection) }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let finished = OneShot()
            // Runs on the main queue (see start(queue:)).
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                switch state {
                case .ready:
                    if finished.set() { continuation.resume() }
                case .failed(let error):
                    if finished.set() { continuation.resume(throwing: error) }
                    MainActor.assumeIsolated { if let listener { self?.ended(listener) } }
                case .cancelled:
                    if finished.set() { continuation.resume(throwing: CancellationError()) }
                    MainActor.assumeIsolated { if let listener { self?.ended(listener) } }
                default:
                    break
                }
            }
            listener.start(queue: .main)
        }
        // Until the listener is ready its port reads 0; it may also have been stopped meanwhile.
        guard self.listener === listener, case .ready = listener.state, let port = listener.port?.rawValue, port != 0 else {
            ended(listener)
            throw GalaxyError.rejected(String(localized: "Nessuna porta disponibile per le immagini."))
        }
        Log.clipboard.info("Image listener on port \(port, privacy: .public)")
        return port
    }

    /// The listener failed or was stopped: the next `port()` starts a new one.
    private func ended(_ listener: NWListener) {
        listener.cancel()
        guard self.listener === listener else { return }
        self.listener = nil
        startup.reset()
    }

    func stop() {
        startup.reset()
        listener?.cancel()
        listener = nil
        connections.forEach { $0.cancel() }
        connections = []
        pending = [:]
    }

    private func accept(_ connection: NWConnection) {
        guard !pending.isEmpty else { connection.cancel(); return }
        // Only authenticated sockets count toward the limit: idle ones must not keep the phone out.
        let unauthenticated = connections.filter { !$0.isAuthenticated }
        switch InboundAdmission.decide(authenticated: connections.count - unauthenticated.count, pending: unauthenticated.count, limit: 2) {
        case .accept: break
        case .acceptClosingOldestPending: unauthenticated.first?.failAuthentication()
        case .refuse: connection.cancel(); return
        }
        let handler = ImageConnection(connection: connection, profile: profile) { [weak self] name in
            guard let self, let entry = self.pending.removeValue(forKey: name), entry.expires > .now else { return nil }
            return entry.purpose
        }
        handler.onMedia = { [weak self] data, name in
            Log.clipboard.info("Received remote media, \(data.count, privacy: .public) bytes")
            self?.onMedia?(data, name)
        }
        handler.onFinish = { [weak self, weak handler] result in
            guard let self else { return }
            self.connections.removeAll { $0 === handler }
            let media = handler?.isMedia ?? false
            switch result {
            case .success(let (data, name)):
                if media {
                    self.onMediaEnd?(nil)
                } else {
                    Log.clipboard.info("Received image, \(data.count, privacy: .public) bytes")
                    self.onImage?(data, name)
                }
            case .failure(let error):
                Log.clipboard.error("\(media ? "Remote media" : "Image", privacy: .public) transfer failed: \(LoggableError.describe(error), privacy: .public)")
                if media { self.onMediaEnd?(String(describing: error)) }
            }
        }
        connections.append(handler)
        handler.start()
    }
}

/// One inbound data socket: responder handshake, then an `ImageDownload`
/// (clipboard image) or a `RemoteMediaDownload` (photo or scan we asked for).
@MainActor
private final class ImageConnection {
    /// For remote media, success means the phone closed after sending at least one file.
    var onFinish: ((Result<(Data, String), Error>) -> Void)?
    var onMedia: ((Data, String) -> Void)?
    var isMedia: Bool { media != nil }
    var isAuthenticated: Bool { stage == 2 }

    private let connection: NWConnection
    private let responder: Handshake.Responder?
    private let claim: (String) -> ImageChannel.Purpose?
    private var reader = FrameReader(maximumFrame: FrameReader.handshakeLimit)
    private var stage = 0  // 0 hello, 1 confirm, 2 data
    private var key = Data()
    private var download: ImageDownload?
    private var media: RemoteMediaDownload?
    private var mediaFiles = 0
    private var finished = false
    private var deadline: Task<Void, Never>?

    init(connection: NWConnection, profile: AccountProfile, claim: @escaping (String) -> ImageChannel.Purpose?) {
        self.connection = connection
        self.responder = try? Handshake.Responder(profile: profile)
        self.claim = claim
    }

    func start() {
        connection.start(queue: .main)
        // Anyone on the LAN can connect: a socket that doesn't authenticate soon gives its place back.
        setDeadline(.seconds(InboundAdmission.handshakeTimeout), Self.notAuthenticated)
        receive()
    }

    private static var notAuthenticated: String { String(localized: "Il dispositivo non si è autenticato in tempo.") }

    /// Gives this socket's place to a newer one.
    func failAuthentication() { fail(GalaxyError.rejected(Self.notAuthenticated)) }

    private func setDeadline(_ duration: Duration, _ reason: String) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.fail(GalaxyError.rejected(reason))
        }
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
                        while !self.finished, let frame = try self.reader.next() { try self.handle(frame) }
                    } catch {
                        self.fail(error)
                        return
                    }
                }
                if let error { self.fail(error); return }
                if complete {
                    // Remote media: the phone closes the channel after its last file.
                    if self.media != nil, self.mediaFiles > 0 {
                        self.finished = true
                        self.deadline?.cancel()
                        self.onFinish?(.success((Data(), "")))
                    } else {
                        self.fail(GalaxyError.rejected(String(localized: "Il telefono ha chiuso il trasferimento.")))
                    }
                    return
                }
                if !self.finished { self.receive() }
            }
        }
    }

    private func handle(_ frame: Data) throws {
        guard let responder else { throw GalaxyError.rejected(String(localized: "Profilo non valido.")) }
        switch stage {
        case 0:
            let reply = try responder.answer(CommandPacket(decoding: frame))
            guard let name = responder.channel, ClipboardData.isValidChannelName(name), let purpose = claim(name) else {
                throw GalaxyError.rejected(String(localized: "Connessione non richiesta."))
            }
            switch purpose {
            case .clipboardImage(let sequence): download = ImageDownload(sequence: sequence)
            case .remoteMedia: media = RemoteMediaDownload()
            }
            send(reply.framed)
            stage = 1
        case 1:
            key = try responder.confirm(CommandPacket(decoding: frame)).sessionKey
            stage = 2
            reader.maximumFrame = ProtoWire.maximumMessage
            if media != nil {
                // The user may still be taking the picture.
                setDeadline(.seconds(600), String(localized: "Foto non arrivata in tempo."))
            } else {
                setDeadline(.seconds(60), String(localized: "Trasferimento dell'immagine scaduto."))
            }
            try perform(download?.start() ?? [])
        default:
            if var media {
                for item in try ClipboardData.decode(frame, key: key, handler: RemoteMedia.handler) {
                    for output in try media.receive(item) {
                        switch output {
                        case .send(let command):
                            send(FrameReader.frame(try ClipboardData.encode(command: command, key: key, handler: RemoteMedia.handler)))
                        case .file(let data, let name):
                            mediaFiles += 1
                            onMedia?(data, name)
                        }
                    }
                }
                self.media = media
                return
            }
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
        return String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
