import Foundation
import GalaxyCore

/// Texts (SMS) on this Mac, through the phone. Nothing happens without an explicit click: texts are turned
/// on from the Messages page, and a text leaves only with the Send button.
/// - On: adds texts to this Mac's device on the line (`CMCEnrollment`), then reads Samsung's message
///   store every few seconds while the app is open. Samsung pushes new texts to phones and tablets
///   through Firebase only, so the Mac asks.
/// - Sending: the text goes to the store and the phone sends it as an SMS.
/// Texts are kept in memory only: numbers and texts are never written to disk.
@MainActor @Observable
final class TextsController {
    enum Phase: Equatable {
        case idle
        case running
        case failed(String)
    }

    /// One text, as the Mac shows it.
    struct Text: Identifiable, Equatable {
        /// The store's object URL, or the correlation tag of a text this Mac just sent.
        let id: String
        let incoming: Bool
        /// The other person's number.
        let party: String
        let body: String
        let date: Date
        var flags: [String]

        var isPending: Bool { flags.contains("\\Pending") }
        var isDelivered: Bool { flags.contains("\\Delivered") }
    }

    /// All texts with one number, oldest first.
    struct Conversation: Identifiable, Equatable {
        var id: String { party }
        let party: String
        let texts: [Text]
        var last: Text? { texts.last }
    }

    private(set) var phase: Phase = .idle
    /// True once texts are on and the first read of the store is done.
    private(set) var isOn = false
    /// The last successful read of the store.
    private(set) var lastSync: Date?
    /// The store couldn't be read for a while; the Mac keeps trying.
    private(set) var syncError: String?
    private(set) var conversations: [Conversation] = []
    /// Incoming texts that arrived while their conversation was not open, by number.
    private(set) var unread: [String: Int] = [:]
    /// The conversation shown on the Messages page; nil shows the list.
    var openParty: String? {
        didSet { if let openParty { unread[openParty] = nil } }
    }
    private(set) var sending = false
    private(set) var sendError: String?

    /// Brings the main window forward on the Messages page (a notification was clicked).
    @ObservationIgnored var onShow: (() -> Void)?

    @ObservationIgnored private let account: SamsungAccount
    @ObservationIgnored private let enrollment: CMCEnrollment
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var device: TextDeviceContext?
    @ObservationIgnored private var texts: [String: Text] = [:]
    /// The line's own number, learned from incoming texts (their recipient). Sent as `From`.
    @ObservationIgnored private var ownNumber: String?
    @ObservationIgnored private var isDemo = false

    /// How far back the first read goes.
    static let history: TimeInterval = 14 * 86400
    /// Pause between two reads of the store.
    static let interval: Duration = .seconds(5)

    /// Whether a text that arrives posts a notification: on unless turned off (`Prefs.notifyTexts`).
    static var notifies: Bool { UserDefaults.standard.object(forKey: Prefs.notifyTexts) as? Bool ?? true }

    init(account: SamsungAccount, enrollment: CMCEnrollment) {
        self.account = account
        self.enrollment = enrollment
    }

    var isRunning: Bool { phase == .running }

    func turnOn() {
        guard !isDemo else { isOn = true; return }
        guard !isRunning else { return }
        phase = .running
        syncError = nil
        sendError = nil
        if Self.notifies { Notifier.requestPermission() }
        task = Task { await run() }
    }

    /// Turns texts off: stops reading, takes texts off this Mac's device and forgets every text.
    func cancel() {
        guard !isDemo else { isOn = false; return }
        task?.cancel()
    }

    private func run() async {
        var failure: Error?
        do {
            let calling = try await enrollment.enable(.texts) { text in Log.texts.info("\(text, privacy: .public)") }
            guard let device = TextDeviceContext(calling: calling) else {
                throw GalaxyError.rejected(String(localized: "Samsung non offre i messaggi su altri dispositivi per questa linea."))
            }
            self.device = device
            try await poll()
        } catch {
            failure = error
        }
        // The task may have been cancelled to stop it: the cleanup must run in a task that is not.
        await Task { @MainActor in
            do { try await self.enrollment.disable(.texts) } catch {
                Log.texts.error("Texts cleanup failed: \(LoggableError.describe(error), privacy: .public)")
            }
        }.value
        device = nil
        isOn = false
        lastSync = nil
        texts = [:]
        conversations = []
        unread = [:]
        openParty = nil
        if let failure, !(failure is CancellationError) {
            Log.texts.error("Texts stopped: \(LoggableError.describe(failure), privacy: .public)")
            phase = .failed(String(describing: failure))
        } else {
            phase = .idle
        }
    }

    /// Reads the store until cancelled. Failures are retried with a growing pause; only a refused
    /// sign-in ends texts.
    private func poll() async throws {
        var since = Date.now.addingTimeInterval(-Self.history)
        var first = true
        var failures = 0
        while !Task.isCancelled {
            let started = Date.now
            do {
                let found = try await read(since: since)
                merge(found, announce: !first)
                // Overlap the next read a little: the store dates a change when it was made, and a text
                // stored while this read ran would otherwise fall between two reads.
                since = started.addingTimeInterval(-60)
                lastSync = .now
                syncError = nil
                failures = 0
                if first { first = false; isOn = true }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failures += 1
                Log.texts.error("Texts read failed: \(LoggableError.describe(error), privacy: .public)")
                if first, failures >= 3 { throw error }
                syncError = String(describing: error)
            }
            let pause: Duration = failures == 0 ? Self.interval : .seconds(min(60, 5 * (1 << min(failures, 4))))
            try await Task.sleep(for: pause)
        }
        throw CancellationError()
    }

    /// One read, with a new token once if Samsung refuses the current one.
    private func read(since date: Date) async throws -> [TextMessage] {
        guard let device else { throw CancellationError() }
        do {
            return try await account.texts(since: date, in: device)
        } catch let error as SamsungHTTPError where CallingTokenPolicy.shouldRetryWithNewToken(status: error.status) {
            let calling = try await account.callingContext(forceRefresh: true)
            guard let fresh = TextDeviceContext(calling: calling) else { throw error }
            self.device = fresh
            return try await account.texts(since: date, in: fresh)
        }
    }

    private func merge(_ found: [TextMessage], announce: Bool) {
        var changed = false
        for message in found where message.context == "pager-message" {
            guard let direction = message.direction else { continue }
            let incoming = direction == .incoming
            guard let party = (incoming ? message.from : message.to).first else { continue }
            if incoming, ownNumber == nil { ownNumber = message.to.first }
            let id = message.resourceURL?.absoluteString ?? message.correlationTag
            guard !id.isEmpty else { continue }
            let text = Text(id: id, incoming: incoming, party: party, body: message.text, date: message.date ?? .now,
                            flags: message.flags)
            if let known = texts[id] {
                if known != text { texts[id] = text; changed = true }
                continue
            }
            texts[id] = text
            changed = true
            if incoming, announce {
                if openParty != party { unread[party, default: 0] += 1 }
                if Self.notifies {
                    Notifier.post(title: String(localized: "Messaggio da \(party)"), body: text.body)
                }
            }
        }
        if changed { rebuild() }
    }

    private func rebuild() {
        let byParty = Dictionary(grouping: texts.values, by: \.party)
        conversations = byParty.map { Conversation(party: $0.key, texts: $0.value.sorted { $0.date < $1.date }) }
            .sorted { ($0.last?.date ?? .distantPast) > ($1.last?.date ?? .distantPast) }
    }

    /// Asks the phone to send `body` to `number` as an SMS. The text shows at once as pending.
    func send(_ body: String, to number: String) {
        let body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let number = Self.normalized(number)
        guard !body.isEmpty, !number.isEmpty, !sending else { return }
        sendError = nil
        guard !isDemo else {
            texts[UUID().uuidString] = Text(id: UUID().uuidString, incoming: false, party: number, body: body, date: .now,
                                            flags: ["\\Delivered"])
            rebuild()
            openParty = number
            return
        }
        guard let device else { return }
        sending = true
        Task {
            defer { sending = false }
            do {
                // The store's URL for the text is the id its copy comes back with in the next read.
                let stored = try await account.sendText(body, to: number, from: ownNumber, in: device)
                let id = stored?.absoluteString ?? UUID().uuidString
                if texts[id] == nil {
                    texts[id] = Text(id: id, incoming: false, party: number, body: body, date: .now, flags: ["\\Pending"])
                    rebuild()
                }
                openParty = number
            } catch {
                Log.texts.error("Send failed: \(LoggableError.describe(error), privacy: .public)")
                sendError = String(describing: error)
            }
        }
    }

    /// A number as typed, without spaces, dashes or brackets; a leading + is kept.
    static func normalized(_ number: String) -> String {
        let trimmed = number.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = trimmed.filter(\.isNumber)
        return trimmed.hasPrefix("+") ? "+" + digits : digits
    }

    /// Example state for screenshots only (GALAXY_CONNECT_DEMO=1); nothing reaches Samsung.
    func loadDemo() {
        isDemo = true
        isOn = true
        lastSync = .now
        // Fictional 555 numbers and texts that read the same in every language.
        let samples: [(String, Bool, String, TimeInterval)] = [
            ("+12025550143", true, "20:00? 🍕", -3 * 3600),
            ("+12025550143", false, "OK 👍", -3 * 3600 + 120),
            ("+12025550178", true, "📦 ✅", -26 * 3600),
        ]
        for (index, sample) in samples.enumerated() {
            let id = "demo-\(index)"
            texts[id] = Text(id: id, incoming: sample.1, party: sample.0, body: sample.2,
                             date: .now.addingTimeInterval(sample.3), flags: [sample.1 ? "\\Seen" : "\\Delivered"])
        }
        rebuild()
    }
}
