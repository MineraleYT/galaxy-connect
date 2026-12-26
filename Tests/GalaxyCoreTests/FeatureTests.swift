import Foundation
import Testing
import Crypto
@testable import GalaxyCore

@Suite struct FeatureTests {
    let key = Data(repeating: 4, count: 32)

    @Test func appKeyDerivation() throws {
        var material = [UInt8](repeating: 1, count: 32)
        material[0] = 11
        #expect(try FeatureProtocol.appKey(sessionKey: Data(repeating: 1, count: 32), appID: 10) == Data(SHA256.hash(data: material)))
    }

    @Test func requestAndReply() throws {
        let network = ClipboardData.Network(isWiFi: true, ip: "192.168.1.50", mask: "255.255.255.0", hardwareAddress: "")
        let command = try FeatureProtocol.request(appID: 10, local: BluetoothAddress("02:00:00:00:00:01"), networks: [network], sdkPort: 0, commandPort: 4000)
        #expect(Array(command.payload.prefix(4)) == [10, 12, 30, 21])
        let ok = Command(id: 1, kind: .response, payload: Data([10, 12, 1]) + Data(#"{"IP":"192.168.1.10","PT":8000}"#.utf8))
        #expect(FeatureProtocol.reply(ok, appID: 10) == .endpoint(ip: "192.168.1.10", port: 8000))
        #expect(FeatureProtocol.reply(ok, appID: 1) == nil)
        #expect(FeatureProtocol.reply(Command(id: 1, kind: .response, payload: Data([10, 12, 6])), appID: 10) == .refused("dispositivi su reti diverse"))
        // Code 4 from Storage Share: the feature is off on the phone (no listener in MCFDs).
        #expect(FeatureProtocol.reply(Command(id: 1, kind: .response, payload: Data([10, 12, 4])), appID: 10)
            == .refused("attiva Condivisione archiviazione sul dispositivo (Impostazioni > Dispositivi connessi)"))
        #expect(FeatureProtocol.reply(Command(id: 1, kind: .response, payload: Data([1, 12, 4])), appID: 1) == .refused("sessione non disponibile"))
    }

    /// Plays the phone side of the SDK 3/4/5 handshake.
    @Test func sdkHandshakeAndData() throws {
        let mac = FeatureProtocol.Handshake(appKey: key)
        let phoneNonce = Data(repeating: 0x22, count: 16)
        func hex(_ d: Data) -> String { d.map { String(format: "%02X", $0) }.joined() }
        let hello = CommandPacket(handler: 3, body: try SessionCrypto.cbcEncrypt(JSONSerialization.data(withJSONObject: ["NE": hex(phoneNonce)]), key: key))
        let ack = try mac.answer(hello)
        let ackJSON = try JSONSerialization.jsonObject(with: SessionCrypto.cbcDecrypt(ack.body, key: key)) as! [String: Any]
        #expect(ackJSON["HNE"] as? String == hex(Data(SHA256.hash(data: phoneNonce))))
        let macNonce = Data(try SignInCrypto.hexBytes(ackJSON["NE"] as! String))
        let fin = CommandPacket(handler: 5, body: try SessionCrypto.cbcEncrypt(JSONSerialization.data(withJSONObject: [
            "HNE": hex(Data(SHA256.hash(data: macNonce))), "TT": 1102, "DT": 11, "ET": 1, "ST": 21, "LUP": 0,
        ]), key: key))
        var channel = try mac.finish(fin)

        // The phone uses the Mac's nonce as the IV.
        let phone = FeatureProtocol.Channel(key: key, iv: macNonce)
        let packet = try channel.seal(Data("smbServerStatusReq".utf8))
        #expect(packet.handler == 11)
        #expect(packet.body.count == 32)
        #expect(try phone.open(packet) == Data("smbServerStatusReq".utf8))
        // Sequences wrap at 127.
        var last: UInt64 = 0
        for _ in 0..<300 { last = try channel.seal(Data([1])).sequence; #expect((1...127).contains(last)) }
    }

    @Test func storageShareFlow() throws {
        var session = StorageShareSession(clientName: "Galaxy Connect for Mac", phoneIP: "192.168.1.10")
        #expect(try session.receive(Data("smbServerStatusResp#running".utf8)).first == .send("smbGetCredentialsReq#Galaxy Connect for Mac"))
        #expect(try session.receive(Data("smbServerStatusResp#running".utf8)).isEmpty)
        let allowed = #"smbGetCredentialsResp#{"permissionStatus":"permissionAllowed","resource":"media","ip":"192.168.1.10","credentials":{"user":"u1","password":"p"}}"#
        #expect(try session.receive(Data(allowed.utf8)) == [.mount(ip: "192.168.1.10", share: "media", user: "u1", password: "p")])
        #expect(try session.receive(Data(allowed.utf8)).isEmpty)
        #expect(session.mountFinished(success: true).first == .send("smbClientConnectionStatus#success"))
        // Wrong IP or path tricks are refused.
        var other = StorageShareSession(clientName: "x", phoneIP: "192.168.1.10")
        let evil = #"smbGetCredentialsResp#{"permissionStatus":"permissionAllowed","resource":"../etc","ip":"192.168.1.10","credentials":{"user":"u","password":"p"}}"#
        #expect(throws: GalaxyError.self) { try other.receive(Data(evil.utf8)) }
        #expect(try other.receive(Data("smbGetCredentialsReq#Phone".utf8)) == [.send(#"smbGetCredentialsResp#{"permissionStatus":"permissionRejected"}"#)])
    }
}

@Suite struct FeatureAcceptorTests {
    @Test func acceptorAndConnectorAgree() throws {
        let key = Data(repeating: 6, count: 32)
        let acceptor = FeatureProtocol.AcceptorHandshake(appKey: key)
        let connector = FeatureProtocol.Handshake(appKey: key)
        let ack = try connector.answer(acceptor.hello())
        var (fin, accepted) = try acceptor.finish(ack)
        var connected = try connector.finish(fin)
        let message = Data("smbServerStatusReq".utf8)
        #expect(try connected.open(accepted.seal(message)) == message)
        #expect(try accepted.open(connected.seal(message)) == message)
    }
}
