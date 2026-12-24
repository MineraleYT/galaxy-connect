import Foundation
import GalaxyCore

/// Texts (SMS) on this Mac, through the phone. Nothing happens without an explicit click: texts are turned
/// on from the Messages page (and then stay on across launches, until turned off), and a text leaves only with the Send button.
/// - On: adds texts to this Mac's device on the line (`CMCEnrollment`), then reads Samsung's message
///   store every few seconds while the app is open. Samsung pushes new texts to phones and tablets
///   through Firebase only, so the Mac asks.
/// - Sending: the text goes to the store and the phone sends it as an SMS.
/// Texts are kept in memory only: the app never writes numbers and texts to disk.
@MainActor @Observable
final class TextsController {
    enum Phase: Equatable {
        case idle
        case running
        /// Turned off: the Mac is taking texts off its device on the line.
        case stopping
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    /// The switch, as the user left it. It stays on through errors and while there is no network.
    private(set) var isWanted: Bool
    /// True once texts are on and the first read of the store is done.
    private(set) var isOn = false
    /// The last successful read of the store, to the minute: reads that find nothing must not redraw the page.
    private(set) var lastSync: Date?
    /// The store couldn't be read for a while; the Mac keeps trying.
    private(set) var syncError: String?
    private(set) var inbox = TextInbox()
    /// The conversation opened on the Messages page; nil shows the list.
    private(set) var openParty: String?
    /// Whether that conversation is on screen: only then are its new texts read.
    private var isShowing = false
    private(set) var sending = false
    private(set) var sendError: String?

    /// Brings the main window forward on the Messages page (a notification was clicked).
    @ObservationIgnored var onShow: (() -> Void)?

    /// The name the user gave a number, if any: the same contacts that name the callers.
    @ObservationIgnored var contactName: (_ number: String) -> String? = { _ in nil }

    /// Who a conversation is with, to show: the contact's name, else the number or the name the sender uses.
    func title(for party: String) -> String {
        // A sender with a name is never looked up: the digits in it are not a phone number.
        guard PhoneNumber.normalized(party) != nil else { return party }
        return contactName(party) ?? party
    }

    @ObservationIgnored private let account: SamsungAccount
    @ObservationIgnored private let enrollment: CMCEnrollment
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Set while texts are on. Its token is renewed by reads and sends.
    @ObservationIgnored private var device: TextDeviceContext?
    /// Bumped when texts are turned off: a send still under way must not bring a text back.
    @ObservationIgnored private var run = 0
    @ObservationIgnored private var isDemo = false

    /// Whether a text that arrives posts a notification: on unless turned off (`Prefs.notifyTexts`).
    static var notifies: Bool { UserDefaults.standard.object(forKey: Prefs.notifyTexts) as? Bool ?? true }

    init(account: SamsungAccount, enrollment: CMCEnrollment) {
        self.account = account
        self.enrollment = enrollment
        isWanted = enrollment.switches[.texts]
        Notifier.onTextOpened = { [weak self] party in
            guard let self, self.isOn else { return }
            self.open(party)
            self.onShow?()
        }
    }

    var isRunning: Bool { phase == .running }

    func turnOn() {
        setWanted(true)
        guard !isDemo else { isOn = true; return }
        if Self.notifies { Notifier.requestPermission() }
        start()
    }

    /// At launch: on again if they were. Asks for no permission, nobody clicked.
    func resume() {
        guard !isDemo, isWanted else { return }
        start()
    }

    private func start() {
        // Still turning off: `start` runs again at the end of that.
        guard !isRunning, phase != .stopping else { return }
        phase = .running
        syncError = nil
        sendError = nil
        task = Task { await work() }
    }

    private func setWanted(_ on: Bool) {
        isWanted = on
        enrollment.switches[.texts] = on
    }

    /// Turns texts off for good: the user did, signed out or reset the preferences. Forgets every text at
    /// once, then takes texts off this Mac's device.
    func cancel() {
        setWanted(false)
        guard !isDemo else { isOn = false; return }
        guard isRunning else {
            if phase != .stopping { phase = .idle }
            return
        }
        phase = .stopping
        forget()
        task?.cancel()
    }

    private func forget() {
        run += 1
        device = nil
        isOn = false
        lastSync = nil
        syncError = nil
        sendError = nil
        sending = false
        inbox = TextInbox()
        openParty = nil
        Notifier.removeTexts()
    }

    private func work() async {
        var failure: Error?
        do {
            let pacer = ReconnectPacer()
            let network = watchNetwork { pacer.networkReturned() }
            defer { network.cancel() }
            let calling = try await enrollment.connect(.texts, pacer: pacer, onRetry: { error in
                Log.texts.error("Enrollment failed, trying again: \(LoggableError.describe(error), privacy: .public)")
            }) { text in Log.texts.info("\(text, privacy: .public)") }
            guard let device = TextDeviceContext(calling: calling) else {
                throw GalaxyError.rejected(String(localized: "Samsung non offre i messaggi su altri dispositivi per questa linea."))
            }
            self.device = device
            try await poll()
        } catch {
            failure = error
        }
        // Turned off meanwhile: whatever the interrupted request says is not a failure.
        if Task.isCancelled || failure is CancellationError { failure = nil }
        if phase == .running {
            phase = .stopping
            forget()
        }
        // The task may have been cancelled to stop it: the cleanup must run in a task that is not.
        await Task { @MainActor in
            do {
                try await self.enrollment.disable(.texts)
                Log.texts.info("Texts off")
            } catch {
                Log.texts.error("Texts cleanup failed: \(LoggableError.describe(error), privacy: .public)")
            }
        }.value
        if let failure {
            Log.texts.error("Texts stopped: \(LoggableError.describe(failure), privacy: .public)")
            phase = .failed(String(describing: failure))
        } else {
            phase = .idle
            if Task.isCancelled, isWanted { start() } // turned on again meanwhile
        }
    }

    /// Reads the store until cancelled. Failures are retried with a growing pause (`TextSync`).
    private func poll() async throws {
        var sync = TextSync()
        while true {
            try Task.checkCancellation()
            guard let device else { throw CancellationError() }
            let started = Date.now
            do {
                let (found, current) = try await account.texts(since: sync.start(now: started, inbox: inbox), in: device)
                try Task.checkCancellation()
                use(current)
                merge(found, announce: !sync.isFirst)
                sync.succeeded(started: started)
                if lastSync.map({ !Calendar.current.isDate($0, equalTo: started, toGranularity: .minute) }) ?? true { lastSync = started }
                if syncError != nil { syncError = nil }
                if !isOn { isOn = true }
            } catch {
                try Task.checkCancellation()
                Log.texts.error("Texts read failed: \(LoggableError.describe(error), privacy: .public)")
                if sync.failed(error) { throw error }
                syncError = String(describing: error)
            }
            try await Task.sleep(for: sync.pause)
        }
    }

    /// Keeps a renewed token, also for taking the device off the line later.
    private func use(_ current: TextDeviceContext) {
        device = current
        enrollment.adopt(current.calling)
    }

    private func merge(_ found: [TextMessage], announce: Bool) {
        var updated = inbox
        let arrived = updated.merge(found, announce: announce, open: isShowing ? openParty : nil)
        if updated != inbox { inbox = updated }
        // The open conversation can move under the number with its country code.
        if let openParty {
            let party = inbox.conversation(for: openParty)
            if party != openParty { self.openParty = party }
        }
        guard Self.notifies else { return }
        for text in arrived {
            let party = inbox.conversation(for: text.party)
            Notifier.postText(id: text.id, party: party, title: String(localized: "Messaggio da \(title(for: party))"),
                              body: text.body.isEmpty && text.isMultimedia ? String(localized: "MMS: aprilo sul telefono") : text.body)
        }
    }

    // MARK: Conversations

    /// Opens the conversation with a number, new or not.
    func open(_ number: String) {
        openParty = inbox.conversation(for: number)
        sendError = nil
        if isShowing { markRead() }
    }

    func closeConversation() {
        openParty = nil
        sendError = nil
    }

    /// The user read why the last text didn't go out.
    func forgetSendError() { sendError = nil }

    /// The open conversation came on screen or left it.
    func conversationShown(_ shown: Bool) {
        isShowing = shown
        if shown { markRead() }
    }

    private func markRead() {
        guard let openParty else { return }
        inbox.markRead(openParty)
    }

    /// Asks the phone to send `body` to `number` as an SMS. The text shows at once as pending.
    /// Returns whether the store took it.
    func send(_ body: String, to number: String) async -> Bool {
        let body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let number = PhoneNumber.normalized(number), !body.isEmpty, !sending else { return false }
        sendError = nil
        guard !isDemo else {
            let sent = StoredText(id: UUID().uuidString, incoming: false, party: number, body: body, date: .now,
                                  flags: ["\\Delivered"], isMultimedia: false)
            inbox.load(inbox.conversations.flatMap(\.texts) + [sent])
            return true
        }
        guard let device else { return false }
        let run = self.run
        sending = true
        defer { if run == self.run { sending = false } }
        do {
            let sent = try await account.sendText(body, to: number, from: inbox.ownNumber, in: device)
            guard run == self.run else { return true }
            use(sent.device)
            let party = inbox.add(sent: sent, body: body, to: number)
            if openParty == number, party != number { openParty = party }
            return true
        } catch {
            Log.texts.error("Send failed: \(LoggableError.describe(error), privacy: .public)")
            if run == self.run { sendError = String(describing: error) }
            return false
        }
    }

    // MARK: Demo

    /// Example state for screenshots only (GALAXY_CONNECT_DEMO=1); nothing reaches Samsung.
    /// GALAXY_CONNECT_DEMO_TEXTS=open shows a conversation instead of the list.
    func loadDemo() {
        isDemo = true
        isWanted = true
        isOn = true
        lastSync = .now
        // Fictional 555 numbers and texts that read the same in every language.
        let samples: [(party: String, incoming: Bool, body: String, ago: TimeInterval, multimedia: Bool)] = [
            ("+12025550143", true, "🎬 20:00?", 3 * 3600, false),
            ("+12025550143", false, "OK 👍", 3 * 3600 - 120, false),
            ("+12025550143", true, "", 3 * 3600 - 600, true),
            ("+12025550143", false, "🍿🍿", 3 * 3600 - 700, false),
            ("+12025550178", true, "📦 ✅", 1200, false),
            ("Galaxy Air", true, "GA 118 · 14:35 · Gate B7", 26 * 3600, false),
        ]
        inbox.load(samples.enumerated().map { index, sample in
            StoredText(id: "demo-\(index)", incoming: sample.incoming, party: sample.party, body: sample.body,
                       date: .now.addingTimeInterval(-sample.ago), flags: [sample.incoming ? "\\Seen" : "\\Delivered"],
                       isMultimedia: sample.multimedia)
        }, unread: ["demo-4"])
        if ProcessInfo.processInfo.environment["GALAXY_CONNECT_DEMO_TEXTS"] == "open" { openParty = samples[0].party }
    }
}
