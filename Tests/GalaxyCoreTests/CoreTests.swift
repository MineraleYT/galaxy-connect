import Foundation
import Testing
@testable import GalaxyCore

private func profile(local: String, peers: [String], key: Data = Data(repeating: 7, count: 32)) throws -> AccountProfile {
    AccountProfile(
        accountKey: key,
        localAddress: try BluetoothAddress(local),
        peers: try peers.enumerated().map { try .init(address: BluetoothAddress($1), name: "Device \($0)") },
        expiresAt: Int64(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000)
    )
}

@Suite struct ProtoWireTests {
    @Test func varintRoundTrip() throws {
        for value: UInt64 in [0, 1, 127, 128, 300, 16_383, 16_384, UInt64(UInt32.max), .max] {
            let encoded = ProtoWire.varint(value)
            var offset = 0
            #expect(try ProtoWire.readVarint([UInt8](encoded), at: &offset) == value)
            #expect(offset == encoded.count)
        }
        #expect(ProtoWire.varint(300) == Data([0xAC, 0x02]))
    }

    @Test func rejectsTruncatedBytes() {
        // Field 3, length 5, only 2 bytes present.
        #expect(throws: GalaxyError.self) { try ProtoWire.decode(Data([0x1A, 0x05, 0x01, 0x02])) }
    }

    @Test func rejectsVarintOverflow() {
        let bytes = [UInt8](repeating: 0xFF, count: 9) + [0x02]
        var offset = 0
        #expect(throws: GalaxyError.self) { try ProtoWire.readVarint(bytes, at: &offset) }
    }

    @Test func frameReaderHandlesSplitInput() throws {
        let a = CommandPacket(handler: 2, sequence: 1, body: Data([1, 2, 3])).framed
        let b = CommandPacket(handler: 100, sequence: 2, body: Data(repeating: 9, count: 200)).framed
        var reader = FrameReader()
        let stream = a + b
        reader.append(stream.prefix(2))
        #expect(try reader.next() == nil)
        reader.append(stream.dropFirst(2))
        #expect(try CommandPacket(decoding: #require(try reader.next())).handler == 2)
        #expect(try CommandPacket(decoding: #require(try reader.next())).body.count == 200)
        #expect(try reader.next() == nil)
    }

    @Test func frameReaderRefusesOversizeFramesUntilRaised() throws {
        let big = FrameReader.frame(Data(repeating: 7, count: FrameReader.handshakeLimit + 1))
        var reader = FrameReader(maximumFrame: FrameReader.handshakeLimit)
        // Only the length prefix has arrived: refused before the body is buffered.
        reader.append(big.prefix(3))
        #expect(throws: GalaxyError.self) { try reader.next() }

        var authenticated = FrameReader(maximumFrame: FrameReader.handshakeLimit)
        authenticated.maximumFrame = ProtoWire.maximumMessage
        authenticated.append(big)
        #expect(try authenticated.next()?.count == FrameReader.handshakeLimit + 1)
    }
}

@Suite struct PacketTests {
    @Test func commandPacketRoundTrip() throws {
        let packet = CommandPacket(handler: 2, sequence: 42, body: Data([0xAA]), extendedContext: Data([0x51]),
                                   accountRevision: 3, authType: 1, authIV: Data(repeating: 0, count: 12))
        #expect(try CommandPacket(decoding: packet.encoded) == packet)
    }

    @Test func omitsDefaultOptionalFields() {
        let packet = CommandPacket(handler: 6, sequence: 1, body: Data([1]))
        #expect(packet.encoded == Data([0x08, 0x06, 0x10, 0x01, 0x1A, 0x01, 0x01]))
    }

    @Test func commandRoundTrip() throws {
        let command = Command(id: 4, kind: .response, payload: Data([5, 8]))
        #expect(try Command(decoding: command.encoded) == command)
    }
}

@Suite struct CryptoTests {
    @Test func cbcRoundTripAndRandomIV() throws {
        let key = Data(repeating: 1, count: 32)
        let plain = Data("hello galaxy".utf8)
        let a = try SessionCrypto.cbcEncrypt(plain, key: key)
        let b = try SessionCrypto.cbcEncrypt(plain, key: key)
        #expect(a != b)
        #expect(a.count == 32)
        #expect(try SessionCrypto.cbcDecrypt(a, key: key) == plain)
    }

    @Test func cbcKnownVector() throws {
        // NIST SP 800-38A F.2.5 (CBC-AES256), first block, plus one PKCS#7 padding block.
        let key = Data(hex: "603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4")
        let iv = Data(hex: "000102030405060708090a0b0c0d0e0f")
        let plain = Data(hex: "6bc1bee22e409f96e93d7e117393172a")
        let out = try SessionCrypto.cbcEncrypt(plain, key: key, iv: iv)
        #expect(out.subdata(in: 16..<32) == Data(hex: "f58c4c04d6e5f1ba779eabfb5f7bfbd6"))
    }

    @Test func gcmRejectsTampering() throws {
        let key = Data(repeating: 2, count: 32), nonce = Data(repeating: 0, count: 12)
        var sealed = try SessionCrypto.gcmSeal(Data("x".utf8), key: key, nonce: nonce)
        sealed[0] ^= 1
        #expect(throws: GalaxyError.self) { try SessionCrypto.gcmOpen(sealed, key: key, nonce: nonce) }
    }

    @Test func hexStringKeepsLeadingZeros() throws {
        let bytes = Data([0x00, 0x0F, 0x7F, 0x80, 0xAB, 0xFF])
        #expect(bytes.hexString == "000f7f80abff")
        #expect(bytes.dropFirst(2).hexString == "7f80abff")
        #expect(Data().hexString == "")
        #expect(try SignInCrypto.hexBytes(bytes.hexString) == [UInt8](bytes))
    }

    /// Our parser takes both cases, so only this notices if what the phone reads changes case.
    @Test func nonceIsSentInUpperCase() throws {
        let key = Data(repeating: 6, count: 32)
        let hello = try FeatureProtocol.AcceptorHandshake(appKey: key, nonce: Data(repeating: 0xAB, count: 16)).hello()
        #expect(try SessionCrypto.cbcDecrypt(hello.body, key: key) == Data(#"{"NE":"\#(String(repeating: "AB", count: 16))"}"#.utf8))
    }
}

@Suite struct HandshakeTests {
    let macAddress = "02:00:00:00:00:01"
    let phoneAddress = "02:00:00:00:00:02"

    @Test func initiatorAndResponderAgreeOnSessionKey() throws {
        let mac = try Handshake.Initiator(profile: profile(local: macAddress, peers: [phoneAddress]))
        let phone = try Handshake.Responder(profile: profile(local: phoneAddress, peers: [macAddress]))

        let m1 = try mac.hello(channel: "clipboard")
        let m2 = try phone.answer(CommandPacket(decoding: m1.encoded))
        let (m3, macResult) = try mac.finish(CommandPacket(decoding: m2.encoded))
        let phoneResult = try phone.confirm(CommandPacket(decoding: m3.encoded))

        #expect(macResult.sessionKey.count == 32)
        #expect(macResult.sessionKey == phoneResult.sessionKey)
        #expect(macResult.peer.address == (try BluetoothAddress(phoneAddress)))
        #expect(phone.channel == "clipboard")
    }

    @Test func rejectsUnregisteredDevice() throws {
        let mac = try Handshake.Initiator(profile: profile(local: macAddress, peers: [phoneAddress]))
        let stranger = try Handshake.Responder(profile: profile(local: "02:00:00:00:00:99", peers: [macAddress]))
        let m2 = try stranger.answer(mac.hello())
        #expect(throws: GalaxyError.self) { try mac.finish(m2) }
    }

    @Test func rejectsWrongAccountKey() throws {
        let mac = try Handshake.Initiator(profile: profile(local: macAddress, peers: [phoneAddress]))
        let other = try Handshake.Responder(profile: profile(local: phoneAddress, peers: [macAddress], key: Data(repeating: 9, count: 32)))
        #expect(throws: GalaxyError.self) { try other.answer(mac.hello()) }
    }

    @Test func sessionCommandsRoundTrip() throws {
        let mac = try Handshake.Initiator(profile: profile(local: macAddress, peers: [phoneAddress]))
        let phone = try Handshake.Responder(profile: profile(local: phoneAddress, peers: [macAddress]))
        let (m3, macResult) = try mac.finish(phone.answer(mac.hello()))
        let phoneResult = try phone.confirm(m3)

        var macSession = CommandSession(result: macResult)
        let phoneSession = CommandSession(result: phoneResult)
        var reader = FrameReader()
        reader.append(try macSession.keepAlive())
        let packet = try CommandPacket(decoding: #require(try reader.next()))
        #expect(packet.handler == 100)
        #expect(try phoneSession.open(packet) == Command(id: 3, kind: .request, payload: Data([1])))
    }
}

extension Data {
    init(hex: String) {
        var bytes: [UInt8] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            bytes.append(UInt8(hex[i..<j], radix: 16)!)
            i = j
        }
        self.init(bytes)
    }
}
