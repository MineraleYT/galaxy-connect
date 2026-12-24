import Foundation

/// Phone numbers as people type them and as networks write them.
public enum PhoneNumber {
    /// A number without spaces, dots, dashes or brackets, with `+` for a leading `00`. Nil for anything that is not
    /// a number that can be texted: letters are refused, not dropped, or a typo would reach someone else.
    public static func normalized(_ text: String) -> String? {
        var digits = ""
        var plus = false
        for character in text.trimmingCharacters(in: .whitespacesAndNewlines) {
            if let value = character.wholeNumberValue, (0...9).contains(value) {
                digits += String(value)
            } else if character == "+", digits.isEmpty, !plus {
                plus = true
            } else if !character.isWhitespace, !"-–.()/\u{202A}\u{202C}".contains(character) {
                return nil
            }
        }
        if !plus, digits.hasPrefix("00") { plus = true; digits.removeFirst(2) }
        guard !digits.isEmpty else { return nil }
        return (plus ? "+" : "") + digits
    }

    /// Whether `national` (as written inside a country) is the `international` number (`+…`), both normalized.
    /// Short numbers never match: they are service numbers.
    static func matches(national: String, international: String) -> Bool {
        guard international.hasPrefix("+"), !national.hasPrefix("+") else { return false }
        let local = national.drop { $0 == "0" }
        // What comes before is the country code (and, in Italy, the 0 of a landline).
        return local.count >= 8 && international.hasSuffix(local) && international.count - 1 - local.count <= 4
    }
}

/// One text, as the Mac shows it.
public struct StoredText: Identifiable, Equatable, Sendable {
    /// The store's object, or the correlation tag of a text without one.
    public let id: String
    public let incoming: Bool
    /// The other person's number, or a name for senders that use one.
    public let party: String
    public let body: String
    public let date: Date
    public let flags: [String]
    /// An MMS: its pictures and files stay on the phone.
    public let isMultimedia: Bool

    public init(id: String, incoming: Bool, party: String, body: String, date: Date, flags: [String], isMultimedia: Bool) {
        self.id = id
        self.incoming = incoming
        self.party = party
        self.body = body
        self.date = date
        self.flags = flags
        self.isMultimedia = isMultimedia
    }

    public var isPending: Bool { flags.contains("\\Pending") }
    public var isDelivered: Bool { flags.contains("\\Delivered") }
    /// Read on the phone.
    public var isSeen: Bool { flags.contains("\\Seen") }
}

/// The texts read so far, by conversation. Memory only.
public struct TextInbox: Equatable, Sendable {
    /// All texts with one number, oldest first.
    public struct Conversation: Identifiable, Equatable, Sendable {
        public var id: String { party }
        public let party: String
        public let texts: [StoredText]
        public let unread: Int
        public var last: StoredText? { texts.last }
    }

    /// Newest first.
    public private(set) var conversations: [Conversation] = []
    /// The line's own number, learned from incoming texts (their recipient).
    public private(set) var ownNumber: String?

    private var texts: [String: StoredText] = [:]
    private var unread: Set<String> = []
    /// Texts sent from this Mac, by correlation tag: the store's copy takes the place of the local one.
    private var sent: [String: String] = [:]

    public init() {}

    /// The oldest text the phone has not confirmed yet, sent after `date`.
    public func oldestPending(after date: Date) -> Date? {
        texts.values.lazy.filter { $0.isPending && !$0.incoming && $0.date > date }.map(\.date).min()
    }

    /// Adds or updates texts. With `announce`, new incoming ones count as unread (unless already read on
    /// the phone, or in the conversation `open`), and are returned.
    @discardableResult
    public mutating func merge(_ found: [TextMessage], announce: Bool, open: String? = nil, now: Date = Date()) -> [StoredText] {
        var changed = false
        var arrived: [StoredText] = []
        for message in found {
            guard let direction = message.direction, ["pager-message", "multimedia-message"].contains(message.context) else { continue }
            let incoming = direction == .incoming, multimedia = message.context == "multimedia-message"
            guard let party = (incoming ? message.from : message.to).first else { continue }
            let id = Self.id(message.resourceURL, message.correlationTag)
            guard !id.isEmpty else { continue }
            // A group MMS has other people among its recipients.
            if incoming, ownNumber == nil, !multimedia, message.to.count == 1 { ownNumber = message.to[0] }
            let known = texts[id]
            let text = StoredText(id: id, incoming: incoming, party: PhoneNumber.normalized(party) ?? party, body: message.text,
                                  date: message.date ?? known?.date ?? now, flags: message.flags, isMultimedia: multimedia)
            if text.isSeen, unread.remove(id) != nil { changed = true }
            guard known != text else { continue }
            if !incoming, let local = sent[message.correlationTag], local != id { texts[local] = nil }
            texts[id] = text
            changed = true
            if known == nil, incoming, announce, !text.isSeen {
                unread.insert(id)
                arrived.append(text)
            }
        }
        if changed { rebuild() }
        if let open { markRead(open) }
        return arrived.sorted { $0.date < $1.date }
    }

    /// A text this Mac just handed to the store, shown at once. Returns its conversation.
    @discardableResult
    public mutating func add(sent text: SentText, body: String, to number: String, date: Date = Date()) -> String {
        add(id: Self.id(text.resourceURL, text.correlationTag), tag: text.correlationTag, body: body, to: number, date: date)
    }

    @discardableResult
    mutating func add(id: String, tag: String, body: String, to number: String, date: Date) -> String {
        // A read can bring the store's copy before the answer to the request.
        if texts[id] == nil {
            sent[tag] = id
            texts[id] = StoredText(id: id, incoming: false, party: number, body: body, date: date, flags: ["\\Pending"], isMultimedia: false)
            rebuild()
        }
        return conversation(for: number)
    }

    /// The conversation a number belongs to, however it is written; the number itself if there is none yet.
    public func conversation(for number: String) -> String {
        if conversations.contains(where: { $0.party == number }) { return number }
        let same = conversations.map(\.party).filter {
            PhoneNumber.matches(national: number, international: $0) || PhoneNumber.matches(national: $0, international: number)
        }
        return same.count == 1 ? same[0] : number
    }

    public mutating func markRead(_ party: String) {
        guard let shown = conversations.first(where: { $0.party == party }), shown.unread > 0 else { return }
        unread.subtract(shown.texts.map(\.id))
        rebuild()
    }

    /// Replaces everything with made-up texts (demo mode).
    public mutating func load(_ examples: [StoredText], unread ids: Set<String> = []) {
        texts = Dictionary(examples.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        unread = ids
        rebuild()
    }

    /// The last part of the object's URL: the same object can come with another API version in its path.
    private static func id(_ url: URL?, _ tag: String) -> String {
        guard let last = url?.lastPathComponent, !last.isEmpty, last != "/" else { return tag }
        return last
    }

    private mutating func rebuild() {
        // The same person can be there with and without the country code: one conversation, under the full number.
        // If a number fits two countries it stays on its own.
        let parties = Set(texts.values.map(\.party))
        var full: [String: String] = [:]
        for party in parties where !party.hasPrefix("+") {
            let matches = parties.filter { PhoneNumber.matches(national: party, international: $0) }
            if matches.count == 1 { full[party] = matches.first }
        }
        conversations = Dictionary(grouping: texts.values) { full[$0.party] ?? $0.party }.map { party, texts in
            Conversation(party: party, texts: texts.sorted { ($0.date, $0.id) < ($1.date, $1.id) },
                         unread: texts.count { unread.contains($0.id) })
        }.sorted { ($0.last?.date ?? .distantPast, $0.party) > ($1.last?.date ?? .distantPast, $1.party) }
    }
}

/// Which texts to ask the store for, and when. The store is asked by date, and dates are not in order: the phone
/// can upload a text minutes after it came (it had no data), the Mac's clock can be ahead, and a text the phone
/// sends later changes its flags, not necessarily its date. So each read goes back a little, and now and then a lot.
public struct TextSync: Sendable {
    /// How far back the first read goes.
    public static let history: TimeInterval = 14 * 86400
    static let overlap: TimeInterval = 600
    static let wideEvery: TimeInterval = 600
    static let wide: TimeInterval = 86400
    /// How long every read reaches back to a text the phone has not sent yet.
    static let pending: TimeInterval = 3600
    static let interval = 5

    private var lastRead: Date?
    private var lastWide = Date.distantPast
    private var failures = 0
    private var refusals = 0

    public init() {}

    /// No read has worked yet.
    public var isFirst: Bool { lastRead == nil }

    /// The date to read from. `oldestPending`: see `TextInbox.oldestPending`.
    public func start(now: Date, inbox: TextInbox) -> Date {
        guard let lastRead else { return now.addingTimeInterval(-Self.history) }
        let last = min(lastRead, now) // the clock may have been set back
        if isWideDue(now) { return last.addingTimeInterval(-Self.wide) }
        let recent = last.addingTimeInterval(-Self.overlap)
        guard let waiting = inbox.oldestPending(after: now.addingTimeInterval(-Self.pending)) else { return recent }
        return min(recent, waiting.addingTimeInterval(-60))
    }

    private func isWideDue(_ now: Date) -> Bool {
        let elapsed = now.timeIntervalSince(lastWide)
        return elapsed >= Self.wideEvery || elapsed < 0
    }

    /// A read that began at `started` worked.
    public mutating func succeeded(started: Date) {
        if isWideDue(started) { lastWide = started }
        lastRead = started
        failures = 0
        refusals = 0
    }

    /// Returns whether to give up: nothing worked from the start, or Samsung keeps saying no even with a new
    /// token (the sign-in expired). Anything else, like no network, is worth waiting for.
    public mutating func failed(_ error: Error) -> Bool {
        failures += 1
        switch error {
        case GalaxyError.rejected: refusals += 1
        case let error as SamsungHTTPError where CallingTokenPolicy.shouldRetryWithNewToken(status: error.status): refusals += 1
        default: refusals = 0
        }
        return refusals >= 3 || (isFirst && failures >= 3)
    }

    /// Pause before the next read: a few seconds, up to a minute while reads fail.
    public var pause: Duration {
        .seconds(failures == 0 ? Self.interval : min(60, Self.interval << min(failures, 4)))
    }
}
