import AppKit
import NetFS
import GalaxyCore

/// TCP socket to a phone SDK feature (Storage Share, Multi Control) after the
/// command channel set it up: SDK 3/4/5 handshake, then type-11 data packets.
///
/// Which command key the phone derives the app key from (Bluetooth or Wi-Fi
/// link) is not certain, so every candidate key is tried on its first packet.
@MainActor
final class FeatureConnection {
    var onReady: (() -> Void)? { didSet { if channel != nil { onReady?() } } }
    var onData: ((Data) -> Void)? { didSet { flush() } }
    /// Type-10 streaming commands (Camera Share); dropped when nil.
    var onStreamCommand: ((Data) -> Void)?
    var onClose: ((String) -> Void)?
    /// Whether the feature handshake has completed.
    var isAuthenticated: Bool { channel != nil }

    private let socket: FramedSocket
    private let keys: [Data]
    private let inbound: Bool
    private var connector: FeatureProtocol.Handshake?
    private var acceptor: FeatureProtocol.AcceptorHandshake?
    private var key: Data?
    private var channel: FeatureProtocol.Channel?
    private var pending: [Data] = []
    private var closed = false

    /// Outbound: we connect to the endpoint the phone returned.
    init(ip: String, port: UInt16, keys: [Data]) {
        socket = FramedSocket(host: ip, port: port)
        self.keys = keys
        inbound = false
    }

    /// Inbound: the phone connected to our SDK listener.
    init(socket: FramedSocket, keys: [Data]) {
        self.socket = socket
        self.keys = keys
        inbound = true
    }

    func start() {
        socket.onFrame = { [weak self] frame in MainActor.assumeIsolated { self?.handle(frame) } }
        socket.onClose = { [weak self] reason in MainActor.assumeIsolated { self?.finish(reason) } }
        socket.start { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.inbound, let first = self.keys.first else { return }
                // As acceptor we speak first, with the most likely key.
                let acceptor = FeatureProtocol.AcceptorHandshake(appKey: first)
                self.acceptor = acceptor
                self.key = first
                if let hello = try? acceptor.hello() { self.socket.send(hello.encoded) }
            }
        }
    }

    func send(_ data: Data, type: UInt64 = FeatureProtocol.dataType) {
        guard var channel else { return }
        if let packet = try? channel.seal(data, type: type) {
            self.channel = channel
            socket.send(packet.encoded)
        }
    }

    func close() { socket.close("Chiuso.") }

    private func handle(_ frame: Data) {
        do {
            let packet = try CommandPacket(decoding: frame)
            if let channel {
                let data = try channel.open(packet)
                if packet.handler == FeatureProtocol.streamCommandType {
                    onStreamCommand?(data)
                } else {
                    pending.append(data)
                    flush()
                }
            } else if packet.handler == 3 {
                // Connector: find the key the phone used.
                for candidate in keys {
                    let handshake = FeatureProtocol.Handshake(appKey: candidate)
                    if let ack = try? handshake.answer(packet) {
                        connector = handshake
                        key = candidate
                        Log.link.info("Feature hello decrypted with key #\(self.keys.firstIndex(of: candidate) ?? -1, privacy: .public)")
                        socket.send(ack.encoded)
                        return
                    }
                }
                throw GalaxyError.rejected(String(localized: "Nessuna chiave valida per la funzione."))
            } else if packet.handler == 5, var connector, let key {
                try connector.finish(packet)
                self.connector = connector
                guard let iv = connector.iv else { throw GalaxyError.rejected(String(localized: "Handshake incompleto.")) }
                ready(key: key, iv: iv)
            } else if packet.handler == 4, var acceptor, let key {
                let fin = try acceptor.finish(packet)
                self.acceptor = acceptor
                socket.send(fin.encoded)
                guard let iv = acceptor.iv else { throw GalaxyError.rejected(String(localized: "Handshake incompleto.")) }
                ready(key: key, iv: iv)
            }
        } catch {
            Log.link.error("Feature channel: \(LoggableError.describe(error), privacy: .public)")
            socket.close(String(describing: error))
        }
    }

    private func ready(key: Data, iv: Data) {
        channel = FeatureProtocol.Channel(key: key, iv: iv)
        socket.authenticated()
        Log.link.info("Feature channel authenticated (\(self.inbound ? "inbound" : "outbound", privacy: .public))")
        onReady?()
    }

    private func flush() {
        guard let onData else { return }
        let items = pending
        pending = []
        items.forEach(onData)
    }

    private func finish(_ reason: String) {
        guard !closed else { return }
        closed = true
        onClose?(reason)
    }
}

/// Mounts the phone's storage in Finder through its SMB server.
@MainActor
final class StorageShareController {
    enum State: Equatable {
        case idle
        case connecting(String)
        /// `busy`: ejecting it failed because of files still open. The volume is still there and still usable.
        case mounted(URL, busy: Bool = false)
        case failed(String)
    }

    var onState: ((State) -> Void)?
    private(set) var state: State = .idle { didSet { onState?(state) } }

    private var connection: FeatureConnection?
    private var session: StorageShareSession?
    private var keepAlive: Timer?
    private var user: String?
    /// Bumped by every `connect` and teardown: a start or a mount that ends
    /// after the user cancelled is dropped.
    private var attempt = 0
    /// Unmounts without forcing: 0, or the error.
    private let unmountVolume: (URL) -> Int32

    init(state: State = .idle, unmountVolume: @escaping (URL) -> Int32 = { unmount($0.path, 0) == 0 ? 0 : errno }) {
        self.state = state
        self.unmountVolume = unmountVolume
    }

    func connect(using phone: PhoneConnection) {
        // A failed attempt leaves the old feature connection open so its SMB
        // session can be cleaned up; start over instead of silently refusing
        // the retry the user just asked for.
        if case .failed = state { disconnect() }
        guard connection == nil else { return }
        state = .connecting(String(localized: "Chiedo al telefono di condividere i file…"))
        attempt += 1
        let current = attempt
        Task { [self] in
            do {
                let (ip, port, keys) = try await phone.startFeature(appID: StorageShareSession.appID)
                guard attempt == current else {
                    Log.link.info("Files: start answered after it was cancelled, dropped")
                    return
                }
                let connection = FeatureConnection(ip: ip, port: port, keys: keys)
                self.session = StorageShareSession(clientName: String(localized: "Galaxy Connect per Mac"), phoneIP: ip)
                connection.onReady = { [weak self, weak connection] in
                    guard let self, self.owns(connection) else { return }
                    self.send(StorageShareSession.start)
                    self.keepAlive?.invalidate()
                    self.keepAlive = .repeatingInMenus(every: 10) { [weak self] in self?.send(StorageShareSession.keepAlive) }
                }
                connection.onData = { [weak self, weak connection] data in
                    guard let self, self.owns(connection) else { return }
                    do {
                        guard var current = self.session else { return }
                        let outputs = try current.receive(data)
                        self.session = current
                        self.perform(outputs)
                    } catch {
                        Log.link.error("Files: \(LoggableError.describe(error), privacy: .public)")
                        if case .mounted = self.state { return }
                        self.state = .failed(String(describing: error))
                    }
                }
                connection.onClose = { [weak self, weak connection] reason in
                    guard let self, self.owns(connection) else { return }
                    self.connection = nil
                    self.keepAlive?.invalidate()
                    if case .mounted = self.state { return }
                    self.state = .failed(reason)
                }
                self.connection = connection
                connection.start()
            } catch {
                guard attempt == current else { return }
                state = .failed(String(describing: error))
            }
        }
    }

    /// Whether `connection` is still the controller's, not one replaced or closed since.
    private func owns(_ connection: FeatureConnection?) -> Bool {
        connection != nil && connection === self.connection
    }

    /// Ejects the volume, on the user's or the phone's request. With files still open it stays mounted and the
    /// session goes on, so those files stay usable; once they are closed, calling it again ejects the volume.
    func disconnect() {
        if case .mounted(let url, _) = state, !eject(url) {
            state = .mounted(url, busy: true)
            return
        }
        tearDown(deletingCredentials: true)
    }

    /// Ends the session for good (sign-out, device removed from the account), never forcing:
    /// with files still open the volume stays mounted and the phone keeps its SMB credentials,
    /// so those files stay usable until they are closed and the volume is ejected in Finder.
    /// Returns false when the volume was left mounted.
    @discardableResult
    func end() -> Bool {
        if case .mounted(let url, _) = state, !eject(url) {
            tearDown(deletingCredentials: false)
            return false
        }
        tearDown(deletingCredentials: true)
        return true
    }

    /// Returns false when the volume is still mounted.
    private func eject(_ url: URL) -> Bool {
        let code = unmountVolume(url)
        // EINVAL and ENOENT: nothing is mounted there any more, it was already ejected in Finder.
        if [0, EINVAL, ENOENT].contains(code) { return true }
        Log.link.notice("Files: volume busy, left mounted (errno \(code, privacy: .public))")
        return false
    }

    private func tearDown(deletingCredentials: Bool) {
        attempt += 1
        if deletingCredentials, let user { send("smbDeleteCredentialsReq#" + user) }
        keepAlive?.invalidate()
        keepAlive = nil
        connection?.close()
        connection = nil
        session = nil
        user = nil
        state = .idle
    }

    private func send(_ text: String) { connection?.send(Data(text.utf8)) }

    func perform(_ outputs: [StorageShareSession.Output]) {
        for output in outputs {
            switch output {
            case .send(let text):
                send(text)
            case .status(let text):
                // The phone can still report on its server while the volume is mounted, as after a refused eject.
                if case .mounted = state { break }
                state = .connecting(text)
            case .retryStatusLater:
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    self?.send(StorageShareSession.start)
                }
            case .unmountRequested:
                disconnect()
            case .mount(let ip, let share, let user, let password):
                self.user = user
                state = .connecting(String(localized: "Monto i file del telefono nel Finder…"))
                let current = attempt
                Task {
                    do {
                        let url = try await Task.detached { try SMBMount.mount(ip: ip, share: share, user: user, password: password) }.value
                        guard attempt == current else {
                            // Cancelled while mounting: take the volume back down.
                            Log.link.info("Files: mount finished after it was cancelled, unmounting")
                            unmount(url.path, 0)
                            return
                        }
                        state = .mounted(url)
                        perform(session?.mountFinished(success: true) ?? [])
                        NSWorkspace.shared.open(url)
                    } catch {
                        guard attempt == current else { return }
                        perform(session?.mountFinished(success: false) ?? [])
                        state = .failed(String(describing: error))
                    }
                }
            }
        }
    }
}

/// NetFS mount at /Volumes. Samsung's SMB server is picky about the dialect:
/// older phones close the socket when SMB 3 is offered, while newer ones reject
/// SMB 2. Each attempt writes a host-scoped `protocol_vers_map` to
/// ~/Library/Preferences/nsmb.conf for the duration of the mount call, then
/// restores the original file. The last attempt leaves the choice to macOS.
enum SMBMount {
    static var preferences: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences/nsmb.conf") }
    static let journalKey = "storage.nsmbJournal"

    enum Compatibility: CaseIterable {
        case smb2
        case smb3
        case automatic

        var protocolMap: String? {
            switch self {
            case .smb2: "2"
            case .smb3: "4"
            case .automatic: nil
            }
        }

        var name: String {
            switch self {
            case .smb2: "SMB 2"
            case .smb3: "SMB 3"
            case .automatic: "automatico"
            }
        }
    }

    struct Failure: Error, CustomStringConvertible {
        let code: Int32

        /// Negotiation errors worth retrying with another dialect. Permission
        /// and path errors are not: the next attempt would fail the same way.
        var worthAnotherProtocol: Bool {
            [ECONNABORTED, EAGAIN, ECONNRESET, ENOTCONN, ETIMEDOUT, ECONNREFUSED].contains(code)
        }

        var description: String {
            code == ENOTCONN
                ? String(localized: "Il telefono ha chiuso la connessione SMB durante il montaggio. Scollega e riprova.")
                : String(localized: "macOS non è riuscito a montare i file del telefono (\(code)).")
        }
    }

    static func mount(ip: String, share: String, user: String, password: String) throws -> URL {
        var last: Failure?
        for compatibility in Compatibility.allCases {
            do {
                Log.storage.info("Storage mount: provo \(compatibility.name, privacy: .public)")
                return try mount(ip: ip, share: share, user: user, password: password, compatibility: compatibility)
            } catch let failure as Failure {
                last = failure
                Log.storage.error("Storage mount: \(compatibility.name, privacy: .public) fallito (\(failure.code, privacy: .public))")
                guard failure.worthAnotherProtocol else { throw failure }
            }
        }
        throw last ?? Failure(code: EIO)
    }

    private static func mount(ip: String, share: String, user: String, password: String,
                              compatibility: Compatibility) throws -> URL {
        let lease = try Lease(host: ip, protocolMap: compatibility.protocolMap)
        defer { lease.restore() }
        var components = URLComponents()
        components.scheme = "smb"
        components.host = ip
        components.path = "/" + share
        guard let url = components.url else { throw GalaxyError.rejected(String(localized: "Indirizzo SMB non valido.")) }
        var points: Unmanaged<CFArray>?
        let options = NSMutableDictionary(dictionary: [kNAUIOptionKey: kNAUIOptionNoUI, kNetFSForceNewSessionKey: true])
        let result = NetFSMountURLSync(url as CFURL, nil, user as CFString, password as CFString, options, nil, &points)
        let mounts = points?.takeRetainedValue() as? [String]
        guard result == 0, let path = mounts?.first else { throw Failure(code: result) }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Restores nsmb.conf if a previous run was interrupted mid-mount.
    static func recover() {
        guard let saved = UserDefaults.standard.dictionary(forKey: journalKey),
              let block = saved["block"] as? String else { return }
        let original = saved["original"] as? Data
        if let current = try? String(contentsOf: preferences, encoding: .utf8), current.contains(block) {
            if let original {
                try? original.write(to: preferences, options: .atomic)
            } else {
                let rest = current.replacingOccurrences(of: block, with: "")
                if rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    try? FileManager.default.removeItem(at: preferences)
                } else {
                    try? rest.write(to: preferences, atomically: true, encoding: .utf8)
                }
            }
        }
        UserDefaults.standard.removeObject(forKey: journalKey)
    }

    struct Lease {
        let block: String
        let original: Data?

        init(host: String, protocolMap: String?) throws {
            SMBMount.recover()
            original = try? Data(contentsOf: SMBMount.preferences)
            let alreadyConfigured = original.flatMap { String(data: $0, encoding: .utf8) }
                .map { $0.components(separatedBy: .newlines).contains(where: { $0.trimmingCharacters(in: .whitespaces) == "[\(host)]" }) }
                ?? false
            guard let protocolMap, !alreadyConfigured else {
                block = ""   // automatic, or the user already configured this host
                return
            }
            block = "\n# BEGIN Galaxy Connect\n[\(host)]\nprotocol_vers_map=\(protocolMap)\n# END Galaxy Connect\n"
            var journal: [String: Any] = ["block": block]
            if let original { journal["original"] = original }
            UserDefaults.standard.set(journal, forKey: SMBMount.journalKey)
            let text = (original.flatMap { String(data: $0, encoding: .utf8) } ?? "") + block
            try text.write(to: SMBMount.preferences, atomically: true, encoding: .utf8)
        }

        func restore() {
            guard !block.isEmpty else { return }
            SMBMount.recover()
        }
    }
}
