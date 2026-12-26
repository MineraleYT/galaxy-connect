import Foundation
import Testing
@testable import GalaxyCore

/// A scripted P-CSCF. Everything the client sends is recorded and parsed; `reply` decides the answers.
final class ScriptedSIP: SIPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var parser = SIPStream()
    private var sentMessages: [SIPMessage] = []
    private var sentData: [Data] = []
    private var keepalives = 0
    private var closedFlag = false
    private let incoming: AsyncStream<SIPMessage>
    private let feed: AsyncStream<SIPMessage>.Continuation
    private var iterator: AsyncStream<SIPMessage>.Iterator
    var reply: @Sendable (SIPMessage) -> [Data] = { _ in [] }

    init() {
        (incoming, feed) = AsyncStream<SIPMessage>.makeStream()
        iterator = incoming.makeAsyncIterator()
    }

    var sent: [SIPMessage] { lock.withLock { sentMessages } }
    /// The lines of each write exactly as sent: `sent` holds parsed messages, whose header names are lowercased.
    var sentLines: [[String]] {
        lock.withLock { sentData.map { String(decoding: $0, as: UTF8.self).components(separatedBy: "\r\n") } }
    }
    var keepaliveCount: Int { lock.withLock { keepalives } }
    var closed: Bool { lock.withLock { closedFlag } }

    func send(_ data: Data) async throws {
        if lock.withLock({ closedFlag }) { throw GalaxyError.rejected("closed") }
        var answers: [Data] = []
        lock.withLock {
            if data == Data("\r\n\r\n".utf8) { keepalives += 1 }
            sentData.append(data)
            try? parser.append(data)
            while let message = try? parser.next() {
                sentMessages.append(message)
                answers += reply(message)
            }
        }
        for raw in answers { inject(raw) }
    }

    /// Delivers a message from the server to the client.
    func inject(_ raw: Data) {
        var stream = SIPStream()
        try? stream.append(raw)
        if let message = try? stream.next() { feed.yield(message) }
    }

    func receive() async throws -> SIPMessage {
        guard let message = await iterator.next() else { throw GalaxyError.rejected("closed") }
        return message
    }

    func close() {
        lock.withLock { closedFlag = true }
        feed.finish()
    }
}

@MainActor @Suite struct CallingRegistrarTests {
    nonisolated static func context(servers: [String] = ["ims1.example.invalid:5061"]) -> CallingAccountContext {
        CallingAccountContext(userID: "user1", installationID: "install-1", lineID: "LINE1", primaryID: "PRIMARY",
                              servers: servers, headers: ["Access-Token": "TOKEN", "Auth-Server-Url": "eu-auth2.samsungosp.com"],
                              entitlement: URL(string: "https://es.samsungmdec.com")!, deviceIDs: [])
    }

    nonisolated static var fast: RegistrarTiming {
        var timing = RegistrarTiming()
        timing.afterUnregister = 0.01
        timing.keepAlive = 0.1
        timing.refreshFraction = 0.001
        timing.minimumRefresh = 0.1
        timing.subscribeRetry = 0.2
        timing.requestTimeout = 2
        return timing
    }

    /// A P-CSCF that accepts everything like Samsung's does.
    static func friendlyServer(registerStatus: Int = 200, grantedExpires: Int = 1800) -> ScriptedSIP {
        let server = ScriptedSIP()
        let deviceID = context().deviceID
        server.reply = { message in
            guard let method = message.method else { return [] }
            var extra: [(String, String)] = []
            var status = 200
            switch method {
            case "REGISTER":
                status = registerStatus
                if message.header("expires") != "0" {
                    extra = [("Contact", "<sip:x@y.invalid;transport=ws>;+sip.instance=\"<urn:duid:\(deviceID)>\";expires=\(grantedExpires);pub-gruu=\"sip:gruu@samsungims.com\""),
                             ("Service-Route", "<sip:orig@scscf.example.invalid;lr>")]
                }
            case "SUBSCRIBE":
                extra = [("Expires", "3600")]
            default:
                break
            }
            return [try! SIPBuild.response(to: message, code: status, reason: status == 200 ? "OK" : "No", toTag: "srv", extra: extra)]
        }
        return server
    }

    func registrar(_ server: ScriptedSIP, servers: [String] = ["ims1.example.invalid:5061"]) -> SIPRegistrar {
        SIPRegistrar(context: Self.context(servers: servers), wlanNodeID: "aa:bb:cc:dd:ee:ff",
                     connector: { _ in server }, timing: Self.fast, contextProvider: { Self.context(servers: servers) })
    }

    func waitFor(_ condition: @MainActor () -> Bool, seconds: Double = 2) async {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    @Test func unregistersThenRegistersThenSubscribes() async throws {
        let server = Self.friendlyServer()
        let registrar = registrar(server)
        try await registrar.connectAndRegister()
        await waitFor { registrar.subscribeStatus["reg"] != nil && registrar.subscribeStatus["dialog"] != nil }

        let registers = server.sent.filter { $0.method == "REGISTER" }
        #expect(registers.prefix(2).map { $0.header("expires") } == ["0", "3600"])
        #expect(registers[0].callID == registers[1].callID)
        #expect(registers[0].cseq?.number == 1 && registers[1].cseq?.number == 2)
        #expect(registers[1].header("access_token") == "TOKEN")
        #expect(registers[1].header("auth-server-url") == "https://eu-auth2.samsungosp.com")
        let contact = try #require(registers[1].header("contact"))
        #expect(contact.contains("pc-client=1") && contact.contains("cmc-version=2.0") && contact.contains("urn:duid:\(Self.context().deviceID)"))
        #expect(contact.contains("i-wlan-node-id=aabbccddeeff"))
        #expect(registers[1].header("p-access-network-info") == "IEEE-802.11;i-wlan-node-id=aabbccddeeff")

        #expect(registrar.registered && registrar.registerCount == 1)
        #expect(registrar.expires == 1800)
        #expect(registrar.publicGruu == "sip:gruu@samsungims.com")
        #expect(registrar.serviceRoute == ["<sip:orig@scscf.example.invalid;lr>"])

        let subs = server.sent.filter { $0.method == "SUBSCRIBE" }
        #expect(Set(subs.compactMap { $0.header("event") }) == ["reg", "dialog"])
        #expect(subs.allSatisfy { $0.header("route") == "<sip:orig@scscf.example.invalid;lr>" })
        #expect(subs.allSatisfy { $0.header("contact") == "<sip:gruu@samsungims.com>" })
        #expect(registrar.subscribeStatus["reg"] == 200 && registrar.subscribeStatus["dialog"] == 200)
        await registrar.stop()
    }

    /// The exact text of REGISTER and SUBSCRIBE (first and refresh): header names, their case, order and values.
    @Test func registerAndSubscribeAreWrittenExactly() async throws {
        let server = Self.friendlyServer()
        var timing = Self.fast
        timing.refreshFraction = 0.3 / 3600 // refresh the subscriptions every 0.3 s
        let registrar = SIPRegistrar(context: Self.context(), wlanNodeID: "aa:bb:cc:dd:ee:ff", connector: { _ in server },
                                     timing: timing, contextProvider: { Self.context() })
        try await registrar.connectAndRegister()
        await waitFor({ self.dialogSubscribes(server).count >= 2 }, seconds: 5)
        let host = registrar.viaHost, plainContact = registrar.plainContact
        await registrar.stop()

        let register = try #require(server.sent.first { $0.method == "REGISTER" })
        #expect(server.sentLines.first { $0[0].hasPrefix("REGISTER ") } == [
            "REGISTER sip:samsungims.com SIP/2.0",
            "Via: SIP/2.0/WS \(host);branch=\(try #require(register.branch))",
            "Max-Forwards: 70",
            "To: <sip:LINE1@samsungims.com>",
            "From: <sip:LINE1@samsungims.com>;tag=\(try #require(register.tag(of: "from")))",
            "Call-ID: \(try #require(register.callID))",
            "CSeq: 1 REGISTER",
            "Contact: <\(plainContact)>;reg-id=1;+sip.instance=\"urn:duid:\(Self.context().deviceID)\";pc-client=1;i-wlan-node-id=aabbccddeeff;cmc-version=2.0",
            "Expires: 0",
            "Supported: path, gruu, outbound",
            "User-Agent: browserCall",
            "Auth-Server-Url: https://eu-auth2.samsungosp.com",
            "Access_Token: TOKEN",
            "P-Access-Network-Info: IEEE-802.11;i-wlan-node-id=aabbccddeeff",
            "Content-Length: 0", "", "",
        ])

        let subscribes = dialogSubscribes(server)
        try #require(subscribes.count >= 2)
        let written = server.sentLines.filter { $0[0].hasPrefix("SUBSCRIBE ") && $0.contains("Event: dialog") }
        let from = try #require(subscribes[0].tag(of: "from")), callID = try #require(subscribes[0].callID)
        // The refresh stays in the dialog of the first one: the server's To-tag, no Route, the next CSeq.
        for (index, route, toTag) in [(0, ["Route: <sip:orig@scscf.example.invalid;lr>"], ""), (1, [], ";tag=srv")] {
            #expect(written[index] == [
                "SUBSCRIBE sip:LINE1@samsungims.com SIP/2.0",
                "Via: SIP/2.0/WS \(host);branch=\(try #require(subscribes[index].branch))",
                "Max-Forwards: 70",
            ] + route + [
                "To: <sip:LINE1@samsungims.com>\(toTag)",
                "From: <sip:LINE1@samsungims.com>;tag=\(from)",
                "Call-ID: \(callID)",
                "CSeq: \(index + 1) SUBSCRIBE",
                "Contact: <sip:gruu@samsungims.com>",
                "Event: dialog",
                "Expires: 600000",
                "Accept: application/dialog-info+xml",
                "User-Agent: browserCall",
                "Auth-Server-Url: https://eu-auth2.samsungosp.com",
                "Access_Token: TOKEN",
                "Content-Length: 0", "", "",
            ])
        }
    }

    @Test func tokenRejectedIsReportedAndConnectionClosed() async throws {
        let server = Self.friendlyServer(registerStatus: 403)
        let registrar = registrar(server)
        // The initial unregister also gets 403 but is ignored; the real REGISTER must fail with tokenRejected.
        await #expect(throws: SIPRegistrar.RegistrarError.tokenRejected) { try await registrar.connectAndRegister() }
        #expect(server.closed && !registrar.registered)
    }

    @Test func otherRefusalIsReportedWithItsCode() async throws {
        let server = Self.friendlyServer(registerStatus: 500)
        await #expect(throws: SIPRegistrar.RegistrarError.rejected(500)) { try await registrar(server).connectAndRegister() }
    }

    @Test func fallsBackToTheNextServer() async throws {
        let good = Self.friendlyServer()
        let attempts = Attempts()
        let registrar = SIPRegistrar(context: Self.context(servers: ["a.example.invalid:1", "b.example.invalid:2"]),
                                     wlanNodeID: "", connector: { server in
            attempts.record(server)
            if server.hasPrefix("a.") { throw GalaxyError.rejected("unreachable") }
            return good
        }, timing: Self.fast, contextProvider: { Self.context() })
        try await registrar.connectAndRegister()
        #expect(attempts.servers == ["a.example.invalid:1", "b.example.invalid:2"])
        #expect(registrar.registered)
        await registrar.stop()
    }

    @Test func failedAttemptOnAnOpenConnectionDoesNotReportAClosedRegistration() async throws {
        let refusing = Self.friendlyServer(registerStatus: 503)
        let good = Self.friendlyServer()
        let registrar = SIPRegistrar(context: Self.context(servers: ["a.example.invalid:1", "b.example.invalid:2"]),
                                     wlanNodeID: "", connector: { server in server.hasPrefix("a.") ? refusing : good },
                                     timing: Self.fast, contextProvider: { Self.context() })
        let closed = Notified()
        registrar.onClosed = { _ in closed.record("closed") }
        try await registrar.connectAndRegister()
        #expect(refusing.closed)
        await waitFor({ !closed.events.isEmpty }, seconds: 0.5)
        #expect(closed.events.isEmpty)
        #expect(registrar.registered && !good.closed)
        await registrar.stop()
    }

    @Test func serverClosingDuringAnAttemptDoesNotReportAClosedRegistration() async throws {
        let closing = Self.friendlyServer()
        let answer = closing.reply
        closing.reply = { [weak closing] message in
            // Hangs up while the real REGISTER is in flight; the unregister before it is answered.
            guard message.method == "REGISTER", message.header("expires") != "0" else { return answer(message) }
            guard let closing else { return [] }
            DispatchQueue.global().async { closing.close() }
            return []
        }
        let good = Self.friendlyServer()
        // A long REGISTER timeout keeps "at once" and "at the timeout" seconds apart even on a slow, busy runner.
        var timing = Self.fast
        timing.requestTimeout = 20
        let registrar = SIPRegistrar(context: Self.context(servers: ["a.example.invalid:1", "b.example.invalid:2"]),
                                     wlanNodeID: "", connector: { server in server.hasPrefix("a.") ? closing : good },
                                     timing: timing, contextProvider: { Self.context() })
        let closed = Notified()
        registrar.onClosed = { _ in closed.record("closed") }
        let started = Date()
        try await registrar.connectAndRegister()
        // The hang-up must end the attempt at once, not the REGISTER timeout.
        #expect(Date().timeIntervalSince(started) < timing.requestTimeout / 2)
        await waitFor({ !closed.events.isEmpty || good.closed }, seconds: 0.5)
        #expect(closing.closed)
        #expect(closed.events.isEmpty)
        #expect(registrar.registered && !good.closed)
        await registrar.stop()
    }

    @Test func serverClosingRightAfterAcceptingIsNeverASilentRegistration() async throws {
        let closing = Self.friendlyServer()
        let answer = closing.reply
        closing.reply = { [weak closing] message in
            // Accepts the real REGISTER, then hangs up straight away.
            guard message.method == "REGISTER", message.header("expires") != "0" else { return answer(message) }
            guard let closing else { return [] }
            let accepted = answer(message)
            DispatchQueue.global().async {
                for raw in accepted { closing.inject(raw) }
                closing.close()
            }
            return []
        }
        let good = Self.friendlyServer()
        let attempts = Attempts()
        let registrar = SIPRegistrar(context: Self.context(servers: ["a.example.invalid:1", "b.example.invalid:2"]),
                                     wlanNodeID: "", connector: { server in
            attempts.record(server)
            return server.hasPrefix("a.") ? closing : good
        }, timing: Self.fast, contextProvider: { Self.context() })
        let closed = Notified()
        registrar.onClosed = { _ in closed.record("closed") }
        try await registrar.connectAndRegister()
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(closing.closed)
        // Either the attempt failed over to a live server, or the loss was reported: never "registered" on a dead one.
        let failedOver = registrar.registered && attempts.servers.last == "b.example.invalid:2" && !good.closed
        #expect(failedOver || (!closed.events.isEmpty && !registrar.registered))
        await registrar.stop()
    }

    @Test func acknowledgesNotifyAndExposesDialogStates() async throws {
        let server = Self.friendlyServer()
        let registrar = registrar(server)
        try await registrar.connectAndRegister()
        let notified = Notified()
        registrar.onNotify = { notified.record($0) }
        let body = "<dialog-info><dialog id=\"1\"><state>early</state></dialog></dialog-info>"
        server.inject(try SIPMessage.encode("NOTIFY sip:gruu@samsungims.com SIP/2.0", headers: [
            ("Via", "SIP/2.0/TLS pcscf.example.invalid;branch=z9hG4bKn1"), ("From", "<sip:server@samsungims.com>;tag=s"),
            ("To", "<sip:LINE1@samsungims.com>;tag=t"), ("Call-ID", "sub-call"), ("CSeq", "1 NOTIFY"),
            ("Event", "dialog"), ("Subscription-State", "active"), ("Content-Type", "application/dialog-info+xml"),
        ], body: Data(body.utf8)))
        await waitFor { registrar.notifyCounts["dialog"] == 1 }
        #expect(notified.events == ["dialog"])
        await waitFor { server.sent.contains { $0.status == 200 && $0.cseq?.method == "NOTIFY" } }
        #expect(server.sent.contains { $0.status == 200 && $0.cseq?.method == "NOTIFY" })
        await registrar.stop()
    }

    /// A NOTIFY on the server side of our `dialog` subscription: same Call-ID, To-tag = our From-tag.
    func subscriptionNotify(_ server: ScriptedSIP, state: String, id: String = "n") throws -> Data {
        let subscribe = try #require(server.sent.last { $0.method == "SUBSCRIBE" && $0.header("event") == "dialog" })
        return try SIPMessage.encode("NOTIFY sip:gruu@samsungims.com SIP/2.0", headers: [
            ("Via", "SIP/2.0/TLS pcscf.example.invalid;branch=z9hG4bK\(id)"), ("From", "<sip:LINE1@samsungims.com>;tag=srv"),
            ("To", "<sip:LINE1@samsungims.com>;tag=\(subscribe.tag(of: "from") ?? "")"), ("Call-ID", subscribe.callID ?? ""),
            ("CSeq", "1 NOTIFY"), ("Event", "dialog"), ("Subscription-State", state),
        ])
    }

    func dialogSubscribes(_ server: ScriptedSIP) -> [SIPMessage] {
        server.sent.filter { $0.method == "SUBSCRIBE" && $0.header("event") == "dialog" }
    }

    /// RFC 6665 §4.1.3: after `deactivated` the subscription is re-created at once, not at the next refresh
    /// (3.6 s with these timings, up to ~14 h in production).
    @Test func deactivatedSubscriptionIsRenewedAtOnce() async throws {
        let server = Self.friendlyServer()
        let registrar = registrar(server)
        try await registrar.connectAndRegister()
        await waitFor { registrar.subscribeStatus["dialog"] == 200 }
        let first = try #require(dialogSubscribes(server).first)
        server.inject(try subscriptionNotify(server, state: "terminated;reason=deactivated"))
        await waitFor({ self.dialogSubscribes(server).count >= 2 }, seconds: 1)
        let again = try #require(dialogSubscribes(server).dropFirst().first)
        #expect(again.callID != first.callID) // a new initial SUBSCRIBE, outside the old dialog
        #expect(again.tag(of: "to") == nil)
        await waitFor { registrar.subscribeStatus["dialog"] == 200 && registrar.notifyCounts["dialog"] == 1 }
        #expect(registrar.subscribeStatus["dialog"] == 200)
        await registrar.stop()
    }

    /// `rejected` means "do not try again": neither at once nor at the next refresh.
    @Test func rejectedSubscriptionIsNotRetried() async throws {
        let server = Self.friendlyServer()
        var timing = Self.fast
        timing.refreshFraction = 0.3 / 3600 // refresh every 0.3 s
        let registrar = SIPRegistrar(context: Self.context(), wlanNodeID: "", connector: { _ in server },
                                     timing: timing, contextProvider: { Self.context() })
        try await registrar.connectAndRegister()
        await waitFor { registrar.subscribeStatus["dialog"] == 200 }
        server.inject(try subscriptionNotify(server, state: "terminated;reason=rejected"))
        await waitFor { registrar.notifyCounts["dialog"] == 1 }
        let count = dialogSubscribes(server).count
        try await Task.sleep(nanoseconds: 800_000_000)
        #expect(dialogSubscribes(server).count == count)
        #expect(registrar.registered)
        await registrar.stop()
    }

    /// `probation` with `retry-after` waits that long, then subscribes again (well before the 3.6 s refresh).
    @Test func probationWaitsForRetryAfter() async throws {
        let server = Self.friendlyServer()
        let registrar = registrar(server)
        try await registrar.connectAndRegister()
        await waitFor { registrar.subscribeStatus["dialog"] == 200 }
        let count = dialogSubscribes(server).count
        server.inject(try subscriptionNotify(server, state: "terminated;reason=probation;retry-after=1"))
        await waitFor { registrar.notifyCounts["dialog"] == 1 }
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(dialogSubscribes(server).count == count)
        await waitFor({ self.dialogSubscribes(server).count > count }, seconds: 1.5)
        #expect(dialogSubscribes(server).count > count)
        await registrar.stop()
    }

    /// A request inside a dialog (To-tag set) for a call that no longer exists on this Mac.
    func staleInDialog(_ method: String, id: String) throws -> Data {
        try SIPMessage.encode("\(method) sip:gruu@samsungims.com SIP/2.0", headers: [
            ("Via", "SIP/2.0/TLS pcscf.example.invalid;branch=z9hG4bK\(id)"), ("From", "<sip:caller@samsungims.com>;tag=c"),
            ("To", "<sip:LINE1@samsungims.com>;tag=ended"), ("Call-ID", "gone-\(id)"), ("CSeq", "11 \(method)"),
            ("Contact", "<sip:peer@sbc.example.invalid;transport=tls>"),
        ])
    }

    /// A re-INVITE for a call already over must not ring as a new call: 481, no IncomingCall.
    @Test func reinviteOfAnEndedCallGets481AndDoesNotRing() async throws {
        let server = Self.friendlyServer()
        let registrar = registrar(server)
        registrar.ringsIncoming = true
        let rang = Notified()
        registrar.onIncomingCall = { rang.record($0.callID) }
        try await registrar.connectAndRegister()
        server.inject(try staleInDialog("INVITE", id: "ri"))
        await waitFor { server.sent.contains { $0.status != nil && $0.cseq?.method == "INVITE" && $0.status != 100 } }
        let answers = server.sent.filter { $0.status != nil && $0.cseq?.method == "INVITE" }
        #expect(answers.map(\.status) == [481])
        #expect(registrar.incomingCalls.isEmpty && rang.events.isEmpty)
        await registrar.stop()
    }

    @Test func updateOutsideAnyDialogGets481() async throws {
        let server = Self.friendlyServer()
        let registrar = registrar(server)
        try await registrar.connectAndRegister()
        for method in ["UPDATE", "INFO", "PRACK"] { server.inject(try staleInDialog(method, id: method.lowercased())) }
        await waitFor { ["UPDATE", "INFO", "PRACK"].allSatisfy { m in server.sent.contains { $0.status != nil && $0.cseq?.method == m } } }
        for method in ["UPDATE", "INFO", "PRACK"] {
            #expect(server.sent.first { $0.status != nil && $0.cseq?.method == method }?.status == 481)
        }
        await registrar.stop()
    }

    /// The NOTIFYs of our own subscriptions carry a To-tag too: they are still acknowledged with 200.
    @Test func subscriptionNotifyWithToTagIsStillAccepted() async throws {
        let server = Self.friendlyServer()
        let registrar = registrar(server)
        try await registrar.connectAndRegister()
        await waitFor { registrar.subscribeStatus["dialog"] == 200 }
        server.inject(try subscriptionNotify(server, state: "active;expires=3600"))
        await waitFor { server.sent.contains { $0.status != nil && $0.cseq?.method == "NOTIFY" } }
        #expect(server.sent.first { $0.status != nil && $0.cseq?.method == "NOTIFY" }?.status == 200)
        #expect(registrar.notifyCounts["dialog"] == 1)
        await registrar.stop()
    }

    /// A NOTIFY without an `Event` header gets a bare 200, To-tag or not, and counts for no subscription.
    @Test(arguments: ["", ";tag=t"]) func notifyWithoutEventIsOnlyAcknowledged(toTag: String) async throws {
        let server = Self.friendlyServer()
        let registrar = registrar(server)
        let notified = Notified()
        registrar.onNotify = { notified.record($0) }
        try await registrar.connectAndRegister()
        server.inject(try SIPMessage.encode("NOTIFY sip:gruu@samsungims.com SIP/2.0", headers: [
            ("Via", "SIP/2.0/TLS pcscf.example.invalid;branch=z9hG4bKne"), ("From", "<sip:server@samsungims.com>;tag=s"),
            ("To", "<sip:LINE1@samsungims.com>" + toTag), ("Call-ID", "no-event"), ("CSeq", "1 NOTIFY"),
            ("Subscription-State", "terminated"),
        ]))
        await waitFor { server.sent.contains { $0.status != nil && $0.cseq?.method == "NOTIFY" } }
        let answers = server.sent.filter { $0.status != nil && $0.cseq?.method == "NOTIFY" }
        #expect(answers.map(\.status) == [200])
        #expect(answers.first?.header("to") == "<sip:LINE1@samsungims.com>" + toTag)
        #expect(registrar.requestCounts["NOTIFY"] == 1)
        #expect(registrar.notifyCounts.isEmpty && notified.events.isEmpty)
        await registrar.stop()
    }

    @Test func optionsAndOtherRequestsAreAnswered() async throws {
        let server = Self.friendlyServer()
        let registrar = registrar(server)
        try await registrar.connectAndRegister()
        func request(_ method: String, id: String) throws -> Data {
            try SIPMessage.encode("\(method) sip:gruu@samsungims.com SIP/2.0", headers: [
                ("Via", "SIP/2.0/TLS pcscf.example.invalid;branch=z9hG4bK\(id)"), ("From", "<sip:caller@samsungims.com>;tag=c"),
                ("To", "<sip:LINE1@samsungims.com>"), ("Call-ID", "call-\(id)"), ("CSeq", "1 \(method)"),
            ])
        }
        server.inject(try request("OPTIONS", id: "o"))
        server.inject(try request("MESSAGE", id: "m"))
        await waitFor { ["OPTIONS", "MESSAGE"].allSatisfy { m in server.sent.contains { $0.status != nil && $0.cseq?.method == m } } }
        #expect(server.sent.filter { $0.status != nil && $0.cseq?.method == "MESSAGE" }.map(\.status) == [200])
        #expect(server.sent.contains { $0.status == 200 && $0.cseq?.method == "OPTIONS" && $0.header("allow") != nil })
        await registrar.stop()
    }

    @Test func unhandledInviteIsDeclinedOnThisLegOnly() async throws {
        let server = Self.friendlyServer()
        let registrar = registrar(server)
        try await registrar.connectAndRegister()
        server.inject(try SIPMessage.encode("INVITE sip:gruu@samsungims.com SIP/2.0", headers: [
            ("Via", "SIP/2.0/TLS pcscf.example.invalid;branch=z9hG4bKinv"), ("From", "<sip:caller@samsungims.com>;tag=c"),
            ("To", "<sip:LINE1@samsungims.com>"), ("Call-ID", "call-x"), ("CSeq", "1 INVITE"),
        ]))
        await waitFor { server.sent.contains { $0.cseq?.method == "INVITE" } }
        let answer = try #require(server.sent.first { $0.cseq?.method == "INVITE" })
        #expect(answer.status == 480) // never a 6xx, which would end the call on the phone too
        await registrar.stop()
    }

    @Test func refreshesRegistrationAndSendsKeepalives() async throws {
        let server = Self.friendlyServer()
        let registrar = registrar(server)
        try await registrar.connectAndRegister()
        await waitFor { registrar.registerCount >= 2 && server.keepaliveCount >= 1 }
        #expect(registrar.registerCount >= 2)
        #expect(server.keepaliveCount >= 1)
        // Re-REGISTER keeps the same Call-ID with a higher CSeq.
        let registers = server.sent.filter { $0.method == "REGISTER" && $0.header("expires") != "0" }
        #expect(Set(registers.compactMap(\.callID)).count == 1)
        #expect(registers.compactMap { $0.cseq?.number } == registers.compactMap { $0.cseq?.number }.sorted())
        await registrar.stop()
    }

    @Test func stopUnregistersAndClosesWithoutCallingBack() async throws {
        let server = Self.friendlyServer()
        let registrar = registrar(server)
        try await registrar.connectAndRegister()
        let closed = Notified()
        registrar.onClosed = { _ in closed.record("closed") }
        let code = await registrar.stop()
        #expect(code == 200)
        #expect(server.sent.last { $0.method == "REGISTER" }?.header("expires") == "0")
        #expect(server.closed && !registrar.registered && closed.events.isEmpty)
    }

    @Test func serverDroppingTheConnectionIsReported() async throws {
        let server = Self.friendlyServer()
        let registrar = registrar(server)
        try await registrar.connectAndRegister()
        let closed = Notified()
        registrar.onClosed = { _ in closed.record("closed") }
        server.close()
        await waitFor { closed.events.count == 1 }
        #expect(closed.events == ["closed"] && !registrar.registered)
    }
}

@MainActor @Suite struct SIPDispatcherTests {
    final class Dialog: SIPDialogHandling {
        let callID: String
        var received: [String] = []
        var lost = false
        var onLost: (() -> Void)?
        init(_ id: String) { callID = id }
        func handle(_ message: SIPMessage) { received.append(message.startLine) }
        func transportLost() { lost = true; onLost?() }
    }

    func message(_ start: String, callID: String, cseq: String = "1 BYE", branch: String = "z9hG4bKx") throws -> SIPMessage {
        var stream = SIPStream()
        try stream.append(SIPMessage.encode(start, headers: [
            ("Via", "SIP/2.0/WS a.invalid;branch=\(branch)"), ("Call-ID", callID), ("CSeq", cseq),
        ]))
        return try #require(try stream.next())
    }

    /// A request waits for the same branch and method as the dialog's responses: only a response outside the dialog answers it.
    @Test func dialogMessagesAreNeverDropped() async throws {
        let sent = Notified()
        let dispatcher = SIPDispatcher { _ in sent.record("sent") }
        let waiting = Task { @MainActor in
            try await dispatcher.request("INVITE sip:x SIP/2.0", headers: [], branch: "z9hG4bKx", method: "INVITE", timeout: 5)
        }
        await CallingRegistrarTests().waitFor { !sent.events.isEmpty }
        let dialog = Dialog("c1")
        dispatcher.register(dialog: dialog)
        dispatcher.handle(try message("BYE sip:a SIP/2.0", callID: "c1"))
        dispatcher.handle(try message("SIP/2.0 200 OK", callID: "c1", cseq: "2 INVITE"))
        #expect(dialog.received == ["BYE sip:a SIP/2.0", "SIP/2.0 200 OK"])
        dispatcher.unregister(dialog: dialog)
        dispatcher.handle(try message("SIP/2.0 180 Ringing", callID: "c1", cseq: "2 INVITE")) // provisional: still waiting
        dispatcher.handle(try message("SIP/2.0 486 Busy Here", callID: "c1", cseq: "2 INVITE"))
        #expect(try await waiting.value.status == 486)
        dispatcher.handle(try message("SIP/2.0 200 OK", callID: "c1", cseq: "2 INVITE")) // nobody is waiting any more
        #expect(dialog.received.count == 2)
        #expect(dispatcher.received == 5)
    }

    @Test func nothingIsSentDuringOrAfterShutdown() async throws {
        let sent = Notified()
        let dispatcher = SIPDispatcher { sent.record(String(decoding: $0, as: UTF8.self)) }
        dispatcher.send(Data("before".utf8))
        await CallingRegistrarTests().waitFor { !sent.events.isEmpty }
        let dialog = Dialog("c3")
        dialog.onLost = { dispatcher.send(Data("during".utf8)) }
        dispatcher.register(dialog: dialog)
        dispatcher.shutdown()
        dispatcher.send(Data("after".utf8))
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(dialog.lost && sent.events == ["before"])
    }

    @Test func strayByeGets481() async throws {
        let sent = Notified()
        let dispatcher = SIPDispatcher { sent.record(String(decoding: $0.prefix(20), as: UTF8.self)) }
        dispatcher.handle(try message("BYE sip:a SIP/2.0", callID: "nobody"))
        await Task.yield()
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(sent.events.first?.hasPrefix("SIP/2.0 481") == true)
    }

    @Test func shutdownFailsPendingRequestsAndNotifiesDialogs() async throws {
        let dispatcher = SIPDispatcher { _ in }
        let dialog = Dialog("c2")
        dispatcher.register(dialog: dialog)
        let task = Task { @MainActor in
            try await dispatcher.request("OPTIONS sip:x SIP/2.0", headers: [("Via", "SIP/2.0/WS a;branch=b1"), ("Call-ID", "r"), ("CSeq", "1 OPTIONS")],
                                         branch: "b1", method: "OPTIONS", timeout: 5)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        dispatcher.shutdown()
        await #expect(throws: GalaxyError.self) { try await task.value }
        #expect(dialog.lost && dispatcher.closed)
    }

    @Test func requestTimesOut() async throws {
        let dispatcher = SIPDispatcher { _ in }
        await #expect(throws: GalaxyError.self) {
            try await dispatcher.request("OPTIONS sip:x SIP/2.0", headers: [("Via", "SIP/2.0/WS a;branch=b2"), ("Call-ID", "r"), ("CSeq", "1 OPTIONS")],
                                         branch: "b2", method: "OPTIONS", timeout: 0.05)
        }
    }
}

@Suite struct SIPSupportTests {
    @Test func headerParsingHelpers() {
        #expect(SIPMessage.splitList("<sip:a;x=1,2>, \"b,c\" <sip:d>, e") == ["<sip:a;x=1,2>", "\"b,c\" <sip:d>", "e"])
        #expect(SIPMessage.parameter("tag", in: "<sip:a@b>;tag=abc;x=1") == "abc")
        #expect(SIPMessage.parameter("branch", in: "SIP/2.0/WS h;branch=z9hG4bK1") == "z9hG4bK1")
        #expect(SIPMessage.parameter("tag", in: "<sip:a@b;tag=inside>") == nil) // URI parameters are not header parameters
        #expect(SIPMessage.uri(of: "\"Bob\" <sip:bob@x>;tag=1") == "sip:bob@x")
        #expect(SIPMessage.uri(of: "sip:bob@x;tag=1") == "sip:bob@x")
        #expect(SIPBuild.stripTag("<sip:a>;tag=zz;x=1") == "<sip:a>;x=1")
        #expect(SIPBuild.quoted("a\"b\r\nc") == "\"a\\\"bc\"")
        #expect(SIPBuild.newBranch().hasPrefix("z9hG4bK"))
    }

    /// A bare "=" parameter (empty name and value) is skipped instead of crashing.
    @Test func emptyParameterIsIgnored() {
        #expect(SIPMessage.parameter("branch", in: "SIP/2.0/WS host;=") == nil)
        #expect(SIPMessage.parameter("branch", in: "SIP/2.0/WS host;=;branch=z9hG4bK2") == "z9hG4bK2")
        #expect(SIPMessage.parameter("tag", in: "<sip:x@y>;=") == nil)
        let response = SIPMessage(startLine: "SIP/2.0 200 OK", headers: [
            .init(name: "via", value: "SIP/2.0/WS host;="),
            .init(name: "from", value: "<sip:x@y>;="),
        ], body: Data())
        #expect(response.branch == nil)
        #expect(response.tag(of: "from") == nil)
    }
}

final class Attempts: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    func record(_ value: String) { lock.withLock { list.append(value) } }
    var servers: [String] { lock.withLock { list } }
}

final class Notified: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    func record(_ value: String) { lock.withLock { list.append(value) } }
    var events: [String] { lock.withLock { list } }
}

// MARK: - Dead connection detection (RFC 5626 keepalive pongs)

@Suite struct SIPKeepalivePongTests {
    @Test func pongsAreCountedAndDoNotBreakTheNextMessage() throws {
        let invite = try SIPMessage.encode("INVITE sip:a SIP/2.0", headers: [("Call-ID", "c"), ("CSeq", "1 INVITE")])
        var stream = SIPStream()
        try stream.append(Data("\r\n".utf8))
        #expect(try stream.next() == nil)
        #expect(stream.keepalives == 1)
        try stream.append(Data("\r".utf8)) // a pong split across reads
        #expect(try stream.next() == nil)
        #expect(stream.keepalives == 1)
        try stream.append(Data("\n".utf8) + invite.prefix(10))
        #expect(try stream.next() == nil)
        #expect(stream.keepalives == 2)
        try stream.append(invite.dropFirst(10) + Data("\r\n".utf8) + invite)
        #expect(try stream.next()?.startLine == "INVITE sip:a SIP/2.0")
        #expect(try stream.next()?.callID == "c")
        #expect(stream.keepalives == 3)
        #expect(try stream.next() == nil)
    }
}

/// A scripted P-CSCF that answers each CRLFCRLF keepalive with a pong while `answersKeepalives` is set,
/// and swallows everything once `silent` is set, like a connection that died without a FIN.
final class PongingSIP: SIPTransport, @unchecked Sendable {
    let inner: ScriptedSIP
    private let lock = NSLock()
    private var pongs = 0
    private var answering: Bool
    private var deaf = false

    init(_ inner: ScriptedSIP, answersKeepalives: Bool = true) {
        self.inner = inner
        answering = answersKeepalives
    }

    var pongsReceived: Int { lock.withLock { pongs } }
    var silent: Bool {
        get { lock.withLock { deaf } }
        set { lock.withLock { deaf = newValue } }
    }

    func send(_ data: Data) async throws {
        let forward = lock.withLock { () -> Bool in
            if deaf { return false }
            if answering, data == Data("\r\n\r\n".utf8) { pongs += 1 }
            return true
        }
        if forward { try await inner.send(data) }
    }

    func receive() async throws -> SIPMessage { try await inner.receive() }
    func close() { inner.close() }
}

@MainActor @Suite struct CallingDeadConnectionTests {
    /// Keepalive and pong timeout shrunk; refreshes and subscription renewals pushed out of the way, so
    /// keepalives are the only traffic.
    nonisolated static var timing: RegistrarTiming {
        var timing = CallingRegistrarTests.fast
        timing.keepAlive = 0.1
        timing.pongTimeout = 0.1
        timing.minimumRefresh = 60
        return timing
    }

    func registrar(_ server: PongingSIP) -> SIPRegistrar {
        SIPRegistrar(context: CallingRegistrarTests.context(), wlanNodeID: "", connector: { _ in server },
                     timing: Self.timing, contextProvider: { CallingRegistrarTests.context() })
    }

    func waitFor(_ condition: @MainActor () -> Bool, seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    @Test func answeredKeepalivesKeepTheRegistration() async throws {
        let server = PongingSIP(CallingRegistrarTests.friendlyServer())
        let registrar = registrar(server)
        try await registrar.connectAndRegister()
        let closed = Notified()
        registrar.onClosed = { _ in closed.record("closed") }
        await waitFor({ server.inner.keepaliveCount >= 5 || !closed.events.isEmpty }, seconds: 3)
        #expect(server.inner.keepaliveCount >= 5)
        #expect(closed.events.isEmpty && registrar.registered && !server.inner.closed)
        await registrar.stop()
    }

    @Test func missingPongClosesTheRegistration() async throws {
        let server = PongingSIP(CallingRegistrarTests.friendlyServer())
        let registrar = registrar(server)
        try await registrar.connectAndRegister()
        let closed = Notified()
        registrar.onClosed = { _ in closed.record("closed") }
        await waitFor({ server.pongsReceived >= 1 }, seconds: 2)
        #expect(server.pongsReceived >= 1)
        server.silent = true
        // One keepalive interval plus one pong timeout, with margin; well under the request timeout.
        await waitFor({ !closed.events.isEmpty }, seconds: 1)
        #expect(closed.events == ["closed"])
        #expect(!registrar.registered && server.inner.closed)
    }

    /// Some P-CSCFs never answer keepalives: without a first pong the check stays off.
    @Test func serverThatNeverPongsIsNotDeclaredDead() async throws {
        let server = PongingSIP(CallingRegistrarTests.friendlyServer(), answersKeepalives: false)
        let registrar = registrar(server)
        try await registrar.connectAndRegister()
        let closed = Notified()
        registrar.onClosed = { _ in closed.record("closed") }
        await waitFor({ server.inner.keepaliveCount >= 5 || !closed.events.isEmpty }, seconds: 3)
        #expect(server.inner.keepaliveCount >= 5)
        #expect(closed.events.isEmpty && registrar.registered)
        await registrar.stop()
    }
}
