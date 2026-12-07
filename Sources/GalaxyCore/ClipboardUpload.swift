import Foundation
import CZlib

/// Samsung Keyboard receives a remote image as a stored ZIP holding the image
/// and a `clip` entry: a Java-serialized `SemImageClipData` whose path names
/// that file. The serialized object is the one captured from a phone's own
/// image copy by galaxy-continuity-mac (MIT); only timestamp and path change.
public enum KeyboardClip {
    static let objectPrefix = Data(base64Encoded: "rO0ABXNyADtjb20uc2Ftc3VuZy5hbmRyb2lkLmNvbnRlbnQuY2xpcGJvYXJkLmRhdGEuU2VtSW1hZ2VDbGlwRGF0YQAAAAAAAAABAgAFWgATbUluaXRCYXNlVmFsdWVDaGVja0wAEW1Db250ZW50VXJpU3RyaW5ndAASTGphdmEvbGFuZy9TdHJpbmc7TAAObUV4dHJhRGF0YVBhdGhxAH4AAUwACm1JbWFnZVBhdGhxAH4AAUwADm1Jbml0QmFzZVZhbHVlcQB+AAF4cgA2Y29tLnNhbXN1bmcuYW5kcm9pZC5jb250ZW50LmNsaXBib2FyZC5kYXRhLlNlbUNsaXBEYXRhAAAAAAAAAAECAA1KAAptQ2FsbGVyVWlkWgAJbUlzUENDbGlwWgAMbUlzUHJvdGVjdGVkWgANbUlzUmVtb3RlQ2xpcEkADG1SZW1vdGVTdGF0ZUoACm1UaW1lc3RhbXBJAAVtVHlwZUwAB21DbGlwSWRxAH4AAUwACG1LZXlMaXN0dAAVTGphdmEvdXRpbC9BcnJheUxpc3Q7TAAGbUxhYmVsdAAYTGphdmEvbGFuZy9DaGFyU2VxdWVuY2U7TAAKbU1pbWVUeXBlc3EAfgADTAAIbU9iakxpc3RxAH4AA0wADW1SZW1vdGVDbGlwSWRxAH4AAXhwAAAAAAAAJ9MAAQAAAAAAAAABoWQT408AAAACdAARMTcxNDU0NTM1NDYyNzQwNzFwdAAAcHBwAHEAfgAHcQB+AAc=")!
    static let timestampOffset = 0x20A
    /// TC_REFERENCE back to the path string, reused as mInitBaseValue.
    static let objectSuffix = Data([0x71, 0x00, 0x7E, 0x00, 0x08])

    public static let allowedNames: Set<String> = ["image.png", "image.jpg", "image.heic"]

    static func clipObject(fileName: String, date: Date) -> Data {
        var object = objectPrefix
        let millis = UInt64(max(0, date.timeIntervalSince1970 * 1000))
        object.replaceSubrange(timestampOffset..<timestampOffset + 8, with: withUnsafeBytes(of: millis.bigEndian) { Data($0) })
        let path = Data(("/data/user/0/com.samsung.android.honeyboard/clipboard/remote_send/" + fileName).utf8)
        object += Data([0x74]) + withUnsafeBytes(of: UInt16(path.count).bigEndian) { Data($0) } + path + objectSuffix
        return object
    }

    public static func archive(image: Data, fileName: String, date: Date = Date()) -> Data {
        zip([(fileName, image), ("clip", clipObject(fileName: fileName, date: date))])
    }

    /// Minimal stored (uncompressed) ZIP, readable by Android's ZipInputStream.
    static func zip(_ entries: [(String, Data)]) -> Data {
        func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
        func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * UInt32($0))) & 0xFF) } }
        var body: [UInt8] = [], directory: [UInt8] = []
        for (name, data) in entries {
            let nameBytes = Array(name.utf8)
            let bytes = [UInt8](data)
            let crc = UInt32(bytes.withUnsafeBufferPointer { crc32(0, $0.baseAddress, uInt($0.count)) })
            // version 20, flags 0, method 0 (stored), time 0, date 0x21 (1980-01-01)
            let common = le16(20) + le16(0) + le16(0) + le16(0) + le16(0x21) + le32(crc)
                + le32(UInt32(bytes.count)) + le32(UInt32(bytes.count)) + le16(nameBytes.count) + le16(0)
            directory += le32(0x0201_4B50) + le16(20) + common + le16(0) + le16(0) + le16(0) + le32(0) + le32(UInt32(body.count)) + nameBytes
            body += le32(0x0403_4B50) + common + nameBytes + bytes
        }
        let footer = le32(0x0605_4B50) + le16(0) + le16(0) + le16(entries.count) + le16(entries.count)
            + le32(UInt32(directory.count)) + le32(UInt32(body.count)) + le16(0)
        return Data(body + directory + footer)
    }
}

/// Requests and endpoints for Wi-Fi sockets the phone offers or asks for.
public enum WifiOffer {
    public struct Endpoint: Equatable, Sendable {
        public let ip: String
        public let port: UInt16
        public let subnet: String?
        public var mask: String? = nil
        /// BSSID for Wi-Fi entries.
        public var id: String? = nil
        public var ssid: String? = nil

        public init(ip: String, port: UInt16, subnet: String?, mask: String? = nil, id: String? = nil, ssid: String? = nil) {
            self.ip = ip
            self.port = port
            self.subnet = subnet
            self.mask = mask
            self.id = id
            self.ssid = ssid
        }
    }

    /// Parses `{"CN": ..., "ARRAY": [{"IP", "LPT", "SUBNET", ...}]}` from the phone.
    public static func parse(_ payload: Data) -> (channel: String?, endpoints: [Endpoint])? {
        guard let object = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else { return nil }
        var channel: String?
        if let text = object["CN"] as? String, !text.isEmpty {
            guard ClipboardData.isValidChannelName(text) else { return nil }
            channel = text
        }
        let endpoints = (object["ARRAY"] as? [[String: Any]] ?? []).compactMap { entry -> Endpoint? in
            guard let ip = entry["IP"] as? String, let address = IPv4.parse(ip),
                  address >> 24 != 0, address >> 24 != 127, address >> 16 != 0xA9FE, address >> 28 < 14,
                  let raw = entry["LPT"] as? Int, let port = UInt16(exactly: raw), port > 0 else { return nil }
            return Endpoint(ip: ip, port: port, subnet: entry["SUBNET"] as? String, mask: entry["MASK"] as? String,
                            id: entry["ID"] as? String, ssid: entry["SSID"] as? String)
        }
        return (channel, endpoints)
    }

    /// Picks the phone endpoint on one of our directly attached subnets.
    /// With `allowRouted`, falls back to a private address reachable through a router.
    public static func choose(_ endpoints: [Endpoint], local: [ClipboardData.Network], allowRouted: Bool) -> Endpoint? {
        for endpoint in endpoints {
            guard let remote = IPv4.parse(endpoint.ip) else { continue }
            let direct = local.contains { network in
                guard let address = IPv4.parse(network.ip), let mask = IPv4.parse(network.mask), mask != 0 else { return false }
                return address != remote && address & mask == remote & mask
            }
            if direct { return endpoint }
        }
        guard allowRouted else { return nil }
        return endpoints.first { endpoint in
            guard let a = IPv4.parse(endpoint.ip) else { return false }
            return a >> 24 == 10 || a >> 20 == 0xAC1 || a >> 16 == 0xC0A8   // 10/8, 172.16/12, 192.168/16
        }
    }

    /// Experiment for routed LANs: the phone only talks to "same network" peers,
    /// judged by BSSID or subnet. When none of our networks matches the phone's,
    /// add an entry that carries the phone's network identity but our real,
    /// routable address. Authentication is unchanged (account key handshake).
    public static func networks(local: [ClipboardData.Network], phone: ClipboardData.Network?) -> [ClipboardData.Network] {
        guard let phone, let phoneSubnet = phone.subnet, let primary = local.first else { return local }
        if local.contains(where: { $0.subnet == phoneSubnet }) { return local }
        var bridge = phone
        bridge.ip = primary.ip
        bridge.hardwareAddress = primary.hardwareAddress
        bridge.subnetOverride = phoneSubnet
        return [bridge] + local
    }

    public static func reply(channel: String?, accepted: Bool) -> Data {
        let object: [String: Any] = ["RC": accepted ? 1 : 2, "CN": channel ?? NSNull()]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }
}

/// App id 102 ("clipboard core") session request over handler 6.
public enum ClipboardFeature {
    public static let appID: UInt8 = 102

    public static func request(local: BluetoothAddress, networks: [ClipboardData.Network], commandPort: UInt16) throws -> Command {
        let object: [String: Any] = ["ID": local.description, "IP": "", "PT": 0, "SKCF": false,
                                     "ARRAY": networks.map { $0.json(port: commandPort) }, "NET_ARRAY": [Any]()]
        let json = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return Command(id: 1, kind: .request, payload: Data([appID, 12, 30, 21]) + json)
    }

    /// The phone asking us to open the clipboard core session (handler 6, command 1, request).
    public static func isPhoneRequest(_ command: Command) -> Bool {
        command.id == 1 && command.kind == Command.Kind.request.rawValue && command.payload.first == appID
    }

    /// Accepts the phone's request: our networks, with the command port it should connect to.
    public static func accept(local: BluetoothAddress, networks: [ClipboardData.Network], commandPort: UInt16) throws -> Command {
        let object: [String: Any] = ["ID": local.description, "IP": "", "PT": 0, "ARRAY": networks.map { $0.json(port: commandPort) }]
        return Command(id: 1, kind: .response, payload: Data([appID, 12, 1]) + (try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])))
    }

    /// nil when this is not a reply for app 102; otherwise whether the phone accepted.
    public static func accepted(_ command: Command) -> Bool? {
        let bytes = [UInt8](command.payload)
        guard command.id == 1, command.kind == Command.Kind.response.rawValue, bytes.count >= 3, bytes[0] == appID, bytes[1] == 12 else { return nil }
        return bytes[2] == 1
    }
}

/// Streams an image archive to the phone over a data channel and waits for
/// its "done" (3 / request / [seq, 1]).
public struct ImageUpload: Sendable {
    public enum Output: Equatable, Sendable {
        case send(ClipboardData.Item)
        case finished
    }

    let sequence: UInt8
    let data: Data
    public private(set) var done = false

    public init(sequence: UInt8, data: Data) {
        self.sequence = sequence
        self.data = data
    }

    public func start() -> [Output] {
        stride(from: 0, to: data.count, by: ClipboardData.chunkSize).map {
            .send(.chunk(data.subdata(in: $0..<min($0 + ClipboardData.chunkSize, data.count))))
        }
    }

    public mutating func receive(_ item: ClipboardData.Item) throws -> [Output] {
        guard !done, case .command(let command) = item, command.id == ClipboardData.Op.finish,
              command.kind == Command.Kind.request.rawValue else { return [] }
        guard command.payload == Data([sequence, 1]) else { throw GalaxyError.rejected("Il telefono non ha confermato l'immagine.") }
        done = true
        return [.send(.command(Command(id: ClipboardData.Op.finish, kind: .response, payload: Data([sequence])))), .finished]
    }
}
