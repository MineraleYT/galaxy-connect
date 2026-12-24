import Foundation

/// Clipboard data channel (images, large text): a separate TCP socket,
/// account handshake with a channel name, then varint-framed `ProtoData`
/// messages. Field 1: encrypted CommandPacket (handler 2) control frames;
/// field 2: chunks whose field 1 is AES-256-CBC encrypted bytes.
/// Documented by galaxy-continuity-mac (MIT), see NOTICE.md.
public enum ClipboardData {
    public static let imageLimit = 32 * 1024 * 1024
    public static let chunkSize = 512 * 1024

    public enum Item: Equatable, Sendable {
        case command(Command)
        case chunk(Data)
    }

    /// Control commands inside the data channel.
    public enum Op {
        public static let finish: UInt64 = 3
        public static let fileRequest: UInt64 = 5
        public static let uriList: UInt64 = 8
    }

    /// `handler` is the feature the channel serves: clipboard (2) or remote media (10).
    public static func encode(command: Command, key: Data, handler: UInt64 = CommandPacket.Handler.clipboard.rawValue) throws -> Data {
        let packet = CommandPacket(handler: handler, body: try SessionCrypto.cbcEncrypt(command.encoded, key: key))
        return ProtoWire.field(1, bytes: packet.encoded)
    }

    public static func encode(chunk: Data, key: Data) throws -> Data {
        guard chunk.count <= chunkSize else { throw GalaxyError.malformed("Clipboard chunk too large.") }
        return ProtoWire.field(2, bytes: ProtoWire.field(1, bytes: try SessionCrypto.cbcEncrypt(chunk, key: key)))
    }

    public static func decode(_ frame: Data, key: Data, handler: UInt64 = CommandPacket.Handler.clipboard.rawValue) throws -> [Item] {
        let message = try ProtoWire.decode(frame)
        let commands = message.repeatedBytes(1), chunks = message.repeatedBytes(2)
        guard !commands.isEmpty || !chunks.isEmpty, commands.count + chunks.count <= 32 else {
            throw GalaxyError.malformed("Invalid clipboard data frame.")
        }
        var items: [Item] = []
        for bytes in commands {
            let packet = try CommandPacket(decoding: bytes)
            guard packet.handler == handler else { throw GalaxyError.malformed("Unexpected data channel handler.") }
            items.append(.command(try Command(decoding: SessionCrypto.cbcDecrypt(packet.body, key: key))))
        }
        for bytes in chunks {
            let encrypted = try ProtoWire.decode(bytes).bytes(1)
            guard encrypted.count <= chunkSize + 32 else { throw GalaxyError.malformed("Clipboard chunk too large.") }
            items.append(.chunk(try SessionCrypto.cbcDecrypt(encrypted, key: key)))
        }
        return items
    }

    /// 8-byte big-endian length.
    public static func length(_ value: Int) -> Data { withUnsafeBytes(of: UInt64(value).bigEndian) { Data($0) } }

    public static func length(_ data: Data) throws -> Int {
        guard data.count == 8 else { throw GalaxyError.malformed("Invalid clipboard length.") }
        let value = data.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard value > 0, value <= UInt64(imageLimit) else { throw GalaxyError.malformed("Clipboard item larger than 32 MB.") }
        return Int(value)
    }

    public struct URIEntry: Codable, Equatable, Sendable {
        public var relativePath: String
        public var uri: String
        public var size: Int
        public var isFolder: Bool
    }

    /// One local network interface, as Samsung expects it in `ARRAY`.
    public struct Network: Equatable, Sendable {
        public var isWiFi: Bool
        public var ip: String
        public var mask: String
        public var hardwareAddress: String
        public var bssid: String
        public var ssid: String
        /// Advertised network address when it differs from ip & mask (routed-LAN bridge).
        public var subnetOverride: String? = nil

        public init(isWiFi: Bool, ip: String, mask: String, hardwareAddress: String, bssid: String = "", ssid: String = "") {
            self.isWiFi = isWiFi
            self.ip = ip
            self.mask = mask
            self.hardwareAddress = hardwareAddress
            self.bssid = bssid
            self.ssid = ssid
        }

        /// Network address (ip & mask); Samsung matches peers by BSSID, else by this.
        public var subnet: String? {
            if let subnetOverride { return subnetOverride }
            guard let a = IPv4.parse(ip), let m = IPv4.parse(mask) else { return nil }
            return IPv4.format(a & m)
        }

        func json(port: UInt16) -> [String: Any] {
            ["TYPE": isWiFi ? "wlan" : "ethernet", "ID": isWiFi ? bssid : hardwareAddress, "IP": ip, "LPT": Int(port),
             "SSID": isWiFi ? ssid : "", "SUBNET": subnet ?? "", "MASK": mask, "MAC": hardwareAddress, "FRQ": 0]
        }
    }

    /// Handler 100 / command 2 request: "connect to me on this port, channel `name`",
    /// for the feature `handler` (HI): clipboard (2) or remote media (10).
    public static func channelRequest(local: BluetoothAddress, name: String, networks: [Network], port: UInt16,
                                      handler: UInt64 = CommandPacket.Handler.clipboard.rawValue) throws -> Command {
        let object: [String: Any] = ["ID": local.description, "IP": "", "PT": 0, "ARRAY": networks.map { $0.json(port: port) }, "CN": name, "HI": Int(handler)]
        return Command(id: 2, kind: .request, payload: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
    }

    /// A random 4-hex-digit channel name, as Samsung's own client uses.
    public static func channelName() -> String {
        SessionCrypto.randomBytes(2).map { String(format: "%02x", $0) }.joined()
    }

    public static func isValidChannelName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 128 && name.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }
}

enum IPv4 {
    static func parse(_ text: String) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard let byte = UInt8(part), String(byte) == part else { return nil }
            value = value << 8 | UInt32(byte)
        }
        return value
    }

    /// Whether `text` is an address a device on the local network can have:
    /// private (RFC 1918) or shared (100.64/10) ranges only.
    static func isLocalNetwork(_ text: String) -> Bool {
        guard let value = parse(text) else { return false }
        return value >> 24 == 10 || value >> 20 == 0xAC1 || value >> 16 == 0xC0A8 || value >> 22 == 0x191
    }

    static func format(_ value: UInt32) -> String {
        [24, 16, 8, 0].map { String((value >> UInt32($0)) & 0xFF) }.joined(separator: ".")
    }
}

/// Downloads one image the phone copied: ask for the URI list, then the file.
///
///   Mac -> 8/request [seq]            (URI list please)
///   phone -> chunks (JSON [URIEntry]) then 8/response [seq, 0|16]
///   Mac -> 5/request <uri>
///   phone -> 5/response [16] + len, chunks..., 5/response [0] + 0
///   Mac -> 3/request [seq, 1]         (done)
public struct ImageDownload: Sendable {
    public enum Output: Equatable, Sendable {
        case send(Command)
        case finished(Data, name: String)
    }

    let sequence: UInt8
    private var buffer = Data()
    private var readingList = true
    private var expected: Int?
    private var name = "image"
    public private(set) var done = false

    public init(sequence: UInt8) { self.sequence = sequence }

    public func start() -> [Output] {
        [.send(Command(id: ClipboardData.Op.uriList, kind: .request, payload: Data([sequence])))]
    }

    public mutating func receive(_ item: ClipboardData.Item) throws -> [Output] {
        guard !done else { return [] }
        switch item {
        case .chunk(let data):
            let limit = readingList ? 1 << 20 : (expected ?? 0)
            guard data.count <= limit - buffer.count else { throw GalaxyError.malformed("The phone sent more data than announced.") }
            buffer += data
            if !readingList, let expected, buffer.count == expected { return finish() }
            return []

        case .command(let command):
            switch (command.id, command.kind) {
            case (ClipboardData.Op.uriList, Command.Kind.response.rawValue):
                let payload = [UInt8](command.payload)
                guard readingList, payload.count >= 2, payload[0] == sequence, payload[1] == 0 || payload[1] == 16 else {
                    throw GalaxyError.malformed("Invalid file list from the phone.")
                }
                let entries = try JSONDecoder().decode([ClipboardData.URIEntry].self, from: buffer)
                guard entries.count == 1, let entry = entries.first, !entry.isFolder, entry.size > 0,
                      entry.size <= ClipboardData.imageLimit, !entry.uri.isEmpty, entry.uri.utf8.count <= 4096 else {
                    throw GalaxyError.rejected("Il telefono ha copiato qualcosa che non è una singola immagine.")
                }
                buffer = Data()
                readingList = false
                expected = entry.size
                name = RemoteMediaDownload.safeName(entry.relativePath, fallback: "image")
                return [.send(Command(id: ClipboardData.Op.fileRequest, kind: .request, payload: Data(entry.uri.utf8)))]

            case (ClipboardData.Op.fileRequest, Command.Kind.response.rawValue):
                guard !readingList, command.payload.count == 9, let code = command.payload.first else {
                    throw GalaxyError.malformed("Invalid file header from the phone.")
                }
                switch code {
                case 16:
                    guard buffer.isEmpty else { throw GalaxyError.malformed("Duplicate file header.") }
                    expected = try ClipboardData.length(command.payload.dropFirst())
                    return []
                case 0:
                    guard let expected, buffer.count == expected else { throw GalaxyError.malformed("L'immagine è arrivata incompleta.") }
                    return finish()
                default:
                    throw GalaxyError.rejected("Il telefono non ha potuto inviare l'immagine (codice \(code)).")
                }

            default:
                return []
            }
        }
    }

    private mutating func finish() -> [Output] {
        guard let expected, buffer.count == expected else { return [] }
        done = true
        return [.send(Command(id: ClipboardData.Op.finish, kind: .request, payload: Data([sequence, 1]))),
                .finished(buffer, name: name)]
    }
}

/// Bonjour `_mcfds._tcp` record that makes this Mac visible to account devices
/// on the LAN, the way Galaxy Books announce themselves: the instance name is a
/// random 12-byte nonce in hex, `DEVICE_ID` is our Bluetooth address sealed
/// with the account key (AES-GCM) under that nonce. Documented by galaxy-continuity-mac (MIT).
public enum LANRecord {
    public static let serviceType = "_mcfds._tcp"

    public static func make(profile: AccountProfile, nonce: Data = SessionCrypto.randomBytes(12)) throws -> (name: String, deviceID: String) {
        let sealed = try SessionCrypto.gcmSeal(profile.localAddress.data, key: profile.accountKey, nonce: nonce)
        let hex: (Data) -> String = { $0.map { String(format: "%02X", $0) }.joined() }
        return (hex(nonce), hex(sealed))
    }

    /// Decrypts a peer's record; nil if it is not a device of this account.
    public static func open(name: String, deviceID: String, profile: AccountProfile) -> BluetoothAddress? {
        guard let nonce = try? SignInCrypto.hexBytes(name), nonce.count == 12,
              let sealed = try? SignInCrypto.hexBytes(deviceID),
              let plain = try? SessionCrypto.gcmOpen(Data(sealed), key: profile.accountKey, nonce: Data(nonce)) else { return nil }
        return try? BluetoothAddress(bytes: [UInt8](plain))
    }
}
