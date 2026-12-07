import Foundation

/// Encrypts and decrypts commands once the handshake produced a session key.
/// Transport-agnostic: callers feed received bytes and send returned frames.
public struct CommandSession: Sendable {
    public let sessionKey: Data
    public let peer: AccountProfile.Peer
    /// Account certificate revision, sent with every command.
    public let revision: UInt64
    private var nextSequence: UInt64 = 1

    public init(result: Handshake.Result, revision: UInt64 = 0) {
        sessionKey = result.sessionKey
        peer = result.peer
        self.revision = revision
    }

    /// Builds an encrypted, framed packet ready to write to the socket.
    public mutating func frame(handler: CommandPacket.Handler, command: Command, extendedContext: Data = Data()) throws -> Data {
        let packet = CommandPacket(handler: handler.rawValue, sequence: nextSequence,
                                   body: try SessionCrypto.cbcEncrypt(command.encoded, key: sessionKey),
                                   extendedContext: extendedContext, accountRevision: revision)
        nextSequence &+= 1
        return packet.framed
    }

    public func open(_ packet: CommandPacket) throws -> Command {
        try Command(decoding: SessionCrypto.cbcDecrypt(packet.body, key: sessionKey))
    }

    /// Keeps the BLE command channel alive: handler 100, command 3, payload 01.
    public mutating func keepAlive() throws -> Data {
        try frame(handler: .communication, command: Command(id: 3, kind: .request, payload: Data([1])))
    }
}
