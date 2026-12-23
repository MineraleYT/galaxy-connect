import Foundation

/// Errors raised by the protocol layer. Messages are written for the person
/// using the app, because they can surface in the UI.
public enum GalaxyError: Error, Equatable, CustomStringConvertible {
    case malformed(String)
    case crypto(String)
    case rejected(String)

    public var description: String {
        switch self {
        case .malformed(let m), .crypto(let m), .rejected(let m): return m
        }
    }
}

/// Minimal protobuf wire codec. Samsung's messages are small and flat, so a
/// hand-written reader is safer to audit than generated code.
public enum ProtoWire {
    public static let maximumMessage = 8 * 1024 * 1024

    public enum Value: Equatable, Sendable {
        case varint(UInt64)
        case bytes(Data)
    }

    // MARK: Encoding

    public static func varint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        while v >= 0x80 {
            out.append(UInt8(truncatingIfNeeded: v) | 0x80)
            v >>= 7
        }
        out.append(UInt8(v))
        return out
    }

    public static func field(_ tag: Int, varint value: UInt64) -> Data {
        varint(UInt64(tag) << 3) + varint(value)
    }

    public static func field(_ tag: Int, bytes value: Data) -> Data {
        varint(UInt64(tag) << 3 | 2) + varint(UInt64(value.count)) + value
    }

    // MARK: Decoding

    /// Reads a varint starting at `offset` (relative to the start of `bytes`).
    public static func readVarint(_ bytes: [UInt8], at offset: inout Int) throws -> UInt64 {
        var result: UInt64 = 0
        for i in 0..<10 {
            guard offset < bytes.count else { throw GalaxyError.malformed("Truncated protobuf varint.") }
            let byte = bytes[offset]
            offset += 1
            if i == 9 && byte > 1 { throw GalaxyError.malformed("Protobuf varint overflow.") }
            result |= UInt64(byte & 0x7F) << (7 * UInt64(i))
            if byte & 0x80 == 0 { return result }
        }
        throw GalaxyError.malformed("Protobuf varint too long.")
    }

    /// Parses a flat message into tag -> values, in order. Unknown wire types fail.
    public static func decode(_ data: Data) throws -> Message {
        guard data.count <= maximumMessage else { throw GalaxyError.malformed("Protobuf message too large.") }
        let bytes = [UInt8](data)
        var offset = 0
        var fields: [Int: [Value]] = [:]
        while offset < bytes.count {
            let key = try readVarint(bytes, at: &offset)
            let tag = Int(key >> 3)
            guard tag > 0, tag <= 0x1FFF_FFFF else { throw GalaxyError.malformed("Invalid protobuf tag.") }
            switch key & 7 {
            case 0:
                fields[tag, default: []].append(.varint(try readVarint(bytes, at: &offset)))
            case 1, 5:
                let length = key & 7 == 1 ? 8 : 4
                guard offset + length <= bytes.count else { throw GalaxyError.malformed("Truncated fixed field.") }
                fields[tag, default: []].append(.bytes(Data(bytes[offset..<offset + length])))
                offset += length
            case 2:
                let length = try readVarint(bytes, at: &offset)
                guard length <= UInt64(bytes.count - offset) else { throw GalaxyError.malformed("Truncated protobuf bytes.") }
                let end = offset + Int(length)
                fields[tag, default: []].append(.bytes(Data(bytes[offset..<end])))
                offset = end
            default:
                throw GalaxyError.malformed("Unsupported protobuf wire type.")
            }
        }
        return Message(fields: fields)
    }

    public struct Message: Sendable {
        public let fields: [Int: [Value]]

        /// Last varint for `tag`, or 0 (protobuf default).
        public func varint(_ tag: Int) -> UInt64 {
            for value in (fields[tag] ?? []).reversed() { if case .varint(let v) = value { return v } }
            return 0
        }

        /// Last bytes value for `tag`, or empty (protobuf default).
        public func bytes(_ tag: Int) -> Data {
            for value in (fields[tag] ?? []).reversed() { if case .bytes(let d) = value { return d } }
            return Data()
        }

        /// Every bytes value for a repeated `tag`.
        public func repeatedBytes(_ tag: Int) -> [Data] {
            (fields[tag] ?? []).compactMap { if case .bytes(let d) = $0 { return d } else { return nil } }
        }

        public func has(_ tag: Int) -> Bool { fields[tag] != nil }
    }
}

/// Splits a byte stream into varint-length-prefixed frames.
public struct FrameReader: Sendable {
    /// The largest frame a peer may send before it has authenticated. Handshake messages are a few
    /// hundred bytes, so anything bigger comes from something that is not a Galaxy device: refused
    /// before it is buffered and decoded.
    public static let handshakeLimit = 16 * 1024

    private var buffer: [UInt8] = []
    /// Bytes of `buffer` already returned as frames. Dropped at the next append, once for all of
    /// them: doing it frame by frame made a burst of tiny frames block the main thread.
    private var consumed = 0
    /// Raised (to `ProtoWire.maximumMessage`) once the peer has authenticated.
    public var maximumFrame: Int

    public init(maximumFrame: Int = ProtoWire.maximumMessage) { self.maximumFrame = maximumFrame }

    public mutating func append(_ data: Data) {
        if consumed > 0 {
            buffer.removeFirst(consumed)
            consumed = 0
        }
        buffer.append(contentsOf: data)
    }

    /// Returns the next complete frame, or nil when more bytes are needed.
    public mutating func next() throws -> Data? {
        var offset = consumed
        let length: UInt64
        do {
            length = try ProtoWire.readVarint(buffer, at: &offset)
        } catch GalaxyError.malformed(let m) where m.hasPrefix("Truncated") {
            return nil
        }
        guard length <= UInt64(maximumFrame) else { throw GalaxyError.malformed("Frame larger than allowed.") }
        let end = offset + Int(length)
        guard end <= buffer.count else { return nil }
        consumed = end
        return Data(buffer[offset..<end])
    }

    public static func frame(_ message: Data) -> Data { ProtoWire.varint(UInt64(message.count)) + message }
}
