import Foundation
import Testing
@testable import GalaxyCore

private extension SIPRegistrar {
    var ringingCalls: [IncomingCall] { incomingCalls.filter(\.isRinging) }
}

@MainActor @Suite struct CallingRingingTests {
    func invite(_ id: String, require100rel: Bool = false) throws -> Data {
        var headers: [(String, String)] = [
            ("Via", "SIP/2.0/TLS pcscf.example.invalid;branch=z9hG4bK\(id)"),
            ("Record-Route", "<sip:pcscf.example.invalid;lr>"),
            ("From", "<sip:caller@samsungims.com>;tag=c\(id)"), ("To", "<sip:LINE1@samsungims.com>"),
            ("Call-ID", "call-\(id)"), ("CSeq", "1 INVITE"), ("Contact", "<sip:caller@pcscf.example.invalid>"),
            ("Content-Type", "application/sdp"),
        ]
        if require100rel { headers.append(("Require", "100rel")) }
        return try SIPMessage.encode("INVITE sip:gruu@samsungims.com SIP/2.0", headers: headers, body: Data("v=0\r\n".utf8))
    }

    func cancel(_ id: String) throws -> Data {
        try SIPMessage.encode("CANCEL sip:gruu@samsungims.com SIP/2.0", headers: [
            ("Via", "SIP/2.0/TLS pcscf.example.invalid;branch=z9hG4bK\(id)"),
            ("From", "<sip:caller@samsungims.com>;tag=c\(id)"), ("To", "<sip:LINE1@samsungims.com>"),
            ("Call-ID", "call-\(id)"), ("CSeq", "1 CANCEL"),
        ])
    }

    func setUp(ringTimeout: TimeInterval = 5) async throws -> (ScriptedSIP, SIPRegistrar) {
        let server = CallingRegistrarTests.friendlyServer()
        var timing = CallingRegistrarTests.fast
        timing.ringTimeout = ringTimeout
        let registrar = SIPRegistrar(context: CallingRegistrarTests.context(), wlanNodeID: "", connector: { _ in server },
                                     timing: timing, contextProvider: { CallingRegistrarTests.context() })
        registrar.ringsIncoming = true
        try await registrar.connectAndRegister()
        return (server, registrar)
    }

    func waitFor(_ condition: @MainActor () -> Bool) async {
        let end = Date().addingTimeInterval(2)
        while !condition(), Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    func answers(_ server: ScriptedSIP, _ method: String) -> [SIPMessage] {
        server.sent.filter { $0.status != nil && $0.cseq?.method == method }
    }

    @Test func ringsUntilTheNetworkCancels() async throws {
        let (server, registrar) = try await setUp()
        server.inject(try invite("a"))
        await waitFor { self.answers(server, "INVITE").count == 2 }
        let provisional = answers(server, "INVITE")
        #expect(provisional.map(\.status) == [100, 180])
        let ringing = provisional[1]
        let tag = try #require(ringing.tag(of: "to"))
        #expect(ringing.header("contact") == "<sip:gruu@samsungims.com>")
        #expect(ringing.header("record-route") == "<sip:pcscf.example.invalid;lr>")
        #expect(ringing.body.isEmpty) // no SDP: no audio path is ever opened
        #expect(registrar.ringingCalls.map(\.callID) == ["call-a"])
        #expect(registrar.requestCounts["INVITE"] == 1)

        server.inject(try cancel("a"))
        await waitFor { self.answers(server, "INVITE").count == 3 }
        #expect(answers(server, "CANCEL").map(\.status) == [200])
        let final = try #require(answers(server, "INVITE").last)
        #expect(final.status == 487 && final.tag(of: "to") == tag)
        #expect(registrar.ringingCalls.isEmpty)
        await registrar.stop()
    }

    @Test func reliableProvisionalIsNotAttempted() async throws {
        let (server, registrar) = try await setUp()
        server.inject(try invite("b", require100rel: true))
        // The 100 is written after the call is listed: wait for both, then check no 180 follows.
        await waitFor { !registrar.ringingCalls.isEmpty && !self.answers(server, "INVITE").isEmpty }
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(answers(server, "INVITE").map(\.status) == [100])
        await registrar.stop()
    }

    @Test func givesUpOnlyThisLegAfterTheTimeout() async throws {
        let (server, registrar) = try await setUp(ringTimeout: 0.1)
        server.inject(try invite("c"))
        await waitFor { self.answers(server, "INVITE").last?.status == 480 }
        #expect(answers(server, "INVITE").last?.status == 480) // never 6xx: the phone keeps ringing
        #expect(registrar.ringingCalls.isEmpty)
        await registrar.stop()
    }

    @Test func stoppingWhileRingingDeclinesTheLegBeforeUnregistering() async throws {
        let (server, registrar) = try await setUp()
        server.inject(try invite("d"))
        await waitFor { !registrar.ringingCalls.isEmpty }
        await registrar.stop()
        let declined = try #require(server.sent.firstIndex { $0.status == 480 && $0.cseq?.method == "INVITE" })
        let unregister = try #require(server.sent.lastIndex { $0.method == "REGISTER" && $0.header("expires") == "0" })
        #expect(declined < unregister)
        #expect(registrar.ringingCalls.isEmpty)
    }

    @Test func tooManyLegsAreBusy() async throws {
        let (server, registrar) = try await setUp()
        for i in 0..<(SIPRegistrar.maximumRingingLegs + 1) { server.inject(try invite("m\(i)")) }
        await waitFor { self.answers(server, "INVITE").contains { $0.status == 486 } }
        #expect(registrar.ringingCalls.count == SIPRegistrar.maximumRingingLegs)
        #expect(answers(server, "INVITE").filter { $0.status == 486 }.count == 1)
        await registrar.stop()
    }

    @Test func aSecondCallStillRingingIsNextWhenTheFirstEnds() async throws {
        let (server, registrar) = try await setUp()
        // "ended → next" each time a call ends, as the controller would see it.
        var handovers: [String] = []
        registrar.onIncomingCall = { [weak registrar] call in
            if call.isOver { handovers.append(call.callID + " → " + (registrar?.nextRingingCall?.callID ?? "none")) }
        }
        server.inject(try invite("a"))
        await waitFor { registrar.ringingCalls.count == 1 }
        server.inject(try invite("b"))
        server.inject(try invite("c"))
        await waitFor { registrar.ringingCalls.count == 3 }
        #expect(registrar.nextRingingCall?.callID == "call-a")

        // A's caller hangs up: B, the one that has rung the longest since, takes its place.
        server.inject(try cancel("a"))
        await waitFor { handovers.count == 1 }
        #expect(handovers == ["call-a → call-b"])
        #expect(registrar.ringingCalls.map(\.callID) == ["call-b", "call-c"])
        // B's leg was not answered on the network side: only A got a final response (sent asynchronously).
        await waitFor { self.answers(server, "INVITE").contains { $0.status == 487 } }
        #expect(answers(server, "INVITE").filter { ($0.status ?? 0) >= 200 }.map(\.callID) == ["call-a"])

        server.inject(try cancel("b"))
        server.inject(try cancel("c"))
        await waitFor { handovers.count == 3 }
        #expect(handovers == ["call-a → call-b", "call-b → call-c", "call-c → none"])
        await registrar.stop()
    }

    @Test(arguments: [false, true]) func endingEverythingHandsOverToNoCall(connectionLost: Bool) async throws {
        let (server, registrar) = try await setUp()
        var handovers: [String] = []
        registrar.onIncomingCall = { [weak registrar] call in
            if call.isOver { handovers.append(call.callID + " → " + (registrar?.nextRingingCall?.callID ?? "none")) }
        }
        server.inject(try invite("a"))
        server.inject(try invite("b"))
        await waitFor { registrar.ringingCalls.count == 2 }
        if connectionLost {
            server.close()
        } else {
            await registrar.stop() // calls turned off
        }
        await waitFor { handovers.count == 2 }
        // In any order: a lost connection ends its dialogs in no particular one.
        #expect(handovers.sorted() == ["call-a → none", "call-b → none"])
        if !connectionLost { #expect(answers(server, "INVITE").filter { $0.status == 480 }.count == 2) }
        await registrar.stop()
    }

    @Test func withoutRingingTheLegIsDeclinedAtOnce() async throws {
        let (server, registrar) = try await setUp()
        registrar.ringsIncoming = false
        server.inject(try invite("e"))
        await waitFor { !self.answers(server, "INVITE").isEmpty }
        #expect(answers(server, "INVITE").map(\.status) == [480])
        #expect(registrar.ringingCalls.isEmpty)
        await registrar.stop()
    }
}
