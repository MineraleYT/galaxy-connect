import Foundation

/// A Bluetooth device address, stored as 6 raw bytes.
public struct BluetoothAddress: Hashable, Codable, Sendable, CustomStringConvertible {
    public let bytes: [UInt8]

    public init(bytes: [UInt8]) throws {
        guard bytes.count == 6 else { throw GalaxyError.malformed("A Bluetooth address has 6 bytes.") }
        self.bytes = bytes
    }

    /// Accepts "AA:BB:CC:DD:EE:FF", "AA-BB-..." or "AABBCCDDEEFF".
    public init(_ text: String) throws {
        let hex = text.filter { $0 != ":" && $0 != "-" }
        guard hex.count == 12, hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw GalaxyError.malformed("Invalid Bluetooth address.")
        }
        var out: [UInt8] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            out.append(UInt8(hex[i..<j], radix: 16)!)
            i = j
        }
        bytes = out
    }

    public var data: Data { Data(bytes) }
    public var description: String { bytes.map { String(format: "%02X", $0) }.joined(separator: ":") }

    public init(from decoder: Decoder) throws { try self.init(try decoder.singleValueContainer().decode(String.self)) }
    public func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(description) }
}

/// Everything this Mac needs to talk to the user's Galaxy devices: the shared
/// account key, this Mac's registered identity and the account's device list.
public struct AccountProfile: Codable, Equatable, Sendable {
    public struct Peer: Codable, Equatable, Hashable, Sendable {
        public var address: BluetoothAddress
        public var name: String
        public var deviceType: String?
        public var model: String?

        public init(address: BluetoothAddress, name: String, deviceType: String? = nil, model: String? = nil) {
            self.address = address
            self.name = name
            self.deviceType = deviceType
            self.model = model
        }
    }

    public static let currentFormat = "galaxy-connect-profile-v1"

    public var format: String
    public var accountKey: Data
    public var accountFingerprint: Data?
    public var localAddress: BluetoothAddress
    public var peers: [Peer]
    public var revision: UInt64
    /// Milliseconds since 1970.
    public var expiresAt: Int64

    public init(accountKey: Data, accountFingerprint: Data? = nil, localAddress: BluetoothAddress,
                peers: [Peer], revision: UInt64 = 1, expiresAt: Int64) {
        self.format = Self.currentFormat
        self.accountKey = accountKey
        self.accountFingerprint = accountFingerprint
        self.localAddress = localAddress
        self.peers = peers
        self.revision = revision
        self.expiresAt = expiresAt
    }

    public func validate(now: Date = Date()) throws {
        guard format == Self.currentFormat else { throw GalaxyError.rejected("This connection was saved by an unsupported version.") }
        guard accountKey.count == 32 else { throw GalaxyError.rejected("The account key is invalid. Sign in again.") }
        guard !peers.isEmpty else { throw GalaxyError.rejected("No Galaxy devices are registered to this account.") }
        guard expiresAt > Int64(now.timeIntervalSince1970 * 1000) else { throw GalaxyError.rejected("The account key has expired. Refresh the connection.") }
    }

    public func peer(_ address: BluetoothAddress) -> Peer? { peers.first { $0.address == address } }
}
