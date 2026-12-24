import Foundation

/// Timings of the registrar. Tests shrink them.
public struct RegistrarTiming: Sendable {
    /// Pause after the initial unregister: the CMC server ignores an unregister sent together with a register.
    public var afterUnregister: TimeInterval = 1
    public var keepAlive: TimeInterval = 120
    /// How long to wait for the RFC 5626 pong (or any other traffic) after a keepalive before the connection
    /// is considered dead. Applies only once the server has answered a keepalive on this connection.
    public var pongTimeout: TimeInterval = 10
    public var connectTimeout: TimeInterval = 12
    public var requestTimeout: TimeInterval = 20
    /// Fraction of the granted expiry after which registration and subscriptions are refreshed.
    public var refreshFraction: Double = 0.6
    public var minimumRefresh: TimeInterval = 30
    public var subscribeRetry: TimeInterval = 60
    /// How long an unanswered incoming leg rings on this Mac before it gives up (only this leg).
    public var ringTimeout: TimeInterval = 120
    public init() {}
}

/// Waits between attempts to register again after the connection was lost: 1, 2, 4… seconds up to `maximum`.
/// A registration that had stayed up for `stableUptime` starts the sequence over, so a connection that keeps
/// dropping right after registering does not reconnect in a tight loop.
public struct ReconnectBackoff: Sendable {
    public var initial: TimeInterval
    public var maximum: TimeInterval
    public var stableUptime: TimeInterval
    /// Attempts made since the sequence last started over.
    public private(set) var attempts = 0

    public init(initial: TimeInterval = 1, maximum: TimeInterval = 30, stableUptime: TimeInterval = 60) {
        self.initial = initial
        self.maximum = max(initial, maximum)
        self.stableUptime = stableUptime
    }

    /// The registration was lost after being up for `uptime` seconds.
    public mutating func connectionLost(after uptime: TimeInterval) {
        if uptime >= stableUptime { attempts = 0 }
    }

    /// How long to wait before the next attempt. Each call doubles the following wait, up to `maximum`.
    public mutating func nextDelay() -> TimeInterval {
        let delay = min(maximum, initial * pow(2, Double(min(attempts, 30))))
        attempts += 1
        return delay
    }
}

/// Waits between attempts to register again, cut short when the network comes back: the pauses grew because
/// there was nothing to connect to, so they start over.
@MainActor public final class ReconnectPacer {
    private var backoff: ReconnectBackoff
    private var sleeper: Task<Void, Never>?
    /// The network came back and no attempt has started since.
    private var returned = false

    public init(backoff: ReconnectBackoff = ReconnectBackoff()) { self.backoff = backoff }

    /// The registration was lost after being up for `uptime` seconds.
    public func connectionLost(after uptime: TimeInterval) {
        backoff.connectionLost(after: uptime)
        returned = false
    }

    /// The Mac has a network again, or another one. During an attempt, which may be stuck on the old
    /// network, it counts for the wait that follows.
    public func networkReturned() {
        returned = true
        sleeper?.cancel()
    }

    /// Returns when it is time for the next attempt, or when the task is cancelled. `announce` gets each wait.
    public func wait(announce: (TimeInterval) -> Void = { _ in }) async {
        repeat {
            if returned { backoff = ReconnectBackoff(initial: backoff.initial, maximum: backoff.maximum, stableUptime: backoff.stableUptime) }
            returned = false
            let delay = backoff.nextDelay()
            announce(delay)
            let sleeper = Task { _ = try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            self.sleeper = sleeper
            await withTaskCancellationHandler { await sleeper.value } onCancel: { sleeper.cancel() }
            self.sleeper = nil
        } while returned && !Task.isCancelled
    }
}

/// Foreground SIP registration of this Mac's own CMC device identity over one persistent connection.
/// Owns connect, unregister-then-register (as the stock client does), expiry refresh, CRLF keepalive and
/// clean unregister. All traffic goes through `SIPDispatcher`, so server requests are never swallowed.
@MainActor public final class SIPRegistrar {
    public enum RegistrarError: Error, Equatable, CustomStringConvertible {
        case rejected(Int)
        case tokenRejected
        public var description: String {
            switch self {
            case .rejected(let code): return "Il server delle chiamate Samsung ha rifiutato la registrazione (\(code))."
            case .tokenRejected: return "Il server delle chiamate Samsung ha rifiutato il token (403)."
            }
        }
    }

    private struct Subscription {
        var callID: String
        var tag: String
        var cseq: Int
        var remoteTag: String?
    }

    private let connector: SIPConnector
    private let contextProvider: @Sendable () async throws -> CallingAccountContext
    private let wlanNodeID: String
    private let timing: RegistrarTiming
    public private(set) var context: CallingAccountContext
    private var transport: SIPTransport?
    private var readTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var keepAliveTask: Task<Void, Never>?
    public private(set) var dispatcher: SIPDispatcher?
    private var callID = "", fromTag = "", cseq = 0
    public let contactToken = SIPBuild.token(12)
    private var subscriptions: [String: Subscription] = [:]
    /// One task per event; a terminated subscription restarts only its own.
    private var subscriptionTasks: [String: Task<Void, Never>] = [:]

    public private(set) var expires = 3600
    public private(set) var registered = false
    public private(set) var serviceRoute: [String] = []
    public private(set) var publicGruu: String?
    public private(set) var registerCount = 0
    /// The server of the last successful registration, where `reconnect` starts.
    public private(set) var serverIndex = 0
    public private(set) var subscribeStatus: [String: Int] = [:]
    public private(set) var notifyCounts: [String: Int] = [:]
    /// State words only (trying, early, confirmed, terminated), for a ringing-phone indicator.
    public private(set) var dialogInfoStates: [String] = []
    private var tracker = LineCallTracker()
    /// Calls on the phone line right now, from the `dialog` notifications.
    public var lineCalls: [LineCall] { tracker.calls }
    /// When set, incoming INVITEs ring on this Mac (180, no audio) until answered here, declined, or cancelled
    /// by the network,
    /// instead of being declined at once. Nothing is ever answered.
    public var ringsIncoming = false
    /// Incoming calls on this Mac that are not over yet (ringing, connecting, active or ending).
    public private(set) var incomingCalls: [IncomingCall] = []
    static let maximumRingingLegs = 4
    /// Called when an incoming call arrives, changes state or ends.
    public var onIncomingCall: ((IncomingCall) -> Void)?
    /// The call that has been ringing here the longest, to show once the one on screen is over. A call that ends
    /// is no longer in `incomingCalls` when `onIncomingCall` reports it, so this never returns it. Nil once the
    /// connection is closed: the dispatcher ends the calls one by one, and none of them can be answered any more.
    public var nextRingingCall: IncomingCall? {
        guard let dispatcher, !dispatcher.closed else { return nil }
        return incomingCalls.first(where: \.isRinging)
    }
    /// Incoming calls currently ringing on this Mac, as line entries.
    public var ringingCalls: [LineCall] {
        incomingCalls.filter(\.isRinging).map {
            LineCall(id: "invite:" + $0.callID, direction: .incoming, state: "early", since: $0.since, reachedThisMac: true)
        }
    }
    /// Server requests seen, by method. Counts only, for diagnostics.
    public private(set) var requestCounts: [String: Int] = [:]
    public var requestedExpires = 3600

    public var onClosed: ((Error?) -> Void)?
    /// Server requests that are not for the registrar (an INVITE, MESSAGE...).
    public var onRequest: ((SIPMessage) -> Void)?
    public var onNotify: ((String) -> Void)?

    public var viaHost: String { contactToken + ".invalid" }
    public var plainContact: String { "sip:\(contactToken)@\(contactToken).invalid;transport=ws" }
    /// Contact URI for dialogs: the public GRUU from the registration when the server issued one.
    public var dialogContact: String { publicGruu ?? plainContact }

    /// `wlanNodeID` is this Mac's Wi-Fi BSSID without colons (all zeros when unknown).
    public init(context: CallingAccountContext, wlanNodeID: String, connector: @escaping SIPConnector,
                timing: RegistrarTiming = RegistrarTiming(),
                contextProvider: @escaping @Sendable () async throws -> CallingAccountContext) {
        self.context = context
        self.wlanNodeID = wlanNodeID.replacingOccurrences(of: ":", with: "")
        self.connector = connector
        self.timing = timing
        self.contextProvider = contextProvider
    }

    /// Tries up to three servers, starting at `serverIndex`.
    public func connectAndRegister(serverIndex: Int = 0, status: (String) -> Void = { _ in }) async throws {
        guard !context.servers.isEmpty else { throw GalaxyError.rejected("Nessun server per le chiamate Samsung.") }
        var lastError: Error = GalaxyError.rejected("Nessun server per le chiamate raggiungibile.")
        for offset in 0..<min(3, context.servers.count) {
            let index = (serverIndex + offset) % context.servers.count
            do {
                status("Mi collego al server chiamate Samsung \(index + 1)…")
                let connection = try await open(context.servers[index])
                transport = connection
                let dispatcher = SIPDispatcher { try await connection.send($0) }
                dispatcher.onRequest = { [weak self] in self?.routeRequest($0) }
                dispatcher.onClosed = { [weak self] error in self?.transportClosed(error) }
                self.dispatcher = dispatcher
                readTask = Task { [weak dispatcher] in
                    do {
                        while !Task.isCancelled {
                            let message = try await connection.receive()
                            dispatcher?.handle(message)
                        }
                    } catch {
                        dispatcher?.shutdown(error)
                    }
                }
                callID = UUID().uuidString
                fromTag = SIPBuild.token(8)
                cseq = 0
                status("Cancello eventuali registrazioni vecchie…")
                _ = try? await send(expires: 0, timeout: 6)
                try? await Task.sleep(nanoseconds: UInt64(timing.afterUnregister * 1_000_000_000))
                status("Registro questo Mac…")
                try await register(expires: requestedExpires)
                // A hang-up right after the 200 may have been handled before `registered` was set, and so
                // ignored by `transportClosed`: treat it as a failed attempt, whatever order things ran in.
                guard !dispatcher.closed else { throw GalaxyError.rejected("La connessione alle chiamate si è chiusa.") }
                self.serverIndex = index
                startKeepAlive()
                startRefresh()
                startSubscriptions()
                return
            } catch {
                lastError = error
                await teardownConnection()
                if case RegistrarError.tokenRejected = error { throw error }
            }
        }
        throw lastError
    }

    /// Registers again after `onClosed` reported a lost registration: a freshly validated token first (the one
    /// from the first registration may have expired meanwhile), then the server that worked last, then the next.
    /// A failed token refresh keeps the previous context: if it has expired the server refuses it with 403.
    public func reconnect(status: (String) -> Void = { _ in }) async throws {
        guard !registered else { return }
        await teardownConnection() // normally done already by `transportClosed`; makes sure nothing is left
        if let fresh = try? await contextProvider() { context = fresh }
        try await connectAndRegister(serverIndex: context.servers.isEmpty ? 0 : serverIndex % context.servers.count, status: status)
    }

    private func open(_ server: String) async throws -> SIPTransport {
        let seconds = timing.connectTimeout
        return try await withThrowingTaskGroup(of: SIPTransport.self) { group in
            group.addTask { try await self.connector(server) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw GalaxyError.rejected("Il server delle chiamate non risponde.")
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private func send(expires value: Int, timeout: TimeInterval? = nil) async throws -> SIPMessage {
        guard let dispatcher else { throw GalaxyError.rejected("La connessione alle chiamate non è aperta.") }
        cseq += 1
        let uri = "sip:" + context.lineID + "@samsungims.com"
        let token = context.headers["Access-Token"] ?? ""
        let auth = "https://" + (context.headers["Auth-Server-Url"] ?? "")
        let params = ";reg-id=1;+sip.instance=\"urn:duid:\(context.deviceID)\";pc-client=1;i-wlan-node-id=\(wlanNodeID);cmc-version=2.0"
        let branch = SIPBuild.newBranch()
        return try await dispatcher.request("REGISTER sip:samsungims.com SIP/2.0", headers: [
            ("Via", "SIP/2.0/WS \(viaHost);branch=\(branch)"), ("Max-Forwards", "70"),
            ("To", "<\(uri)>"), ("From", "<\(uri)>;tag=\(fromTag)"),
            ("Call-ID", callID), ("CSeq", "\(cseq) REGISTER"), ("Contact", "<\(plainContact)>" + params),
            ("Expires", String(value)), ("Supported", "path, gruu, outbound"), ("User-Agent", "browserCall"),
            ("Auth-Server-Url", auth), ("Access_Token", token),
            ("P-Access-Network-Info", "IEEE-802.11;i-wlan-node-id=" + wlanNodeID),
        ], branch: branch, method: "REGISTER", timeout: timeout ?? timing.requestTimeout)
    }

    private func register(expires value: Int) async throws {
        let response = try await send(expires: value)
        guard let code = response.status else { throw GalaxyError.malformed("Risposta di registrazione illeggibile.") }
        if code == 403 { throw RegistrarError.tokenRejected }
        guard code == 200 else { throw RegistrarError.rejected(code) }
        applyRegistration(response, requested: value)
        registered = true
        registerCount += 1
    }

    /// Reads the negotiated expiry, Service-Route and public GRUU from a 200 OK.
    func applyRegistration(_ response: SIPMessage, requested: Int) {
        var granted = Int(response.header("expires") ?? "") ?? requested
        for contact in response.values("contact", splitCommas: true) where contact.contains("urn:duid:\(context.deviceID)") {
            if let value = SIPMessage.parameter("expires", in: contact), let n = Int(value) { granted = n }
            if let range = contact.range(of: "pub-gruu=\""), let end = contact[range.upperBound...].firstIndex(of: "\"") {
                publicGruu = String(contact[range.upperBound..<end])
            }
        }
        expires = max(60, min(granted, requested))
        let routes = response.values("service-route", splitCommas: true)
        if !routes.isEmpty { serviceRoute = routes }
    }

    // MARK: Event subscriptions (the stock client subscribes to `reg` for 3600 s and `dialog` for 600000 s)

    private static let subscribedEvents = [("reg", "application/reginfo+xml", 3600), ("dialog", "application/dialog-info+xml", 600_000)]

    private func startSubscriptions() {
        for (event, _, _) in Self.subscribedEvents { startSubscription(event) }
    }

    /// (Re)starts the subscription loop of one event with an initial SUBSCRIBE, after `delay` seconds.
    private func startSubscription(_ event: String, after delay: TimeInterval = 0) {
        guard let (_, accept, requested) = Self.subscribedEvents.first(where: { $0.0 == event }) else { return }
        subscriptionTasks[event]?.cancel()
        subscriptionTasks[event] = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard let self else { return }
            var expires = requested
            var first = true
            while !Task.isCancelled, self.registered {
                do {
                    let granted = try await self.subscribe(event: event, accept: accept, expires: expires, initial: first)
                    first = false
                    let wait = max(self.timing.minimumRefresh, Double(min(granted, 86_400)) * self.timing.refreshFraction)
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                } catch {
                    if Task.isCancelled { break } // replaced by a newer loop: leave its state alone
                    self.subscribeStatus[event] = -1 // quiet retry: never fatal for registration
                    first = true
                    expires = min(expires, 3600)
                    try? await Task.sleep(nanoseconds: UInt64(self.timing.subscribeRetry * 1_000_000_000))
                }
            }
        }
    }

    /// The server ended a subscription (RFC 6665 §4.1.3). Without a reason, or with `deactivated`/`timeout`
    /// (or one we do not know), subscribe again at once; `probation`/`giveup` wait for `retry-after`;
    /// `rejected`, `noresource` and `invariant` are final. A `retry-after` is honoured whatever the reason.
    private func subscriptionTerminated(_ event: String, state: String) {
        subscriptions[event] = nil
        let reason = SIPMessage.parameter("reason", in: state)?.lowercased()
        if let reason, ["rejected", "noresource", "invariant"].contains(reason) {
            subscriptionTasks[event]?.cancel()
            subscriptionTasks[event] = nil
            return
        }
        guard registered, dispatcher != nil else { return }
        let retryAfter = SIPMessage.parameter("retry-after", in: state).flatMap { Int($0) }.map { TimeInterval(min(max($0, 0), 86_400)) }
        let later = reason == "probation" || reason == "giveup"
        startSubscription(event, after: retryAfter ?? (later ? timing.subscribeRetry : 0))
    }

    /// SUBSCRIBE (initial or refresh). Returns the granted expiry; a non-2xx answer throws.
    private func subscribe(event: String, accept: String, expires: Int, initial: Bool) async throws -> Int {
        guard let dispatcher else { throw GalaxyError.rejected("La connessione alle chiamate non è aperta.") }
        let aor = "sip:" + context.lineID + "@samsungims.com"
        var sub = initial ? nil : subscriptions[event]
        if sub == nil { sub = Subscription(callID: UUID().uuidString, tag: SIPBuild.token(8), cseq: 0, remoteTag: nil) }
        sub!.cseq += 1
        let branch = SIPBuild.newBranch()
        let token = context.headers["Access-Token"] ?? ""
        let auth = "https://" + (context.headers["Auth-Server-Url"] ?? "")
        var headers: [(String, String)] = [("Via", "SIP/2.0/WS \(viaHost);branch=\(branch)"), ("Max-Forwards", "70")]
        if sub!.remoteTag == nil { headers += serviceRoute.map { ("Route", $0) } }
        headers += [
            ("To", "<\(aor)>" + (sub!.remoteTag.map { ";tag=" + $0 } ?? "")), ("From", "<\(aor)>;tag=\(sub!.tag)"),
            ("Call-ID", sub!.callID), ("CSeq", "\(sub!.cseq) SUBSCRIBE"), ("Contact", "<\(dialogContact)>"),
            ("Event", event), ("Expires", String(expires)), ("Accept", accept), ("User-Agent", "browserCall"),
            ("Auth-Server-Url", auth), ("Access_Token", token),
        ]
        let response = try await dispatcher.request("SUBSCRIBE \(aor) SIP/2.0", headers: headers, branch: branch,
                                                    method: "SUBSCRIBE", timeout: timing.requestTimeout)
        // A loop replaced while this request was in flight must not overwrite the new loop's subscription.
        try Task.checkCancellation()
        let code = response.status ?? 0
        subscribeStatus[event] = code
        guard (200..<300).contains(code) else {
            subscriptions[event] = nil
            throw GalaxyError.rejected("SUBSCRIBE \(event) ha risposto \(code).")
        }
        sub!.remoteTag = response.tag(of: "to") ?? sub!.remoteTag
        subscriptions[event] = sub
        return Int(response.header("expires") ?? "") ?? min(expires, 3600)
    }

    /// NOTIFYs for our subscriptions are acknowledged here; everything else goes to the controller.
    private func routeRequest(_ request: SIPMessage) {
        if let method = request.method, requestCounts.count < 32 || requestCounts[method] != nil {
            requestCounts[method, default: 0] += 1
        }
        // The dispatcher hands requests of a live call to that call by Call-ID, so a request with a To-tag
        // that gets here belongs to a dialog that is over (or never was ours): a re-INVITE must not ring as a
        // new call, nor an UPDATE get 200. NOTIFYs are left alone: our subscriptions' carry a To-tag too.
        if onRequest == nil, let method = request.method, method != "ACK", method != "NOTIFY", request.tag(of: "to") != nil {
            dispatcher?.reply(request, 481, "Call/Transaction Does Not Exist")
            return
        }
        if request.method == "INVITE", onRequest == nil, ringsIncoming {
            ring(request)
            return
        }
        guard request.method == "NOTIFY",
              let event = request.header("event")?.split(separator: ";").first.map({ String($0).trimmingCharacters(in: .whitespaces).lowercased() }) else {
            if let onRequest {
                onRequest(request)
            } else if request.method == "INVITE" {
                // Nobody handles calls yet: decline this leg only. 480 does not end the call on the other
                // devices of the line, unlike a 6xx answer.
                dispatcher?.reply(request, 480, "Temporarily Unavailable", toTag: SIPBuild.token(8))
            } else if request.method != "ACK" {
                dispatcher?.reply(request, 200, "OK")
            }
            return
        }
        notifyCounts[event, default: 0] += 1
        dispatcher?.reply(request, 200, "OK")
        if event == "dialog", let body = request.bodyText {
            dialogInfoStates = Array((dialogInfoStates + Self.dialogStates(in: body)).suffix(40))
            if let info = DialogInfo.parse(body) { tracker.apply(info) }
        }
        // Only the end of the subscription we hold now counts: a late NOTIFY of an older one is ignored.
        if let state = request.header("subscription-state"), state.lowercased().hasPrefix("terminated"),
           let current = subscriptions[event], current.callID == request.callID {
            subscriptionTerminated(event, state: state)
        }
        onNotify?(event)
    }

    private func ring(_ invite: SIPMessage) {
        let busy = incomingCalls.filter(\.isRinging).count >= Self.maximumRingingLegs
            || incomingCalls.contains { !$0.isRinging } // one conversation at a time on this Mac
        guard let dispatcher, invite.callID?.isEmpty == false, !busy else {
            dispatcher?.reply(invite, 486, "Busy Here", toTag: SIPBuild.token(8))
            return
        }
        let call = IncomingCall(invite: invite, dispatcher: dispatcher, contact: dialogContact, viaHost: viaHost)
        call.onChange = { [weak self] changed in
            guard let self else { return }
            if changed.isOver { self.incomingCalls.removeAll { $0 === changed } }
            self.onIncomingCall?(changed)
            self.onNotify?("invite")
        }
        incomingCalls.append(call)
        call.ring(timeout: timing.ringTimeout)
        onIncomingCall?(call)
        onNotify?("invite")
    }

    /// The text of each `<state>` element of a dialog-info body, with or without attributes.
    nonisolated static func dialogStates(in body: String) -> [String] {
        var states: [String] = []
        var rest = body[...]
        while let open = rest.range(of: "<state") {
            rest = rest[open.upperBound...]
            guard let next = rest.first, next == ">" || next == " " else { continue } // not <state-something>
            guard let close = rest.firstIndex(of: ">") else { break }
            let after = rest[rest.index(after: close)...]
            guard let end = after.firstIndex(of: "<") else { break }
            let word = after[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            if !word.isEmpty, word.count <= 32 { states.append(word) }
            rest = after[end...]
        }
        return states
    }

    private func startKeepAlive() {
        keepAliveTask?.cancel()
        keepAliveTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let seconds = self?.timing.keepAlive, let wait = self?.timing.pongTimeout else { return }
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if Task.isCancelled { break }
                guard let before = self?.sendKeepAlive() else { return }
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                if Task.isCancelled { break }
                self?.checkPong(since: before)
            }
        }
    }

    /// Everything the server has sent on this connection: messages and pongs.
    private var inboundActivity: Int {
        guard let dispatcher, let transport else { return 0 }
        return dispatcher.stats.requests + dispatcher.stats.responses + transport.pongsReceived
    }

    /// Sends an RFC 5626 keepalive and returns the inbound activity just before it, nil without a connection.
    private func sendKeepAlive() -> Int? {
        guard let dispatcher else { return nil }
        let before = inboundActivity
        dispatcher.send(Data("\r\n\r\n".utf8))
        return before
    }

    /// Nothing at all came back within the pong timeout: the connection is dead even though no one closed it
    /// (new IP, sleep, expired NAT). The check is armed only once this server has answered a keepalive,
    /// because some P-CSCFs never send pongs and would otherwise always look dead.
    private func checkPong(since before: Int) {
        guard registered, let transport, let dispatcher, transport.pongsReceived > 0, inboundActivity == before else { return }
        transport.close()
        // Same path as a connection the server closed: dispatcher → transportClosed → onClosed.
        dispatcher.shutdown(GalaxyError.rejected("Il server delle chiamate non risponde ai keepalive."))
    }

    private func startRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let delay = max(self.timing.minimumRefresh, Double(self.expires) * self.timing.refreshFraction)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                if Task.isCancelled { break }
                do { try await self.reregister() } catch {
                    self.transportClosed(error)
                    return
                }
            }
        }
    }

    /// Re-REGISTER on the same connection and Call-ID with a freshly validated token.
    public func reregister() async throws {
        if let fresh = try? await contextProvider() { context = fresh }
        try await register(expires: requestedExpires)
    }

    private func transportClosed(_ error: Error?) {
        // Only a registration that was up is lost. During an attempt the failed request ends it and
        // `connectAndRegister` tears down and moves on, so nothing is reported and nothing is torn down here.
        guard registered else { return }
        registered = false
        let callback = onClosed
        Task {
            await teardownConnection()
            callback?(error)
        }
    }

    private func teardownConnection() async {
        // Emptied first: a call that ends here must not hand over to another one that is about to end too.
        let calls = incomingCalls
        incomingCalls = []
        for call in calls { call.transportLost() }
        subscriptionTasks.values.forEach { $0.cancel() }
        subscriptionTasks = [:]
        subscriptions = [:]
        refreshTask?.cancel()
        keepAliveTask?.cancel()
        readTask?.cancel()
        refreshTask = nil
        keepAliveTask = nil
        readTask = nil
        // A teardown we start is not a lost connection: a failed attempt must not report one.
        dispatcher?.onClosed = nil
        dispatcher?.shutdown()
        dispatcher = nil
        transport?.close()
        transport = nil
        registered = false
        tracker.reset()
    }

    /// Unregisters (Expires: 0) and closes. Returns the unregister status code if one arrived.
    @discardableResult
    public func stop() async -> Int? {
        refreshTask?.cancel()
        keepAliveTask?.cancel()
        subscriptionTasks.values.forEach { $0.cancel() }
        // Ringing legs are declined (this leg only) and answered calls hung up before the unregister. The list is
        // emptied first, so no call is reported as the next one to ring while all of them are ending.
        let calls = incomingCalls
        incomingCalls = []
        for call in calls { call.shutDown() }
        var code: Int?
        if registered, dispatcher != nil { code = (try? await send(expires: 0, timeout: 8))?.status }
        onClosed = nil
        await teardownConnection()
        return code
    }
}
