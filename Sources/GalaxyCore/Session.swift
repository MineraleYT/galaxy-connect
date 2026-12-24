import Foundation

/// Encrypts and decrypts commands once the handshake produced a session key.
/// Transport-agnostic: callers feed received bytes and send returned frames.
public struct CommandSession: Sendable {
    public let sessionKey: Data
    public let peer: AccountProfile.Peer
    /// Account certificate revision, sent with every command.
    public let revision: UInt64
    private var nextSequence: UInt64 = 1
    private var sent = SentBlocks()

    public init(result: Handshake.Result, revision: UInt64 = 0) {
        sessionKey = result.sessionKey
        peer = result.peer
        self.revision = revision
    }

    /// Builds an encrypted, framed packet ready to write to the socket.
    public mutating func frame(handler: CommandPacket.Handler, command: Command, extendedContext: Data = Data()) throws -> Data {
        let body = try SessionCrypto.cbcEncrypt(command.encoded, key: sessionKey)
        sent.record(body)
        let packet = CommandPacket(handler: handler.rawValue, sequence: nextSequence, body: body,
                                   extendedContext: extendedContext, accountRevision: revision)
        nextSequence &+= 1
        return packet.framed
    }

    /// Samsung's protocol uses one key for both directions, so our own frames sent
    /// back to us would decrypt as if the phone had written them: anything carrying
    /// a block we encrypted is refused. This covers reflected frames only.
    public func open(_ packet: CommandPacket) throws -> Command {
        guard !sent.appears(in: packet.body) else { throw GalaxyError.crypto("Reflected session frame.") }
        return try Command(decoding: SessionCrypto.cbcDecrypt(packet.body, key: sessionKey))
    }

    /// Keeps the BLE command channel alive: handler 100, command 3, payload 01.
    public mutating func keepAlive() throws -> Data {
        try frame(handler: .communication, command: Command(id: 3, kind: .request, payload: Data([1])))
    }
}

/// The most recent ciphertext blocks this side produced (up to `limit`).
/// Every frame has a random IV, so a device never produces the same ones.
private struct SentBlocks: Sendable {
    private struct Block: Hashable, Sendable { let high, low: UInt64 }
    private static let limit = 65_536
    private var known: Set<Block> = []
    private var order: [Block] = []
    private var oldest = 0

    mutating func record(_ body: Data) {
        for block in Self.blocks(body) where known.insert(block).inserted {
            if order.count < Self.limit {
                order.append(block)
            } else {
                known.remove(order[oldest])
                order[oldest] = block
                oldest = (oldest + 1) % Self.limit
            }
        }
    }

    func appears(in body: Data) -> Bool { Self.blocks(body).contains(where: known.contains) }

    /// The 16-byte blocks after the IV.
    private static func blocks(_ body: Data) -> [Block] {
        let bytes = [UInt8](body)
        func word(_ start: Int) -> UInt64 { bytes[start..<start + 8].reduce(0) { $0 << 8 | UInt64($1) } }
        return stride(from: 16, to: bytes.count - 15, by: 16).map { Block(high: word($0), low: word($0 + 8)) }
    }
}
