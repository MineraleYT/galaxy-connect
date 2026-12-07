import Foundation
import Crypto

/// Three-message same-account authentication.
///
///  1. initiator -> responder: stage 1, own address, ephemeral P-256 public key (DER)
///  2. responder -> initiator: stage 2, status 0, own address, own key, 6-byte proof of key 1
///  3. initiator -> responder: stage 3, 6-byte proof of key 2
///
/// Bodies are AES-256-GCM sealed with the account key. Samsung's shipped
/// protocol uses a 12-byte all-zero nonce here; we reproduce it only because
/// peers require it. The resulting session key is the raw ECDH secret.
public enum Handshake {
    static let zeroNonce = Data(repeating: 0, count: 12)

    /// Field tags inside the authentication body.
    enum Tag {
        static let stage = 1, status = 2, address = 3, publicKey = 4, proof = 5, channel = 6, version = 7, revision = 8
    }

    static func proof(of publicKey: Data) -> Data { Data(SessionCrypto.sha256(publicKey).prefix(6)) }

    static func seal(_ body: Data, key: Data) throws -> CommandPacket {
        CommandPacket(body: try SessionCrypto.gcmSeal(body, key: key, nonce: zeroNonce), authType: 1, authIV: zeroNonce)
    }

    static func open(_ packet: CommandPacket, key: Data) throws -> ProtoWire.Message {
        guard packet.handler == CommandPacket.Handler.authentication.rawValue, packet.authType == 1 else {
            throw GalaxyError.rejected("The device did not answer with account authentication.")
        }
        let nonce = packet.authIV.isEmpty ? zeroNonce : packet.authIV
        return try ProtoWire.decode(SessionCrypto.gcmOpen(packet.body, key: key, nonce: nonce))
    }

    public struct Result: Sendable, Equatable {
        public let sessionKey: Data
        public let peer: AccountProfile.Peer
    }

    /// The side that opens the connection (normally the Mac).
    public final class Initiator {
        private let profile: AccountProfile
        private let expectedPeer: BluetoothAddress?
        private let key = P256.KeyAgreement.PrivateKey()

        public init(profile: AccountProfile, expectedPeer: BluetoothAddress? = nil) throws {
            try profile.validate()
            self.profile = profile
            self.expectedPeer = expectedPeer
        }

        public func hello(channel: String? = nil) throws -> CommandPacket {
            var body = ProtoWire.field(Tag.stage, varint: 1)
                + ProtoWire.field(Tag.address, bytes: profile.localAddress.data)
                + ProtoWire.field(Tag.publicKey, bytes: key.publicKey.derRepresentation)
            if let channel { body += ProtoWire.field(Tag.channel, bytes: Data(channel.utf8)) }
            body += ProtoWire.field(Tag.version, varint: 1) + ProtoWire.field(Tag.revision, varint: profile.revision)
            return try seal(body, key: profile.accountKey)
        }

        /// Verifies message 2 and returns message 3 plus the session result.
        public func finish(_ reply: CommandPacket) throws -> (CommandPacket, Result) {
            let m = try open(reply, key: profile.accountKey)
            guard m.varint(Tag.stage) == 2 else { throw GalaxyError.rejected("Unexpected authentication step.") }
            guard m.varint(Tag.status) == 0 else { throw GalaxyError.rejected("The Galaxy device rejected this Mac.") }
            let address = try BluetoothAddress(bytes: [UInt8](m.bytes(Tag.address)))
            guard let peer = profile.peer(address) else { throw GalaxyError.rejected("The device that answered is not registered to your account.") }
            if let expectedPeer, expectedPeer != address { throw GalaxyError.rejected("A different Galaxy device answered.") }
            guard m.bytes(Tag.proof) == proof(of: key.publicKey.derRepresentation) else {
                throw GalaxyError.rejected("The device's proof does not match this session.")
            }
            let remoteKey = m.bytes(Tag.publicKey)
            let secret = try key.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(derRepresentation: remoteKey))
            let body = ProtoWire.field(Tag.stage, varint: 3) + ProtoWire.field(Tag.proof, bytes: proof(of: remoteKey))
                + ProtoWire.field(Tag.revision, varint: profile.revision)
            let sessionKey = secret.withUnsafeBytes { Data($0) }
            return (try seal(body, key: profile.accountKey), Result(sessionKey: sessionKey, peer: peer))
        }
    }

    /// The side that accepts a connection (used for LAN peers and in tests).
    public final class Responder {
        private let profile: AccountProfile
        private let key = P256.KeyAgreement.PrivateKey()
        private var pending: (peer: AccountProfile.Peer, secret: Data)?
        public private(set) var channel: String?

        public init(profile: AccountProfile) throws {
            try profile.validate()
            self.profile = profile
        }

        public func answer(_ hello: CommandPacket) throws -> CommandPacket {
            let m = try open(hello, key: profile.accountKey)
            guard m.varint(Tag.stage) == 1 else { throw GalaxyError.rejected("Unexpected authentication step.") }
            let address = try BluetoothAddress(bytes: [UInt8](m.bytes(Tag.address)))
            guard let peer = profile.peer(address) else { throw GalaxyError.rejected("The device is not registered to your account.") }
            let remoteKey = m.bytes(Tag.publicKey)
            let secret = try key.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(derRepresentation: remoteKey))
            pending = (peer, secret.withUnsafeBytes { Data($0) })
            channel = m.has(Tag.channel) ? String(decoding: m.bytes(Tag.channel), as: UTF8.self) : nil
            let body = ProtoWire.field(Tag.stage, varint: 2) + ProtoWire.field(Tag.status, varint: 0)
                + ProtoWire.field(Tag.address, bytes: profile.localAddress.data)
                + ProtoWire.field(Tag.publicKey, bytes: key.publicKey.derRepresentation)
                + ProtoWire.field(Tag.proof, bytes: proof(of: remoteKey))
                + ProtoWire.field(Tag.version, varint: 1)
                + ProtoWire.field(Tag.revision, varint: profile.revision)
            return try seal(body, key: profile.accountKey)
        }

        public func confirm(_ final: CommandPacket) throws -> Result {
            guard let pending else { throw GalaxyError.rejected("Authentication was not started.") }
            let m = try open(final, key: profile.accountKey)
            guard m.varint(Tag.stage) == 3, m.bytes(Tag.proof) == proof(of: key.publicKey.derRepresentation) else {
                throw GalaxyError.rejected("The device's proof does not match this session.")
            }
            return Result(sessionKey: pending.secret, peer: pending.peer)
        }
    }
}
