import Foundation
import GalaxyCore

/// Receives images the phone copied. We listen on a TCP port, ask the phone (over Bluetooth)
/// to connect to it with a one-time channel name, and authenticate the socket with the account
/// key before any data flows. The Linux counterpart of the Mac's ImageChannel. Main queue only.
final class ImageReceiver {
    var onImage: ((Data, String) -> Void)?

    private let profile: AccountProfile
    private var port: UInt16?
    private var pending: [String: (sequence: UInt8, expires: Date)] = [:]
    private var connections: [ObjectIdentifier: ImageConnection] = [:]

    init(profile: AccountProfile) { self.profile = profile }

    /// The listening port, opened on first use.
    func listen() throws -> UInt16 {
        if let port { return port }
        let port = try SocketLink.listen { [weak self] link in self?.accept(link) }
        self.port = port
        return port
    }

    /// Registers a channel name for `sequence`; the phone has 20 s to connect.
    func expect(name: String, sequence: UInt8) {
        pending = pending.filter { $0.value.expires > Date() }
        pending[name] = (sequence, Date() + 20)
    }

    private func accept(_ link: SocketLink) {
        pending = pending.filter { $0.value.expires > Date() }
        // Anyone on the LAN can connect: only while we wait for the phone, and two at a time.
        guard connections.count < 2, !pending.isEmpty else { link.close(); return }
        let connection = ImageConnection(link: link, profile: profile) { [weak self] name in
            guard let entry = self?.pending.removeValue(forKey: name), entry.expires > Date() else { return nil }
            return entry.sequence
        }
        let id = ObjectIdentifier(connection)
        connection.onFinish = { [weak self] result in
            self?.connections[id] = nil
            switch result {
            case .success(let (data, name)): self?.onImage?(data, name)
            case .failure(let error): log("Immagine non ricevuta: \(error)")
            }
        }
        connections[id] = connection
        connection.start()
    }
}

/// One inbound data socket: responder handshake, then an `ImageDownload`.
private final class ImageConnection {
    var onFinish: ((Result<(Data, String), Error>) -> Void)?

    private let link: SocketLink
    private let responder: Handshake.Responder?
    private let claim: (String) -> UInt8?
    private var reader = FrameReader(maximumFrame: FrameReader.handshakeLimit)
    private var key: Data?
    private var download: ImageDownload?
    private var finished = false
    private var deadline: DispatchWorkItem?

    init(link: SocketLink, profile: AccountProfile, claim: @escaping (String) -> UInt8?) {
        self.link = link
        self.responder = try? Handshake.Responder(profile: profile)
        self.claim = claim
    }

    func start() {
        // A socket that doesn't authenticate soon gives its place back.
        setDeadline(InboundAdmission.handshakeTimeout, "Il dispositivo non si è autenticato in tempo.")
        link.start(
            onData: { data in DispatchQueue.main.async { self.received(data) } },
            onClose: { reason in DispatchQueue.main.async { self.fail(GalaxyError.rejected(reason)) } }
        )
    }

    private func setDeadline(_ seconds: TimeInterval, _ reason: String) {
        deadline?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.fail(GalaxyError.rejected(reason)) }
        deadline = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func received(_ data: Data) {
        guard !finished else { return }
        reader.append(data)
        do {
            while let frame = try reader.next() { try handle(frame) }
        } catch {
            fail(error)
        }
    }

    private func handle(_ frame: Data) throws {
        guard let responder else { throw GalaxyError.rejected("Profilo non valido.") }
        if download == nil {
            let reply = try responder.answer(CommandPacket(decoding: frame))
            guard let name = responder.channel, ClipboardData.isValidChannelName(name), let sequence = claim(name) else {
                throw GalaxyError.rejected("Connessione non richiesta.")
            }
            download = ImageDownload(sequence: sequence)
            write(reply.framed)
        } else if key == nil {
            key = try responder.confirm(CommandPacket(decoding: frame)).sessionKey
            reader.maximumFrame = ProtoWire.maximumMessage
            setDeadline(60, "Trasferimento dell'immagine scaduto.")
            try perform(download?.start() ?? [])
        } else if let key {
            for item in try ClipboardData.decode(frame, key: key) {
                guard var download, !finished else { return }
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
                write(FrameReader.frame(try ClipboardData.encode(command: command, key: key ?? Data())))
            case .finished(let data, let name):
                finished = true
                deadline?.cancel()
                onFinish?(.success((data, name)))
                // Let the final "done" command leave before closing.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.link.close() }
            }
        }
    }

    private func write(_ data: Data) {
        if !link.send(data) { fail(GalaxyError.rejected("Invio TCP non riuscito.")) }
    }

    private func fail(_ error: Error) {
        guard !finished else { return }
        finished = true
        deadline?.cancel()
        link.close()
        onFinish?(.failure(error))
    }
}

enum LocalNetworks {
    /// IPv4 addresses of physical interfaces (not loopback, bridges or containers), in the shape Samsung expects.
    static func current() -> [ClipboardData.Network] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var result: [ClipboardData.Network] = []
        var cursor = head
        while let entry = cursor?.pointee {
            defer { cursor = entry.ifa_next }
            let name = String(cString: entry.ifa_name)
            let sys = "/sys/class/net/" + name
            guard entry.ifa_flags & UInt32(IFF_UP) != 0, FileManager.default.fileExists(atPath: sys + "/device"),
                  let address = entry.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET), let mask = entry.ifa_netmask else { continue }
            let hardware = (try? String(contentsOfFile: sys + "/address", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let isWiFi = FileManager.default.fileExists(atPath: sys + "/wireless")
            let access = isWiFi ? accessPoint(name) : nil
            result.append(ClipboardData.Network(isWiFi: isWiFi, ip: numeric(address), mask: numeric(mask), hardwareAddress: hardware,
                                                bssid: access?.bssid ?? "", ssid: access?.ssid ?? ""))
        }
        return result
    }

    /// The access point `interface` is on, from NetworkManager; nil without it.
    private static func accessPoint(_ interface: String) -> (bssid: String, ssid: String)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["nmcli", "-t", "-f", "IN-USE,BSSID,SSID", "device", "wifi", "list", "ifname", interface, "--rescan", "no"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        // "*:AA\:BB\:...:SSID": colons inside values are escaped.
        guard let line = String(decoding: data, as: UTF8.self).split(separator: "\n").first(where: { $0.hasPrefix("*:") }) else { return nil }
        var fields: [String] = [""]
        var escaped = false
        for character in line {
            if escaped { fields[fields.count - 1].append(character); escaped = false }
            else if character == "\\" { escaped = true }
            else if character == ":" { fields.append("") }
            else { fields[fields.count - 1].append(character) }
        }
        guard fields.count >= 3 else { return nil }
        return (fields[1].lowercased(), fields[2...].joined(separator: ":"))
    }

    private static func numeric(_ address: UnsafeMutablePointer<sockaddr>) -> String {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        getnameinfo(address, socklen_t(MemoryLayout<sockaddr_in>.size), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
        return String(cString: host)
    }
}
