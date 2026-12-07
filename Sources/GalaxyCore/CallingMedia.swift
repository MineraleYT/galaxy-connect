import Foundation

/// AMR-WB payload framing (RFC 4867). Samsung's SDP omits `octet-align`, which selects the
/// bandwidth-efficient layout; both layouts are supported. A "storage frame" is the codec's own
/// format: one header byte (frame type in bits 3...6) followed by the speech bits.
public enum AMRWBPayload {
    /// Speech bits per frame type 0...15; -1 marks reserved types. 9 is SID, 14 is lost, 15 is no data.
    static let speechBits = [132, 177, 253, 285, 317, 365, 397, 461, 477, 40, -1, -1, -1, -1, 0, 0]
    static let maximumFramesPerPacket = 10

    public static func pack(_ storageFrame: Data, octetAligned: Bool) throws -> Data {
        let bytes = [UInt8](storageFrame)
        guard let header = bytes.first else { throw GalaxyError.malformed("Empty AMR frame.") }
        let bits = speechBits[Int((header >> 3) & 15)]
        guard bits >= 0, bytes.count == 1 + (bits + 7) / 8 else { throw GalaxyError.malformed("Invalid AMR frame size.") }
        // CMR 15 (no mode request), then a single TOC entry with F=0 and Q taken from the frame.
        if octetAligned { return Data([0xF0, header & 0x7C]) + storageFrame.dropFirst() }
        var packed = [UInt8](repeating: 0, count: (10 + bits + 7) / 8)
        func set(_ position: Int, _ value: UInt8) { packed[position / 8] |= value << (7 - position % 8) }
        for i in 0..<4 { set(i, 1) }
        for i in 0..<6 { set(4 + i, (header >> (7 - i)) & 1) }
        for i in 0..<bits { set(10 + i, (bytes[1 + i / 8] >> (7 - i % 8)) & 1) }
        return Data(packed)
    }

    public static func unpack(_ payload: Data, octetAligned: Bool) throws -> [Data] {
        let bytes = [UInt8](payload)
        guard bytes.count >= 2 else { throw GalaxyError.malformed("Truncated AMR payload header.") }
        var cursor = octetAligned ? 8 : 4 // skip the 4-bit CMR (and its padding when aligned)
        func read(_ count: Int) throws -> UInt8 {
            guard cursor + count <= bytes.count * 8 else { throw GalaxyError.malformed("Truncated AMR payload.") }
            var value: UInt8 = 0
            for _ in 0..<count {
                value = (value << 1) | ((bytes[cursor / 8] >> (7 - cursor % 8)) & 1)
                cursor += 1
            }
            return value
        }
        var headers: [UInt8] = []
        repeat {
            let toc = try read(6) << 2
            if octetAligned { _ = try read(2) }
            guard headers.count < maximumFramesPerPacket, speechBits[Int((toc >> 3) & 15)] >= 0 else {
                throw GalaxyError.malformed("Unsupported AMR frame list.")
            }
            headers.append(toc)
        } while headers.last! & 0x80 != 0
        var result: [Data] = []
        for header in headers {
            let count = speechBits[Int((header >> 3) & 15)]
            var frame = [UInt8](repeating: 0, count: 1 + (count + 7) / 8)
            frame[0] = header & 0x7C
            for i in 0..<count { frame[1 + i / 8] |= try read(1) << (7 - i % 8) }
            if octetAligned, cursor % 8 != 0 { _ = try read(8 - cursor % 8) }
            result.append(Data(frame))
        }
        guard bytes.count * 8 - cursor < 8 else { throw GalaxyError.malformed("Unexpected AMR payload data.") }
        return result
    }
}

/// A plain RTP packet (RFC 3550), before SRTP protection or after SRTP verification.
public struct RTPPacket: Equatable, Sendable {
    public var payloadType: UInt8
    public var marker: Bool
    public var sequence: UInt16
    public var timestamp: UInt32
    public var ssrc: UInt32
    public var payload: Data

    public init(payloadType: UInt8 = 116, marker: Bool = false, sequence: UInt16, timestamp: UInt32, ssrc: UInt32, payload: Data) {
        self.payloadType = payloadType
        self.marker = marker
        self.sequence = sequence
        self.timestamp = timestamp
        self.ssrc = ssrc
        self.payload = payload
    }

    public func encoded() -> Data {
        var bytes: [UInt8] = [0x80, (payloadType & 0x7F) | (marker ? 0x80 : 0)]
        func append(_ value: UInt32, count: Int) {
            for i in (0..<count).reversed() { bytes.append(UInt8(truncatingIfNeeded: value >> (i * 8))) }
        }
        append(UInt32(sequence), count: 2)
        append(timestamp, count: 4)
        append(ssrc, count: 4)
        return Data(bytes) + payload
    }

    public init(packet: Data) throws {
        let b = [UInt8](packet)
        guard b.count >= 12, b[0] >> 6 == 2 else { throw GalaxyError.malformed("Invalid RTP header.") }
        func uint(_ offset: Int, _ count: Int) -> UInt32 {
            b[offset..<(offset + count)].reduce(0) { ($0 << 8) | UInt32($1) }
        }
        var offset = 12 + Int(b[0] & 15) * 4 // CSRC list
        guard offset <= b.count else { throw GalaxyError.malformed("Truncated RTP sources.") }
        if b[0] & 0x10 != 0 {
            guard offset + 4 <= b.count else { throw GalaxyError.malformed("Truncated RTP extension.") }
            offset += 4 + Int(uint(offset + 2, 2)) * 4
        }
        let padding = b[0] & 0x20 != 0 ? Int(b.last!) : 0
        guard offset <= b.count, padding <= b.count - offset, b[0] & 0x20 == 0 || padding > 0 else {
            throw GalaxyError.malformed("Invalid RTP payload bounds.")
        }
        payloadType = b[1] & 0x7F
        marker = b[1] & 0x80 != 0
        sequence = UInt16(uint(2, 2))
        timestamp = uint(4, 4)
        ssrc = uint(8, 4)
        payload = Data(b[offset..<(b.count - padding)])
    }
}
