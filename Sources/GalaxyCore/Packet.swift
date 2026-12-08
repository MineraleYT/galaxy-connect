import Foundation

/// Outer envelope of every MCF stream frame (`CommandPacket`).
public struct CommandPacket: Equatable, Sendable {
    public enum Handler: UInt64, Sendable {
        case authentication = 0
        case autoSwitch = 1
        case clipboard = 2
        case handoff = 3
        case keyboardShare = 4
        case context = 5
        case sdkClient = 6
        case nearby = 7
        case vst = 8
        case resources = 9
        case remoteMedia = 10
        case myDevice = 11
        case logSharing = 13
        case ambientDetect = 14
        case communication = 100
    }

    public var handler: UInt64
    public var sequence: UInt64
    /// Authentication body, or an AES-256-CBC encrypted `Command`.
    public var body: Data
    /// Plaintext extended context (LTV), used by clipboard announcements.
    public var extendedContext: Data
    public var accountRevision: UInt64
    public var authType: UInt64
    public var authIV: Data

    public init(handler: UInt64 = 0, sequence: UInt64 = 0, body: Data = Data(), extendedContext: Data = Data(),
                accountRevision: UInt64 = 0, authType: UInt64 = 0, authIV: Data = Data()) {
        self.handler = handler
        self.sequence = sequence
        self.body = body
        self.extendedContext = extendedContext
        self.accountRevision = accountRevision
        self.authType = authType
        self.authIV = authIV
    }

    public init(decoding data: Data) throws {
        let m = try ProtoWire.decode(data)
        handler = m.varint(1)
        sequence = m.varint(2)
        body = m.bytes(3)
        extendedContext = m.bytes(4)
        accountRevision = m.varint(5)
        authType = m.varint(6)
        authIV = m.bytes(7)
    }

    /// Field order and omissions match what Samsung peers send.
    public var encoded: Data {
        var d = ProtoWire.field(1, varint: handler) + ProtoWire.field(2, varint: sequence) + ProtoWire.field(3, bytes: body)
        if !extendedContext.isEmpty { d += ProtoWire.field(4, bytes: extendedContext) }
        if accountRevision != 0 { d += ProtoWire.field(5, varint: accountRevision) }
        if authType != 0 { d += ProtoWire.field(6, varint: authType) }
        if !authIV.isEmpty { d += ProtoWire.field(7, bytes: authIV) }
        return d
    }

    public var framed: Data { FrameReader.frame(encoded) }
}

/// Inner command carried (encrypted) inside `CommandPacket.body`.
public struct Command: Equatable, Sendable {
    public enum Kind: UInt64, Sendable {
        case request = 1
        case response = 2
        case event = 3
    }

    public var id: UInt64
    public var kind: UInt64
    public var payload: Data

    public init(id: UInt64, kind: Kind, payload: Data = Data()) {
        self.id = id
        self.kind = kind.rawValue
        self.payload = payload
    }

    public init(decoding data: Data) throws {
        let m = try ProtoWire.decode(data)
        id = m.varint(1)
        kind = m.varint(2)
        payload = m.bytes(3)
    }

    public var encoded: Data {
        ProtoWire.field(1, varint: id) + ProtoWire.field(2, varint: kind) + ProtoWire.field(3, bytes: payload)
    }
}
