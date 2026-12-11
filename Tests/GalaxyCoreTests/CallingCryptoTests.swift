import Foundation
import Testing
@testable import GalaxyCore

#if canImport(CallingMediaC)
@Suite struct CallingCryptoTests {
    let keyA = SDP.randomKey()
    let keyB = SDP.randomKey()

    /// 20 ms of a 440 Hz tone at 16 kHz.
    func tone(offset: Int = 0) -> [Int16] {
        (0..<320).map { Int16(8000 * sin(2 * Double.pi * 440 * Double($0 + offset) / 16000)) }
    }

    @Test(arguments: [4, 10]) func srtpRoundTripBetweenTwoEnds(tag: Int) throws {
        // Our outbound key is the peer's inbound key, and vice versa.
        let ours = try SRTPSession(outboundKey: keyA, inboundKey: keyB, ssrc: 0x1234, tagBytes: tag)
        let peer = try SRTPSession(outboundKey: keyB, inboundKey: keyA, ssrc: 0x5678, tagBytes: tag)
        let rtp = RTPPacket(sequence: 1, timestamp: 320, ssrc: 0x1234, payload: Data(repeating: 7, count: 33)).encoded()
        let protected = try ours.protect(rtp)
        #expect(protected.count == rtp.count + tag)
        #expect(protected.suffix(20) != rtp.suffix(20)) // payload is encrypted
        #expect(try peer.unprotect(protected) == rtp)
    }

    @Test func srtpRejectsReplayAndTampering() throws {
        let ours = try SRTPSession(outboundKey: keyA, inboundKey: keyB, ssrc: 1, tagBytes: 10)
        let peer = try SRTPSession(outboundKey: keyB, inboundKey: keyA, ssrc: 2, tagBytes: 10)
        let rtp = RTPPacket(sequence: 5, timestamp: 0, ssrc: 1, payload: Data(repeating: 1, count: 20)).encoded()
        let protected = try ours.protect(rtp)
        _ = try peer.unprotect(protected)
        #expect(throws: GalaxyError.self) { try peer.unprotect(protected) } // replay
        var tampered = try ours.protect(RTPPacket(sequence: 6, timestamp: 0, ssrc: 1, payload: Data(repeating: 1, count: 20)).encoded())
        tampered[tampered.count - 15] ^= 0x01
        #expect(throws: GalaxyError.self) { try peer.unprotect(tampered) }
    }

    /// Why an UPDATE must not rebuild the inbound context: a new one assumes rollover counter 0, so a remote that
    /// kept its own context past a sequence wrap is rejected for good, while the old context follows it.
    @Test func freshReceiverRejectsAStreamPastItsFirstRollover() throws {
        let sender = try SRTPSession(outboundKey: keyA, inboundKey: keyB, ssrc: 7, tagBytes: 10)
        let receiver = try SRTPSession(outboundKey: keyB, inboundKey: keyA, ssrc: 8, tagBytes: 10)
        func packet(_ sequence: UInt16) throws -> Data {
            try sender.protect(RTPPacket(sequence: sequence, timestamp: UInt32(sequence) * 320, ssrc: 7, payload: Data(count: 20)).encoded())
        }
        for sequence: UInt16 in [65_534, 65_535, 0, 1] { _ = try receiver.unprotect(try packet(sequence)) }
        let afterWrap = try packet(2) // rollover counter 1
        let fresh = try SRTPSession(outboundKey: keyB, inboundKey: keyA, ssrc: 9, tagBytes: 10)
        #expect(throws: GalaxyError.self) { try fresh.unprotect(afterWrap) }
        #expect(try receiver.unprotect(afterWrap).count == 12 + 20)
    }

    @Test func srtpRejectsWrongKeyAndBadParameters() throws {
        let ours = try SRTPSession(outboundKey: keyA, inboundKey: keyB, ssrc: 1, tagBytes: 10)
        let stranger = try SRTPSession(outboundKey: keyA, inboundKey: SDP.randomKey(), ssrc: 2, tagBytes: 10)
        let protected = try ours.protect(RTPPacket(sequence: 1, timestamp: 0, ssrc: 1, payload: Data(count: 20)).encoded())
        #expect(throws: GalaxyError.self) { try stranger.unprotect(protected) }
        #expect(throws: GalaxyError.self) { try SRTPSession(outboundKey: Data(count: 29), inboundKey: keyB, ssrc: 1, tagBytes: 10) }
        #expect(throws: GalaxyError.self) { try SRTPSession(outboundKey: keyA, inboundKey: keyB, ssrc: 1, tagBytes: 8) }
    }

    @Test(arguments: [false, true]) func codecRoundTripKeepsTheTone(aligned: Bool) throws {
        let encoder = try AMRWBCodec(), decoder = try AMRWBCodec()
        var energyIn = 0.0, energyOut = 0.0
        for frame in 0..<10 {
            let input = tone(offset: frame * 320)
            let payload = try encoder.encode(input, mode: 8, octetAligned: aligned)
            let output = try decoder.decode(payload, octetAligned: aligned)
            #expect(output.count == 320)
            if frame >= 2 { // skip codec warm-up
                energyIn += input.reduce(0) { $0 + Double($1) * Double($1) }
                energyOut += output.reduce(0) { $0 + Double($1) * Double($1) }
            }
        }
        // A lossy codec keeps most of a pure tone's energy.
        #expect(energyOut > energyIn * 0.5 && energyOut < energyIn * 1.5)
    }

    @Test func codecRejectsBadInput() throws {
        let codec = try AMRWBCodec()
        #expect(throws: GalaxyError.self) { try codec.encode([Int16](repeating: 0, count: 100)) }
        #expect(throws: GalaxyError.self) { try codec.encode(tone(), mode: 9) }
        #expect(throws: GalaxyError.self) { try codec.decode(Data([0xF0])) }
    }
}
#endif
