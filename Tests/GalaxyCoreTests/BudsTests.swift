import Foundation
import Testing
@testable import GalaxyCore

@Suite struct BudsTests {
    @Test func crcMatchesXmodemCheckValue() {
        #expect(BudsPacket.crc16(Array("123456789".utf8)) == 0x31C3)
    }

    @Test func encodeDecodeRoundTrip() throws {
        let packets = [BudsPacket.features, .computerInfo, .autoSwitchVersion(3), .takeAudio, .playback(playing: true)]
        var stream = Data()
        for p in packets { stream += try p.encoded() }
        var decoder = BudsDecoder()
        // Split arbitrarily, with garbage in front.
        var out = decoder.append(Data([0x00, 0x13]) + stream.prefix(7))
        out += decoder.append(stream.dropFirst(7))
        #expect(out == packets)
    }

    @Test func skipsCorruptFrames() throws {
        var bad = try BudsPacket.takeAudio.encoded()
        bad[bad.count - 2] ^= 0xFF
        var decoder = BudsDecoder()
        #expect(decoder.append(bad + (try BudsPacket.features.encoded())) == [.features])
    }

    @Test func frameLayout() throws {
        let bytes = [UInt8](try BudsPacket.takeAudio.encoded())
        #expect(bytes.first == 0xFC)
        #expect(bytes.last == 0xCC)
        #expect(bytes[1] == 5 && bytes[2] == 0)
        #expect(bytes[3] == 1 && bytes[4] == 0x71)
    }

    @Test func parsesMultipointStatus() {
        var status: [UInt8] = [0x0B, 1, 7, 0, 0, 0, 0, 0x81] + [UInt8](repeating: 0xEE, count: 10)
        let payload: [UInt8] = [0x02, 0x05, UInt8(status.count)] + status + [0x17, 0x01, 1, 1]
        let packet = BudsPacket(id: 0x45, payload: Data(payload))
        #expect(packet.multipoint?.background == true)
        #expect(packet.multipoint?.stream == 0x81)
        #expect(packet.multipoint?.reason == 7)
        #expect(packet.supportsMultipoint == true)
        status[1] = 5
        #expect(BudsPacket(id: 0x45, payload: Data([0x02, 0x05, UInt8(status.count)] + status)).multipoint == nil)
    }
}
