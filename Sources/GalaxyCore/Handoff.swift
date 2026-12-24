import Foundation

/// Handler 3: "continue apps". The device announces the app in the foreground
/// in its context (BLE advertisements and the extended context of commands),
/// LTV type 2: `03 <event sequence> <app> <version>`; the version grows with
/// every change. Nothing else is sent until this computer asks:
///
/// - `GET_DATA`, command 1 request `[app]` → response `[app, result] + UTF-8 data`,
///   result 1 ok, 2 no data, 4 unknown app;
/// - `DATA_RECEIVED`, command 2 event `[app]`, acknowledges the data.
public enum Handoff {
    public static let handler: UInt64 = 3
    static let getDataCommand: UInt64 = 1
    static let dataReceivedCommand: UInt64 = 2
    /// LTV type of handler events in a context, and this handler's tag in them.
    static let eventType: UInt8 = 2

    public enum App {
        public static let samsungInternet: UInt8 = 1
        public static let samsungNotes: UInt8 = 2
        public static let samsungInternetBeta: UInt8 = 3
        /// Codes from 0x81 belong to third-party apps.
        public static let firstThirdParty: UInt8 = 0x81

        /// Apps whose data is a web page this computer can open.
        public static func isBrowser(_ app: UInt8) -> Bool { app == samsungInternet || app == samsungInternetBeta }
    }

    /// A continuable app the device announces.
    public struct Announcement: Equatable, Sendable {
        public let sequence: UInt8
        public let app: UInt8
        public let version: UInt8

        public init(sequence: UInt8, app: UInt8, version: UInt8) {
            self.sequence = sequence
            self.app = app
            self.version = version
        }

        /// Whether this one comes shortly before `other`. The sequence decides, and the version when it is the
        /// same. Versions start over after 15 (seen on One UI 8). Farther back, or another app under the same
        /// sequence, is not an order that can be told: a count that restarted, a real change.
        func precedes(_ other: Announcement) -> Bool {
            let behind = other.sequence &- sequence
            if behind != 0 { return behind <= 8 }
            return app == other.app && (1...8).contains((other.version &- version) & 15)
        }
    }

    /// What a context says about handoff: `nil` when it is not a readable context,
    /// `.some(nil)` when the device announces nothing.
    public static func announcement(in context: Data) -> Announcement?? {
        let raw = [UInt8](context)
        guard raw.count >= 16, raw[13] & 0x0F == 1 else { return nil }
        let start = Int(raw[14]), length = Int(raw[15])
        guard start >= 16, start <= raw.count, length <= raw.count - start else { return nil }
        var i = start
        while i < start + length {
            let count = Int(raw[i] >> 4), type = raw[i] & 0x0F
            i += 1
            guard count > 0, count <= start + length - i else { return nil }
            if type == eventType, count == 4, UInt64(raw[i]) == handler, raw[i + 2] != 0 {
                return .some(Announcement(sequence: raw[i + 1], app: raw[i + 2], version: raw[i + 3]))
            }
            i += count
        }
        return .some(nil)
    }

    public static func getData(app: UInt8) -> Command {
        Command(id: getDataCommand, kind: .request, payload: Data([app]))
    }

    public static func dataReceived(app: UInt8) -> Command {
        Command(id: dataReceivedCommand, kind: .event, payload: Data([app]))
    }

    public enum Result: Equatable, Sendable {
        case ok(Data)
        case noData
        case unknownApp
        case failed(UInt8)
    }

    public struct Reply: Equatable, Sendable {
        public let app: UInt8
        public let result: Result
    }

    /// A `GET_DATA` response.
    public static func reply(handler: UInt64, command: Command) -> Reply? {
        guard handler == Self.handler, command.id == getDataCommand, command.kind == Command.Kind.response.rawValue else { return nil }
        let bytes = [UInt8](command.payload)
        guard bytes.count >= 2 else { return nil }
        let result: Result = switch bytes[1] {
        case 1: .ok(Data(bytes.dropFirst(2)))
        case 2: .noData
        case 4: .unknownApp
        default: .failed(bytes[1])
        }
        return Reply(app: bytes[0], result: result)
    }

    /// The page a browser's data points to: only `http` and `https` URLs with a host.
    ///
    /// Samsung Internet (One UI 8) answers JSON: `handoffDataType` 1,
    /// `handoffDataUrl`, and `handoffDataWebState`, itself JSON
    /// (`web_state.current_url`, the scroll position and the text in view).
    /// A bare URL is accepted too.
    public static func webPage(_ data: Data) -> URL? {
        guard data.count <= 262_144 else { return nil }
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let text = object["handoffDataUrl"] as? String, let url = webURL(text) { return url }
            let state = (object["handoffDataWebState"] as? String).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [String: Any]
            let current = (state?["web_state"] as? [String: Any])?["current_url"] as? String
            return current.flatMap(webURL)
        }
        return webURL(String(decoding: data, as: UTF8.self))
    }

    static func webURL(_ raw: String) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        guard !text.isEmpty, text.utf8.count <= 16_384, !text.contains(where: \.isWhitespace),
              let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host(), !host.isEmpty else { return nil }
        return url
    }
}

/// Follows a device's handoff announcements and decides when a suggestion
/// appears or goes away. Pure state: feed it contexts and the clock.
public struct HandoffTracker: Sendable {
    public enum Change: Equatable, Sendable {
        case offer(Handoff.Announcement)
        case withdraw
    }

    /// An announcement missing from this many seconds of contexts is gone
    /// (advertisements sometimes lag behind or skip an item).
    public static let absenceGrace: TimeInterval = 4
    /// Without any context confirming it for this long, the suggestion is stale.
    public static let staleAfter: TimeInterval = 120
    /// For this long after a new announcement, older ones are advertisements still going around: seen
    /// alternating with the new one for 1.6 s. Past it they are believed, in case the count did restart.
    public static let supersededFor: TimeInterval = 10

    public private(set) var current: Handoff.Announcement?
    private var lastSeen = Date.distantPast
    /// When `current` was first heard.
    private var offeredAt = Date.distantPast
    private var missingSince: Date?

    public init() {}

    /// A context from the device. Returns a change for the suggestion, if any.
    public mutating func observe(_ context: Data, now: Date = Date()) -> Change? {
        guard let parsed = Handoff.announcement(in: context) else { return nil }
        guard let announcement = parsed else {
            if current != nil, missingSince == nil { missingSince = now }
            return expire(now: now)
        }
        if let current, announcement.precedes(current), now.timeIntervalSince(offeredAt) < Self.supersededFor {
            return expire(now: now)
        }
        missingSince = nil
        lastSeen = now
        guard announcement != current else { return nil }
        // The event sequence moves when the app changes; the version when its content does.
        current = announcement
        offeredAt = now
        return .offer(announcement)
    }

    /// Call now and then: withdraws a suggestion that stopped being announced or went stale.
    public mutating func expire(now: Date = Date()) -> Change? {
        guard current != nil else { return nil }
        let missing = missingSince.map { now.timeIntervalSince($0) >= Self.absenceGrace } ?? false
        guard missing || now.timeIntervalSince(lastSeen) >= Self.staleAfter else { return nil }
        reset()
        return .withdraw
    }

    public mutating func reset() {
        current = nil
        missingSince = nil
        lastSeen = .distantPast
        offeredAt = .distantPast
    }
}

/// The page a device offers, and what to show for it while its URL is on the way.
///
/// When the device moves to another page the previous one stays on screen until the new one arrives,
/// so its domain does not blink. It is only shown: while it is, nothing can be opened.
public struct OfferedPage: Equatable, Sendable {
    /// How long the previous page may stay on screen without news of the new one.
    public static let previousLifetime: TimeInterval = 2

    public private(set) var announcement: Handoff.Announcement
    /// The page of `announcement`, once the device sent it.
    public private(set) var page: URL?
    private var previous: URL?

    public init(announcement: Handoff.Announcement, page: URL? = nil) {
        self.announcement = announcement
        self.page = page
    }

    /// The previous page is on screen, waiting for the new one.
    public var isChanging: Bool { page == nil && previous != nil }

    /// The domain to show, without "www.": nil when no page is known.
    public var domain: String? {
        guard let host = (page ?? previous)?.host(percentEncoded: false) else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// The device moved to another page. A page of another app is not kept.
    public mutating func announce(_ next: Handoff.Announcement) {
        guard next != announcement else { return }
        previous = next.app == announcement.app ? page ?? previous : nil
        page = nil
        announcement = next
    }

    /// The page of `announcement` arrived. Ignored when the device has moved on since.
    public mutating func loaded(_ url: URL, for announcement: Handoff.Announcement) {
        guard announcement == self.announcement else { return }
        page = url
        previous = nil
    }

    /// The page of `announcement` did not arrive, or not in time: stops showing the previous one.
    public mutating func forgetPrevious(for announcement: Handoff.Announcement) {
        if announcement == self.announcement { previous = nil }
    }
}

/// The last page opened here from each device. After a reconnection the device announces the page it
/// still has open: without this it would be offered again.
///
/// Announcements are told apart by sequence, app and version, one byte each. An older one can still be
/// heard after a newer one (advertisements lag), so the memory lasts until another page is opened.
public struct OpenedPages: Sendable {
    private var last: [String: Handoff.Announcement] = [:]

    public init() {}

    public mutating func opened(_ announcement: Handoff.Announcement, from device: String) { last[device] = announcement }

    public func contains(_ announcement: Handoff.Announcement, from device: String) -> Bool { last[device] == announcement }
}
