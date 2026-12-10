import Foundation

/// One SIP message (request or response) read from the TLS stream.
/// Header names are lowercased and compact forms are expanded, so lookups work for either spelling.
public struct SIPMessage: Equatable, Sendable {
    public let startLine: String
    public let headers: [Header]
    public let body: Data

    public struct Header: Equatable, Sendable {
        public let name: String
        public let value: String
    }

    public init(startLine: String, headers: [Header], body: Data) {
        self.startLine = startLine
        self.headers = headers
        self.body = body
    }

    public func header(_ name: String) -> String? {
        let key = SIPStream.compactForms[name.lowercased()] ?? name.lowercased()
        return headers.first { $0.name == key }?.value
    }

    public func headers(_ name: String) -> [String] {
        let key = SIPStream.compactForms[name.lowercased()] ?? name.lowercased()
        return headers.filter { $0.name == key }.map(\.value)
    }

    /// Status code for a response, nil for a request.
    public var status: Int? {
        let parts = startLine.split(separator: " ")
        return parts.first == "SIP/2.0" && parts.count > 1 ? Int(parts[1]) : nil
    }

    /// Method for a request, nil for a response.
    public var method: String? {
        let parts = startLine.split(separator: " ")
        return parts.count >= 3 && parts.last == "SIP/2.0" ? String(parts[0]) : nil
    }

    public static let maximumBody = 262_144

    /// Serializes a message. Fields are validated byte by byte: Swift treats CRLF as one
    /// grapheme, so a Character search would miss an injected CRLF pair.
    public static func encode(_ start: String, headers: [(String, String)], body: Data = Data()) throws -> Data {
        func isToken(_ byte: UInt8) -> Bool {
            (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
        }
        guard start.utf8.allSatisfy({ $0 >= 32 && $0 != 127 }), body.count <= maximumBody,
              headers.allSatisfy({ !$0.0.isEmpty && $0.0.utf8.allSatisfy(isToken) && $0.1.utf8.allSatisfy { $0 >= 32 && $0 != 127 } }) else {
            throw GalaxyError.malformed("Invalid SIP message fields.")
        }
        let kept = headers.filter { !["content-length", "l"].contains($0.0.lowercased()) }
        let lines = [start] + kept.map { $0.0 + ": " + $0.1 } + ["Content-Length: \(body.count)", "", ""]
        return Data(lines.joined(separator: "\r\n").utf8) + body
    }
}

/// Incremental parser for SIP over a TLS byte stream (partial reads, coalesced messages, RFC 5626 keepalives).
public struct SIPStream {
    /// RFC 3261 compact header names.
    public static let compactForms = [
        "i": "call-id", "v": "via", "f": "from", "t": "to", "m": "contact", "c": "content-type",
        "l": "content-length", "k": "supported", "e": "content-encoding", "o": "event",
        "u": "allow-events", "r": "refer-to", "b": "referred-by", "x": "session-expires", "s": "subject",
    ]
    static let maximumBuffer = 524_288
    static let maximumHeaders = 65_536

    private var buffer = Data()
    /// Bare CRLFs seen between messages: RFC 5626 pongs (or a server's own ping). Counted as they are skipped.
    public private(set) var keepalives = 0

    public init() {}

    public mutating func append(_ data: Data) throws {
        guard buffer.count + data.count <= Self.maximumBuffer else {
            throw GalaxyError.malformed("Calling signaling exceeded its size limit.")
        }
        buffer += data
    }

    /// Returns the next complete message, or nil when more bytes are needed.
    public mutating func next() throws -> SIPMessage? {
        while buffer.starts(with: [13, 10]) {
            buffer = Data(buffer.dropFirst(2))
            keepalives += 1
        }
        guard let end = buffer.range(of: Data([13, 10, 13, 10])) else {
            guard buffer.count <= Self.maximumHeaders else {
                throw GalaxyError.malformed("Calling headers exceeded their size limit.")
            }
            return nil
        }
        guard end.lowerBound <= Self.maximumHeaders else {
            throw GalaxyError.malformed("Invalid calling signaling header.")
        }
        // SIP framing is ASCII, but display names (CNAP) may arrive in Latin-1: fall back to it
        // rather than drop the connection. Latin-1 maps every byte to one scalar, so it cannot fail.
        let raw = buffer[..<end.lowerBound]
        let text = String(data: raw, encoding: .utf8)
            ?? String(String.UnicodeScalarView(raw.map { Unicode.Scalar($0) }))
        var lines = text.components(separatedBy: "\r\n")
        guard let start = lines.first, !start.isEmpty else { throw GalaxyError.malformed("Missing SIP start line.") }
        lines.removeFirst()
        var headers: [SIPMessage.Header] = []
        for line in lines {
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                guard let last = headers.popLast() else { throw GalaxyError.malformed("Invalid folded SIP header.") }
                headers.append(.init(name: last.name, value: last.value + " " + line.trimmingCharacters(in: .whitespaces)))
            } else {
                guard let colon = line.firstIndex(of: ":") else { throw GalaxyError.malformed("Invalid SIP header.") }
                let raw = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                headers.append(.init(name: Self.compactForms[raw] ?? raw, value: value))
            }
        }
        // Exactly one Content-Length: ambiguity is a request-smuggling vector.
        let lengths = headers.filter { $0.name == "content-length" }
        guard lengths.count == 1, let length = Int(lengths[0].value), length >= 0, length <= SIPMessage.maximumBody else {
            throw GalaxyError.malformed("Missing or ambiguous SIP content length.")
        }
        let bodyStart = end.upperBound
        guard buffer.count >= bodyStart + length else { return nil }
        let body = Data(buffer[bodyStart..<(bodyStart + length)])
        buffer = Data(buffer.dropFirst(bodyStart + length))
        return SIPMessage(startLine: start, headers: headers, body: body)
    }
}
