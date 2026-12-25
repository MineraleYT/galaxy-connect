import Foundation

/// Who is calling, as Samsung's CMC network presents it. The phone number travels in the From display
/// name; the SIP user part is an opaque subscriber token and is never shown.
public struct CallerID: Equatable, Sendable {
    public var number: String
    public var name: String

    public init(number: String, name: String) {
        self.number = number
        self.name = name
    }

    public var label: String {
        switch (name.isEmpty, number.isEmpty) {
        case (false, false): return "\(name) (\(number))"
        case (false, true): return name
        case (true, false): return number
        case (true, true): return ""
        }
    }

    static func from(invite: SIPMessage) -> CallerID {
        let names = ["from", "p-asserted-identity"].compactMap { invite.header($0).flatMap(displayName(of:)) }
        var number = names.lazy.compactMap(phoneNumber(from:)).first ?? ""
        if number.isEmpty {
            for header in ["p-asserted-identity", "from"] {
                guard let uri = invite.header(header).flatMap(SIPMessage.uri(of:)) else { continue }
                if uri.lowercased().hasPrefix("tel:"), let digits = phoneNumber(from: String(uri.dropFirst(4))) {
                    number = digits
                    break
                }
            }
        }
        let name = names.first { phoneNumber(from: $0) == nil && $0.lowercased() != "unknown" } ?? ""
        return CallerID(number: number, name: String(name.prefix(64)))
    }

    static func displayName(of header: String) -> String? {
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("\""), let end = trimmed.dropFirst().firstIndex(of: "\"") {
            let name = String(trimmed[trimmed.index(after: trimmed.startIndex)..<end]).trimmingCharacters(in: .whitespaces)
            return name.isEmpty ? nil : name
        }
        if let open = trimmed.firstIndex(of: "<") {
            let name = trimmed[..<open].trimmingCharacters(in: .whitespaces)
            return name.isEmpty ? nil : name
        }
        return nil
    }

    /// A dialable number (2 to 18 digits, optional +, * and #), or nil for text and opaque tokens.
    static func phoneNumber(from raw: String) -> String? {
        let allowed = CharacterSet(charactersIn: "+0123456789-(). *#")
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        let digits = trimmed.filter { $0.isNumber || "+*#".contains($0) }
        let count = digits.filter(\.isNumber).count
        return (2...18).contains(count) ? digits : nil
    }
}

/// This Mac's side of an incoming call (RFC 3261 UAS dialog) over the registrar's connection.
///
/// Samsung forks an incoming call to every device of the line. The call rings here (180, no SDP) until
/// the person answers on the Mac, declines, or the network cancels it because the call was answered
/// elsewhere or the caller hung up. Media is never started by this class: it reports plans through
/// `onMedia` and the owner runs the audio.
@MainActor public final class IncomingCall: SIPDialogHandling, Identifiable {
    public enum State: Equatable, Sendable {
        case ringing
        /// 200 OK sent, waiting for the ACK.
        case connecting
        case active
        case ending
        case ended(EndReason)
    }

    public enum EndReason: Equatable, Sendable {
        /// Answered elsewhere or the caller gave up before anyone answered here.
        case cancelled
        case declined
        case remoteHangup
        case localHangup
        case unanswered
        case transportLost
        case failed(String)
    }

    public enum MediaEvent: Equatable, Sendable {
        /// Start audio with this plan on the socket whose port was put in the answer.
        case start(CallMediaPlan)
        /// The network renegotiated the media (UPDATE). Apply the new plan to the running audio, same socket:
        /// the SRTP context must survive unless the keys changed (`CallMediaSession.update`).
        case replace(CallMediaPlan)
        /// Hold or resume (re-INVITE): our side's new direction (`sendrecv`, `sendonly`, `recvonly` or `inactive`).
        /// Both sending and receiving follow it, whatever the direction was when the call was answered.
        case direction(String)
        case stop
    }

    public nonisolated var id: String { callID }
    public nonisolated let callID: String
    public let caller: CallerID
    public let since: Date
    public private(set) var state: State = .ringing { didSet { if state != oldValue { onChange?(self) } } }
    public private(set) var onHold = false
    /// When the conversation started (the ACK of our answer).
    public private(set) var connectedAt: Date?
    public var onChange: ((IncomingCall) -> Void)?
    public var onMedia: ((MediaEvent) -> Void)?

    private let invite: SIPMessage
    private let localTag = SIPBuild.token(10)
    private let contact: String
    private let viaHost: String
    private let userAgent = "browserCall"
    private weak var dispatcher: SIPDispatcher?
    private let remoteTag: String?
    private let remoteTarget: String
    private let routeSet: [String]
    private let localHeader: String
    private let remoteHeader: String
    private var localSeq = 0
    private var remoteSeq: Int
    private var lastFinal: Data?
    private var plan: CallMediaPlan?
    private var localIP = ""
    private var localPort = 0
    private var sdpSessionID = SDP.sessionID()
    private var sdpVersion = 1
    private var ringTimer: Task<Void, Never>?
    private var ackTimer: Task<Void, Never>?
    private var byeTimer: Task<Void, Never>?
    /// Hung up here before the ACK of our 200 arrived: the BYE waits for that ACK, or for the ACK timeout
    /// (RFC 3261 15), and the 200 keeps being retransmitted meanwhile.
    private var byeAwaitsAck = false
    private var mediaStopped = false

    init(invite: SIPMessage, dispatcher: SIPDispatcher, contact: String, viaHost: String, now: Date = Date()) {
        self.invite = invite
        self.dispatcher = dispatcher
        self.contact = contact
        self.viaHost = viaHost
        callID = invite.callID ?? ""
        caller = CallerID.from(invite: invite)
        since = now
        remoteTag = invite.tag(of: "from")
        remoteSeq = invite.cseq?.number ?? 0
        remoteTarget = invite.header("contact").flatMap(SIPMessage.uri(of:)) ?? ""
        // UAS route set: Record-Route in the order received (RFC 3261 12.1.1).
        routeSet = invite.values("record-route", splitCommas: true)
        localHeader = SIPBuild.stripTag(invite.header("to") ?? "")
        remoteHeader = SIPBuild.stripTag(invite.header("from") ?? "")
    }

    public var isRinging: Bool { state == .ringing }
    public var isOver: Bool { if case .ended = state { return true }; return false }

    var requiresReliableProvisional: Bool {
        invite.values("require", splitCommas: true).contains { $0.lowercased() == "100rel" }
    }

    // MARK: Ringing

    /// Sends 100 and, unless a reliable provisional is required, 180 (no SDP: no audio path yet).
    func ring(timeout seconds: TimeInterval) {
        guard state == .ringing, let dispatcher else { return }
        dispatcher.register(dialog: self)
        dispatcher.reply(invite, 100, "Trying")
        if !requiresReliableProvisional { respond(180, "Ringing") }
        ringTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if !Task.isCancelled, let self, self.state == .ringing {
                self.respond(480, "Temporarily Unavailable", contact: false) // this leg only: the phone keeps ringing
                self.finish(.unanswered)
            }
        }
    }

    /// Answers on this Mac. `localIP` and `port` are the UDP socket that will carry the audio.
    /// On failure the call is declined with 488 and the error is rethrown.
    public func accept(localIP: String, port: Int) throws -> CallMediaPlan {
        guard state == .ringing else { throw GalaxyError.rejected("La chiamata non sta più squillando.") }
        guard let offer = invite.bodyText else {
            respond(488, "Not Acceptable Here", contact: false)
            finish(.failed("La chiamata non offre audio."))
            throw GalaxyError.rejected("La chiamata non offre audio.")
        }
        do {
            let result = try SDP.answer(offer: offer, localIP: localIP, port: port, id: sdpSessionID)
            ringTimer?.cancel()
            self.localIP = localIP
            localPort = port
            plan = result.plan
            onHold = !result.plan.sendsAudio // offered sendonly or inactive: answered on hold until a re-INVITE resumes
            respond(200, "OK", body: result.sdp)
            state = .connecting
            onMedia?(.start(result.plan))
            // The 2xx is retransmitted until the ACK arrives (RFC 3261 13.3.1.4); none within 32 s: hang up.
            ackTimer = Task { [weak self] in
                var interval: UInt64 = 500_000_000
                var waited: UInt64 = 0
                while waited < 32_000_000_000 {
                    try? await Task.sleep(nanoseconds: interval)
                    if Task.isCancelled { return }
                    waited += interval
                    guard let self, self.state == .connecting || self.byeAwaitsAck else { return }
                    if let final = self.lastFinal { self.dispatcher?.send(final) }
                    interval = min(interval * 2, 4_000_000_000)
                }
                self?.ackTimedOut()
            }
            return result.plan
        } catch {
            respond(488, "Not Acceptable Here", contact: false)
            finish(.failed(String(describing: error)))
            throw error
        }
    }

    /// Rejects the call. 603 ends it for every device of the line, as Samsung's own client does.
    public func decline() {
        guard state == .ringing else { return }
        respond(603, "Decline", contact: false)
        finish(.declined)
    }

    /// Ends the call from this Mac, whatever its state.
    public func hangUp() {
        switch state {
        case .ringing:
            decline()
        case .connecting:
            // The callee must not send a BYE before the ACK of its 2xx (RFC 3261 15): it goes out on the ACK.
            byeAwaitsAck = true
            state = .ending
            stopMedia() // the person hung up: no microphone while the ACK is awaited, possibly for 32 s
        case .active:
            sendBye()
        case .ending, .ended:
            break
        }
    }

    private func sendBye() {
        sendInDialog("BYE")
        state = .ending
        byeTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            if !Task.isCancelled { self?.finish(.localHangup) }
        }
    }

    /// Declines a ringing leg (this leg only) or hangs up an answered call. Used when calls are turned off.
    /// The connection is about to close, so the BYE doesn't wait for a missing ACK as in `hangUp()`: sent early
    /// it may still end the call, never sent it can't.
    func shutDown() {
        switch state {
        case .ringing:
            respond(480, "Temporarily Unavailable", contact: false)
            finish(.unanswered)
        case .connecting, .active:
            sendInDialog("BYE")
            finish(.localHangup)
        case .ending where byeAwaitsAck:
            byeAwaitsAck = false
            sendInDialog("BYE")
            finish(.localHangup)
        case .ending, .ended: // the BYE is already out, or the call is over
            break
        }
    }

    /// No ACK within 64*T1: the BYE may go out now (RFC 3261 15), and the call ends here.
    private func ackTimedOut() {
        if byeAwaitsAck {
            byeAwaitsAck = false
            sendInDialog("BYE")
            finish(.localHangup)
            return
        }
        guard state == .connecting else { return }
        sendInDialog("BYE")
        finish(.failed("La rete non ha confermato la risposta."))
    }

    // MARK: Messages from the network

    public func handle(_ message: SIPMessage) {
        if message.isRequest { handleRequest(message) } else { handleResponse(message) }
    }

    private func handleResponse(_ response: SIPMessage) {
        guard let code = response.status, response.cseq?.method == "BYE", code >= 200, state == .ending else { return }
        finish(.localHangup)
    }

    private func handleRequest(_ request: SIPMessage) {
        guard let method = request.method else { return }
        if method == "INVITE", request.cseq?.number == invite.cseq?.number, request.branch == invite.branch {
            if let lastFinal { dispatcher?.send(lastFinal) } // retransmitted initial INVITE
            return
        }
        if method != "ACK", method != "CANCEL", let number = request.cseq?.number {
            guard number > remoteSeq else {
                reply(request, 500, "Server Internal Error")
                return
            }
            remoteSeq = number
        }
        switch method {
        case "ACK":
            if state == .connecting {
                ackTimer?.cancel()
                connectedAt = Date()
                state = .active
            } else if byeAwaitsAck {
                byeAwaitsAck = false
                ackTimer?.cancel()
                sendBye()
            }
        case "CANCEL":
            guard state == .ringing else {
                // A CANCEL that crossed our final response matches an INVITE transaction that is already
                // answered: 200 and no effect (RFC 3261 9.2). One for another transaction does not exist.
                if request.branch == invite.branch {
                    reply(request, 200, "OK")
                } else {
                    reply(request, 481, "Call/Transaction Does Not Exist")
                }
                return
            }
            reply(request, 200, "OK")
            respond(487, "Request Terminated", contact: false)
            finish(.cancelled)
        case "BYE":
            reply(request, 200, "OK")
            finish(state == .ending ? .localHangup : .remoteHangup)
        case "INVITE":
            reinvite(request)
        case "UPDATE":
            update(request)
        case "INFO", "NOTIFY", "MESSAGE", "PRACK", "OPTIONS":
            reply(request, 200, "OK")
        default:
            reply(request, 405, "Method Not Allowed", extra: [("Allow", "INVITE, ACK, CANCEL, BYE, UPDATE, INFO, NOTIFY, PRACK")])
        }
    }

    /// Hold, resume or refresh: same codec, address and keys, direction mirrored. Anything else gets 488.
    private func reinvite(_ request: SIPMessage) {
        guard state == .active || state == .connecting, let plan else {
            reply(request, 491, "Request Pending")
            return
        }
        guard let offer = request.bodyText else {
            reply(request, 488, "Not Acceptable Here") // offer-less re-INVITE: not supported
            return
        }
        do {
            sdpVersion += 1
            let answer = try SDP.reinviteAnswer(offer: offer, plan: plan, localIP: localIP, port: localPort,
                                                version: sdpVersion, id: sdpSessionID)
            reply(request, 200, "OK", extra: [("Contact", "<\(contact)>"), ("Content-Type", "application/sdp")], body: answer.sdp)
            // The plan keeps the negotiated direction, so a later UPDATE compares against the current one.
            self.plan?.direction = answer.direction
            let held = !(self.plan?.sendsAudio ?? false)
            if held != onHold {
                onHold = held
                onChange?(self)
            }
            onMedia?(.direction(answer.direction))
        } catch {
            reply(request, 488, "Not Acceptable Here")
        }
    }

    /// UPDATE with an offer is answered in its 200 (RFC 3311). Without one it only refreshes the target.
    private func update(_ request: SIPMessage) {
        guard let offer = request.bodyText else {
            reply(request, 200, "OK", extra: [("Contact", "<\(contact)>")])
            return
        }
        guard let plan else {
            reply(request, 488, "Not Acceptable Here")
            return
        }
        do {
            sdpVersion += 1
            let answer = try SDP.updateAnswer(offer: offer, plan: plan, localIP: localIP, port: localPort,
                                              version: sdpVersion, id: sdpSessionID)
            reply(request, 200, "OK", extra: [("Contact", "<\(contact)>"), ("Content-Type", "application/sdp")], body: answer.sdp)
            if answer.plan != plan {
                self.plan = answer.plan
                guard !mediaStopped else { return } // hung up, BYE awaiting the ACK: no audio to change
                onMedia?(.replace(answer.plan))
            }
        } catch {
            reply(request, 488, "Not Acceptable Here")
        }
    }

    public func transportLost() { finish(.transportLost) }

    // MARK: Sending

    /// A response to the initial INVITE: carries our To tag, Record-Route and (for 1xx/2xx) our Contact.
    private func respond(_ code: Int, _ reason: String, body: String? = nil, contact includeContact: Bool = true) {
        var extra: [(String, String)] = invite.values("record-route").map { ("Record-Route", $0) }
        if includeContact { extra.append(("Contact", "<\(contact)>")) }
        extra.append(("User-Agent", userAgent))
        if body != nil { extra.append(("Content-Type", "application/sdp")) }
        guard let data = try? SIPBuild.response(to: invite, code: code, reason: reason, toTag: localTag, extra: extra, body: body) else { return }
        if code >= 200 { lastFinal = data }
        dispatcher?.send(data)
    }

    private func reply(_ request: SIPMessage, _ code: Int, _ reason: String, extra: [(String, String)] = [], body: String? = nil) {
        guard let data = try? SIPBuild.response(to: request, code: code, reason: reason, toTag: localTag, extra: extra, body: body) else { return }
        dispatcher?.send(data)
    }

    private func sendInDialog(_ method: String) {
        localSeq += 1
        var headers: [(String, String)] = [("Via", "SIP/2.0/WS \(viaHost);branch=\(SIPBuild.newBranch())"), ("Max-Forwards", "70")]
        headers += routeSet.map { ("Route", $0) }
        headers += [
            ("To", remoteHeader + (remoteTag.map { ";tag=" + $0 } ?? "")), ("From", localHeader + ";tag=" + localTag),
            ("Call-ID", callID), ("CSeq", "\(localSeq) \(method)"), ("User-Agent", userAgent),
        ]
        let target = remoteTarget.isEmpty ? (invite.requestURI ?? "") : remoteTarget
        if let data = try? SIPMessage.encode("\(method) \(target) SIP/2.0", headers: headers) { dispatcher?.send(data) }
    }

    private func finish(_ reason: EndReason) {
        guard !isOver else { return }
        ringTimer?.cancel()
        ackTimer?.cancel()
        byeTimer?.cancel()
        state = .ended(reason)
        dispatcher?.unregister(dialog: self)
        stopMedia()
    }

    /// Reports `.stop` once, and only for a call whose audio was started.
    private func stopMedia() {
        guard plan != nil, !mediaStopped else { return }
        mediaStopped = true
        onMedia?(.stop)
    }
}
