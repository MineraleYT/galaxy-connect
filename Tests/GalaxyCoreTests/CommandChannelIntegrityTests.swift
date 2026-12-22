import Foundation
import Testing
@testable import GalaxyCore

/// Both directions of the command channel share one key, so `CommandSession`
/// must refuse its own frames sent back to it (S01).
@Suite struct CommandChannelIntegrityTests {
    let macAddress = "02:00:00:00:00:01"
    let phoneAddress = "02:00:00:00:00:02"

    private func profile(local: String, peer: String) throws -> AccountProfile {
        AccountProfile(
            accountKey: Data(repeating: 7, count: 32),
            localAddress: try BluetoothAddress(local),
            peers: [.init(address: try BluetoothAddress(peer), name: "Peer")],
            expiresAt: Int64(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000)
        )
    }

    /// A real handshake: both sides get the same fresh session key.
    private func sessions() throws -> (mac: CommandSession, phone: CommandSession) {
        let mac = try Handshake.Initiator(profile: profile(local: macAddress, peer: phoneAddress))
        let phone = try Handshake.Responder(profile: profile(local: phoneAddress, peer: macAddress))
        let (m3, macResult) = try mac.finish(phone.answer(mac.hello()))
        return (CommandSession(result: macResult), CommandSession(result: try phone.confirm(m3)))
    }

    /// What the attacker reads off the wire: strip the varint frame prefix.
    private func capture(_ framed: Data) throws -> CommandPacket {
        var reader = FrameReader()
        reader.append(framed)
        return try CommandPacket(decoding: #require(try reader.next()))
    }

    private func pkcs7(_ data: Data) -> [UInt8] {
        let pad = 16 - data.count % 16
        return [UInt8](data) + [UInt8](repeating: UInt8(pad), count: pad)
    }

    /// CBC bit-flipping on the IV: for a one-block message with known plaintext
    /// `known`, IV' = IV ^ known ^ wanted decrypts to `wanted`. No key needed.
    private func forge(_ packet: CommandPacket, known: Command, wanted: Command, handler: UInt64) -> CommandPacket {
        let p = pkcs7(known.encoded), q = pkcs7(wanted.encoded)
        precondition(p.count == 16 && q.count == 16, "single-block forgery only")
        var body = [UInt8](packet.body)
        for i in 0..<16 { body[i] ^= p[i] ^ q[i] }
        var forged = packet
        forged.body = Data(body)
        forged.handler = handler // field 1 is outside the encryption
        return forged
    }

    /// The Mac's own 10-second keep-alive has a fixed, public plaintext. The
    /// attacker reflects it back to the Mac (same key both ways) after flipping
    /// IV bits, and the Mac decrypts a "My devices: Multi Control ON" request
    /// that the phone never sent.
    @Test func reflectedKeepAliveCannotBeForgedIntoMyDeviceRequest() throws {
        var (mac, _) = try sessions()
        let keepAlive = try capture(mac.keepAlive())
        let known = Command(id: 3, kind: .request, payload: Data([1]))
        let wanted = Command(id: 2, kind: .request, payload: Data([MyDeviceCommand.Feature.multiControl.rawValue, 1, 1]))

        let forged = forge(keepAlive, known: known, wanted: wanted, handler: MyDeviceCommand.handler)
        let opened = try? mac.open(forged)
        let request = opened.flatMap { MyDeviceCommand.request(handler: forged.handler, command: $0) }

        #expect(request == nil, "Forged without the key and accepted by the Mac: \(String(describing: request))")
    }

    /// Ordinary traffic in both directions is unaffected.
    @Test func genuineFramesStillOpen() throws {
        var (mac, phone) = try sessions()
        let command = Command(id: 3, kind: .request, payload: Data([1]))
        for _ in 0..<50 {
            let toPhone = try capture(mac.frame(handler: .communication, command: command))
            let toMac = try capture(phone.frame(handler: .communication, command: command))
            #expect(try phone.open(toPhone) == command)
            #expect(try mac.open(toMac) == command)
        }
    }
}
