import Foundation
import Testing
@testable import GalaxyCore

@Suite struct CallingMediaTests {
    /// Synthetic storage frame of the given AMR-WB type: header byte plus deterministic speech bytes.
    func frame(type: Int) -> Data {
        let bits = AMRWBPayload.speechBits[type]
        var bytes = [UInt8](repeating: 0, count: 1 + (bits + 7) / 8)
        bytes[0] = UInt8(type << 3) | 0x04 // Q = 1 (good frame)
        for i in 1..<max(bytes.count, 1) { bytes[i] = UInt8(truncatingIfNeeded: i &* 37 &+ type) }
        // Unused trailing bits are zero in the codec's output.
        if bits % 8 != 0, bytes.count > 1 { bytes[bytes.count - 1] &= UInt8(0xFF << (8 - bits % 8) & 0xFF) }
        return Data(bytes)
    }

    @Test(arguments: [0, 1, 2, 5, 8, 9]) func packingRoundTrips(type: Int) throws {
        let original = frame(type: type)
        for aligned in [false, true] {
            let packed = try AMRWBPayload.pack(original, octetAligned: aligned)
            #expect(try AMRWBPayload.unpack(packed, octetAligned: aligned) == [original])
        }
    }

    @Test func bandwidthEfficientLayout() throws {
        // Mode 2 (253 bits): 4-bit CMR + 6-bit TOC + 253 bits = 263 bits -> 33 bytes.
        let packed = try AMRWBPayload.pack(frame(type: 2), octetAligned: false)
        #expect(packed.count == 33)
        #expect(packed[0] >> 4 == 0xF) // CMR = 15
        // TOC: F=0, FT=2, Q=1 -> bits 0 0010 1, placed right after the CMR.
        #expect(((packed[0] & 0x0F) << 2) | (packed[1] >> 6) == 0b0_0010_1)
    }

    @Test func octetAlignedLayout() throws {
        let packed = try AMRWBPayload.pack(frame(type: 2), octetAligned: true)
        #expect(packed.count == 2 + 32)
        #expect(packed[0] == 0xF0 && packed[1] == (2 << 3 | 0x04))
    }

    @Test func rejectsBadFrames() throws {
        #expect(throws: GalaxyError.self) { try AMRWBPayload.pack(Data(), octetAligned: false) }
        #expect(throws: GalaxyError.self) { try AMRWBPayload.pack(Data([10 << 3]), octetAligned: false) } // reserved type
        #expect(throws: GalaxyError.self) { try AMRWBPayload.pack(Data([2 << 3, 0, 0]), octetAligned: false) } // wrong size
        #expect(throws: GalaxyError.self) { try AMRWBPayload.unpack(Data([0xF0]), octetAligned: false) }
        #expect(throws: GalaxyError.self) { try AMRWBPayload.unpack(Data([0xF0, 0x14]), octetAligned: false) } // truncated speech
        // Trailing garbage after the last frame.
        let good = try AMRWBPayload.pack(frame(type: 2), octetAligned: false)
        #expect(throws: GalaxyError.self) { try AMRWBPayload.unpack(good + Data([0xAA, 0xBB]), octetAligned: false) }
    }

    @Test func unpacksMultipleFrames() throws {
        // Two frames (types 0 and 9) in one octet-aligned payload: CMR, TOC(F=1), TOC(F=0), speech.
        let a = frame(type: 0), b = frame(type: 9)
        let payload = Data([0xF0, 0x80 | (0 << 3) | 0x04, (9 << 3) | 0x04]) + a.dropFirst() + b.dropFirst()
        #expect(try AMRWBPayload.unpack(payload, octetAligned: true) == [a, b])
    }

    @Test func rtpRoundTripAndHeaderParsing() throws {
        let packet = RTPPacket(payloadType: 116, marker: true, sequence: 65_535, timestamp: 0xDEADBEEF, ssrc: 0x01020304,
                               payload: Data([1, 2, 3]))
        let encoded = packet.encoded()
        #expect(encoded.count == 15 && encoded[0] == 0x80 && encoded[1] == 0xF4)
        #expect(try RTPPacket(packet: encoded) == packet)

        // CSRC, extension and padding are skipped.
        var raw: [UInt8] = [0xB1, 116, 0, 1, 0, 0, 0, 2, 0, 0, 0, 3]
        raw += [9, 9, 9, 9]               // one CSRC
        raw += [0xAB, 0xCD, 0, 1, 7, 7, 7, 7] // extension, 1 word
        raw += [5, 6, 0, 0, 3]            // payload + 3 bytes padding
        let parsed = try RTPPacket(packet: Data(raw))
        #expect(parsed.payload == Data([5, 6]) && parsed.sequence == 1 && parsed.ssrc == 3)
    }

    @Test func rtpRejectsMalformed() {
        #expect(throws: GalaxyError.self) { try RTPPacket(packet: Data(repeating: 0, count: 11)) }
        #expect(throws: GalaxyError.self) { try RTPPacket(packet: Data([0x40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])) } // version 1
        #expect(throws: GalaxyError.self) { try RTPPacket(packet: Data([0x8F, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])) } // CSRCs missing
        #expect(throws: GalaxyError.self) { try RTPPacket(packet: Data([0xA0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])) } // zero padding length
        #expect(throws: GalaxyError.self) { try RTPPacket(packet: Data([0xA0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 9])) } // padding too long
    }
}
