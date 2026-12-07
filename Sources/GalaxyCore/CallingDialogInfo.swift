import Foundation

/// A call on the phone line as announced by the network's `dialog` event package (RFC 4235).
/// Only the id, direction and state are read. Numbers and names in the body are deliberately ignored.
public struct LineCall: Equatable, Sendable, Identifiable {
    public enum Direction: String, Sendable {
        case incoming, outgoing, unknown
    }

    public let id: String
    public var direction: Direction
    /// `trying`, `proceeding`, `early`, `confirmed` or `terminated`.
    public var state: String
    /// When this Mac first saw the call, not when it started.
    public var since: Date
    /// True when the network also offered the call to this Mac (an INVITE), not only announced it.
    public var reachedThisMac = false

    public var isRinging: Bool { state == "early" || state == "trying" || state == "proceeding" }
    public var isConnected: Bool { state == "confirmed" }
}

public struct DialogInfo: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public var id: String
        public var direction: LineCall.Direction
        public var state: String
    }

    /// `full` replaces everything known, `partial` only updates the listed dialogs.
    public var isFull: Bool
    public var entries: [Entry]

    static let maximumEntries = 16

    /// Reads a `dialog-info` document. Returns nil when the text is not one.
    public static func parse(_ body: String) -> DialogInfo? {
        guard body.utf8.count <= 65_536, let root = startTag(named: "dialog-info", in: body[...]) else { return nil }
        let isFull = attribute("state", in: root.tag) != "partial"
        var entries: [Entry] = []
        var rest = body[root.end...]
        while entries.count < maximumEntries, let open = startTag(named: "dialog", in: rest) {
            let closing = rest[open.end...].range(of: "</dialog>")
            let inner = closing.map { rest[open.end..<$0.lowerBound] } ?? rest[open.end...]
            let id = attribute("id", in: open.tag) ?? ""
            let direction: LineCall.Direction
            switch attribute("direction", in: open.tag) {
            case "recipient": direction = .incoming
            case "initiator": direction = .outgoing
            default: direction = .unknown
            }
            if !id.isEmpty, id.count <= 128, let state = stateWord(in: inner) {
                entries.append(Entry(id: id, direction: direction, state: state))
            }
            rest = closing.map { rest[$0.upperBound...] } ?? rest[rest.endIndex...]
        }
        return DialogInfo(isFull: isFull, entries: entries)
    }

    /// First `<name ...>` or `<name>` start tag (not `<name-other>`), with the index just after it.
    private static func startTag(named name: String, in text: Substring) -> (tag: Substring, end: Substring.Index)? {
        var search = text
        while let found = search.range(of: "<" + name) {
            let after = search[found.upperBound...]
            guard let next = after.first else { return nil }
            if next == ">" || next == "/" || next.isWhitespace {
                guard let close = after.firstIndex(of: ">") else { return nil }
                return (search[found.lowerBound...close], search.index(after: close))
            }
            search = after
        }
        return nil
    }

    private static func attribute(_ name: String, in tag: Substring) -> String? {
        for quote in ["\"", "'"] {
            guard let start = tag.range(of: " \(name)=\(quote)") else { continue }
            let value = tag[start.upperBound...]
            if let end = value.firstIndex(of: Character(quote)) { return String(value[..<end]) }
        }
        return nil
    }

    private static func stateWord(in inner: Substring) -> String? {
        guard let open = startTag(named: "state", in: inner),
              let end = inner[open.end...].firstIndex(of: "<") else { return nil }
        let word = inner[open.end..<end].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return knownStates.contains(word) ? word : nil
    }

    /// The dialog states of RFC 4235. Anything else is dropped rather than shown.
    static let knownStates: Set<String> = ["trying", "proceeding", "early", "confirmed", "terminated"]
}

/// The calls currently announced on the line, kept up to date from `dialog` notifications.
struct LineCallTracker {
    private(set) var calls: [LineCall] = []

    /// Applies one notification. Returns true when the list changed.
    @discardableResult
    mutating func apply(_ info: DialogInfo, now: Date = Date()) -> Bool {
        let before = calls
        var known = Dictionary(uniqueKeysWithValues: calls.map { ($0.id, $0) })
        if info.isFull { known = known.filter { id, _ in info.entries.contains { $0.id == id } } }
        for entry in info.entries {
            if entry.state == "terminated" {
                known[entry.id] = nil
            } else if var call = known[entry.id] {
                call.state = entry.state
                if entry.direction != .unknown { call.direction = entry.direction }
                known[entry.id] = call
            } else {
                known[entry.id] = LineCall(id: entry.id, direction: entry.direction, state: entry.state, since: now)
            }
        }
        calls = known.values.sorted { ($0.since, $0.id) < ($1.since, $1.id) }
        return calls != before
    }

    mutating func reset() { calls = [] }
}
