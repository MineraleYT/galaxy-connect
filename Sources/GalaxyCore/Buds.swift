import Foundation

/// Galaxy Buds serial control ("TWU" framing) over RFCOMM:
///
///   FC | len+4 (LE, low 10 bits; 0x1000 response, 0x2000 fragment) | 01 | id | payload | CRC16 (LE) | CC
///
/// CRC-16/XMODEM over `01 id payload`. Format documented by galaxy-continuity-mac (MIT).
public struct BudsPacket: Equatable, Sendable {
    public let id: UInt8
    public let payload: Data
    public let response: Bool
    public let fragmented: Bool

    public init(id: UInt8, payload: Data = Data(), response: Bool = false, fragmented: Bool = false) {
        self.id = id
        self.payload = payload
        self.response = response
        self.fragmented = fragmented
    }

    public static func crc16(_ bytes: some Sequence<UInt8>) -> UInt16 {
        var crc: UInt16 = 0
        for byte in bytes {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 { crc = crc & 0x8000 != 0 ? (crc << 1) ^ 0x1021 : crc << 1 }
        }
        return crc
    }

    public func encoded() throws -> Data {
        guard payload.count <= 1019, !fragmented else { throw GalaxyError.malformed("Unsupported Buds packet.") }
        let header = UInt16(payload.count + 4) | (response ? 0x1000 : 0)
        let body: [UInt8] = [1, id] + Array(payload)
        let crc = Self.crc16(body)
        return Data([0xFC, UInt8(header & 0xFF), UInt8(header >> 8)] + body + [UInt8(crc & 0xFF), UInt8(crc >> 8), 0xCC])
    }

    // MARK: Messages the Mac sends

    /// Feature discovery.
    public static let features = BudsPacket(id: 0x44, payload: Data([0, 1]))
    /// "I am a computer (Apple)". Does not pretend to be a Galaxy Book.
    public static let computerInfo = BudsPacket(id: 0x73, payload: Data([1, 1, 4, 0, 1, 0x4C] + [UInt8](repeating: 0, count: 11)))
    /// Auto Switch protocol version negotiation.
    public static func autoSwitchVersion(_ version: UInt8) -> BudsPacket {
        BudsPacket(id: 0x43, payload: Data([4, 3, 7, 0, 0, 0x0B, version, 0, 0, 0]))
    }
    public static func playback(playing: Bool) -> BudsPacket {
        BudsPacket(id: 0x43, payload: Data([4, 3, 4, 0, 0, 0x0C, playing ? 1 : 2]))
    }
    public static func output(selected: Bool) -> BudsPacket {
        BudsPacket(id: 0x43, payload: Data([4, 3, 4, 0, 0, 0x0E, selected ? 1 : 0]))
    }
    /// Ask the Buds to move audio to this Mac.
    public static let takeAudio = BudsPacket(id: 0x71, payload: Data([1]))

    // MARK: Status the Buds send

    /// TLV list in feature (0x44) and status (0x45) packets.
    public var tlvs: [(tag: UInt16, value: Data)]? {
        guard !fragmented, id == 0x44 || id == 0x45 else { return nil }
        let raw = [UInt8](payload)
        var offset = id == 0x44 ? 2 : 0
        guard raw.count >= offset else { return nil }
        var out: [(UInt16, Data)] = []
        while offset < raw.count {
            guard raw.count - offset >= 3 else { return nil }
            let tag = UInt16(raw[offset]) | UInt16(raw[offset + 1]) << 8
            let count = Int(raw[offset + 2])
            offset += 3
            guard count <= raw.count - offset else { return nil }
            out.append((tag, Data(raw[offset..<offset + count])))
            offset += count
        }
        return out
    }

    /// Whether another device (the phone) currently owns the audio.
    /// Only these bounded fields are read; the rest can contain peer identities.
    public var multipoint: (background: Bool, stream: UInt8, reason: UInt8)? {
        guard let raw = tlvs?.first(where: { $0.tag == 0x0502 })?.value.map({ $0 }),
              raw.count >= 18, raw[0] == 0x0B, raw[1] <= 1 else { return nil }
        return (raw[1] == 1, raw[7], raw[2])
    }

    public var supportsMultipoint: Bool? {
        guard let first = tlvs?.first(where: { $0.tag == 0x0117 })?.value.first else { return nil }
        return first != 0
    }
}

/// Reassembles packets from an RFCOMM byte stream; skips corrupt bytes.
public struct BudsDecoder: Sendable {
    private var buffer: [UInt8] = []

    public init() {}

    public mutating func append(_ input: Data) -> [BudsPacket] {
        guard input.count <= 65_536, buffer.count + input.count <= 131_072 else { buffer.removeAll(); return [] }
        buffer += input
        var packets: [BudsPacket] = []
        while buffer.count >= 3 {
            guard let start = buffer.firstIndex(of: 0xFC) else { buffer.removeAll(); break }
            if start > 0 { buffer.removeFirst(start) }
            guard buffer.count >= 3 else { break }
            let header = UInt16(buffer[1]) | UInt16(buffer[2]) << 8
            let total = Int(header & 0x3FF) + 4
            let fragmented = header & 0x2000 != 0
            guard total >= (fragmented ? 12 : 8) else { buffer.removeFirst(); continue }
            guard buffer.count >= total else { break }
            let frame = Array(buffer[0..<total])
            let crc = UInt16(frame[total - 3]) | UInt16(frame[total - 2]) << 8
            guard frame[total - 1] == 0xCC, frame[3] == 1, BudsPacket.crc16(frame[3..<(total - 3)]) == crc else {
                buffer.removeFirst()
                continue
            }
            let offset = fragmented ? 9 : 5
            packets.append(BudsPacket(id: frame[4], payload: Data(frame[offset..<(total - 3)]),
                                      response: header & 0x1000 != 0, fragmented: fragmented))
            buffer.removeFirst(total)
        }
        return packets
    }
}
