import Foundation

// MARK: - Reading messages

extension SIPMessage {
    public var isRequest: Bool { !startLine.hasPrefix("SIP/2.0") }

    /// Request URI of a request.
    public var requestURI: String? {
        let parts = startLine.split(separator: " ")
        return isRequest && parts.count >= 3 ? String(parts[1]) : nil
    }

    /// Reason phrase of a response.
    public var reason: String {
        let parts = startLine.split(separator: " ", maxSplits: 2)
        return !isRequest && parts.count == 3 ? String(parts[2]) : ""
    }

    /// CSeq number and upper-cased method.
    public var cseq: (number: Int, method: String)? {
        guard let value = header("cseq") else { return nil }
        let parts = value.split(separator: " ").map(String.init)
        guard parts.count == 2, let number = Int(parts[0]) else { return nil }
        return (number, parts[1].uppercased())
    }

    /// The method a message belongs to: the request method, or the CSeq method of a response.
    public var transactionMethod: String? { isRequest ? method : cseq?.method }

    /// Header values; comma-separated lists are flattened when `splitCommas` is set.
    public func values(_ name: String, splitCommas: Bool = false) -> [String] {
        let raw = headers(name)
        return splitCommas ? raw.flatMap { Self.splitList($0) } : raw
    }

    /// Splits a header list on commas that are outside quotes and angle brackets.
    public static func splitList(_ value: String) -> [String] {
        var items: [String] = []
        var current = ""
        var angle = false, quote = false
        for ch in value {
            if ch == "\"" { quote.toggle() } else if !quote, ch == "<" { angle = true } else if !quote, ch == ">" { angle = false }
            if ch == ",", !angle, !quote {
                items.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty { items.append(current.trimmingCharacters(in: .whitespaces)) }
        return items
    }

    public var topVia: String? { values("via", splitCommas: true).first }
    public var branch: String? { Self.parameter("branch", in: topVia ?? "") }
    public var callID: String? { header("call-id") }
    public var bodyText: String? { body.isEmpty ? nil : String(data: body, encoding: .utf8) }

    /// `;name=value` parameter of a header value (after the URI when it is in angle brackets).
    public static func parameter(_ name: String, in header: String) -> String? {
        let tail = header.split(separator: ">", maxSplits: 1, omittingEmptySubsequences: false).last.map(String.init) ?? header
        for part in tail.split(separator: ";").dropFirst(tail.hasPrefix(";") ? 0 : 1) {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let key = pair.first else { continue } // a bare "=" splits into nothing
            if key.lowercased() == name.lowercased() {
                return pair.count == 2 ? pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"")) : ""
            }
        }
        return nil
    }

    /// URI inside `<...>`, or the bare value before its parameters.
    public static func uri(of header: String) -> String? {
        if let open = header.firstIndex(of: "<"), let close = header[open...].firstIndex(of: ">") {
            return String(header[header.index(after: open)..<close])
        }
        let bare = header.split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces)
        return bare?.isEmpty == false ? bare : nil
    }

    public func tag(of name: String) -> String? { header(name).flatMap { Self.parameter("tag", in: $0) } }
}

// MARK: - Building messages

public enum SIPBuild {
    public static func token(_ count: Int = 10) -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(count)).lowercased()
    }

    /// RFC 3261 magic cookie plus random text.
    public static func newBranch() -> String { "z9hG4bK" + token(20) }

    public static func stripTag(_ header: String) -> String {
        guard let range = header.range(of: ";tag=") else { return header }
        let after = header[range.upperBound...]
        let end = after.firstIndex(where: { $0 == ";" || $0 == ">" }) ?? after.endIndex
        return String(header[..<range.lowerBound]) + String(after[end...])
    }

    /// A quoted-string with CR/LF removed and quotes escaped, safe to put in a header.
    public static func quoted(_ text: String) -> String {
        // Filter scalars, not Characters: Swift treats "\r\n" as one Character that a "\r" or "\n" test misses.
        var clean = String.UnicodeScalarView()
        clean.append(contentsOf: text.unicodeScalars.filter { $0 != "\r" && $0 != "\n" })
        return "\"" + String(clean).replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// A response that copies Via, From, To, Call-ID and CSeq from the request.
    public static func response(to request: SIPMessage, code: Int, reason: String, toTag: String? = nil,
                                extra: [(String, String)] = [], body: String? = nil) throws -> Data {
        var headers: [(String, String)] = request.values("via").map { ("Via", $0) }
        headers.append(("From", request.header("from") ?? ""))
        var to = request.header("to") ?? ""
        if let toTag, !to.contains(";tag=") { to += ";tag=" + toTag }
        headers.append(("To", to))
        headers.append(("Call-ID", request.callID ?? ""))
        headers.append(("CSeq", request.header("cseq") ?? ""))
        headers += extra
        return try SIPMessage.encode("SIP/2.0 \(code) \(reason)", headers: headers, body: Data((body ?? "").utf8))
    }
}

// MARK: - Transport

/// One persistent connection to a P-CSCF. The app provides TLS; tests provide a scripted server.
public protocol SIPTransport: AnyObject, Sendable {
    func send(_ data: Data) async throws
    /// Next complete message. Throws when the connection closes.
    func receive() async throws -> SIPMessage
    func close()
    /// RFC 5626 pongs (bare CRLFs between messages) received so far on this connection. Safe to read from
    /// any thread. A transport that cannot see them keeps the default 0, which turns the pong check off.
    var pongsReceived: Int { get }
}

extension SIPTransport {
    public var pongsReceived: Int { 0 }
}

/// Opens a transport to `host:port`. System certificate validation only, no insecure fallback.
public typealias SIPConnector = @Sendable (String) async throws -> SIPTransport
