import Foundation
import Testing
@testable import GalaxyCore

/// Synthetic data only: documentation addresses, fake keys, a made-up caller.
@MainActor @Suite struct CallingIncomingCallTests {
    let offerKey = Data((0..<30).map { UInt8($0) })

    func offer(direction: String = "sendrecv", key: Data? = nil) -> String {
        "v=0\r\no=- 9 9 IN IP4 203.0.113.5\r\ns=-\r\nc=IN IP4 203.0.113.5\r\nt=0 0\r\nm=audio 30000 RTP/SAVP 116 120\r\n"
            + "a=rtpmap:116 AMR-WB/16000/1\r\na=fmtp:116 mode-set=0,1,2\r\na=rtpmap:120 telephone-event/16000\r\n"
            + "a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:\((key ?? offerKey).base64EncodedString())\r\n"
            + "a=\(direction)\r\na=ptime:20\r\n"
    }

    /// The same offer with the direction before the first `m=`, as the default of every section, and none in the audio's.
    func sessionOffer(direction: String) -> String {
        offer().replacingOccurrences(of: "a=sendrecv\r\n", with: "")
            .replacingOccurrences(of: "m=audio", with: "a=\(direction)\r\nm=audio")
    }

    func invite(_ id: String = "a", from: String = "\"+39 333 000 0000\" <sip:00000000000000000000000000000000000000000000000001@samsungims.com>",
                body: String? = nil) throws -> Data {
        try SIPMessage.encode("INVITE sip:gruu@samsungims.com SIP/2.0", headers: [
            ("Via", "SIP/2.0/TLS pcscf.example.invalid;branch=z9hG4bK\(id)"),
            ("Record-Route", "<sip:pcscf.example.invalid;lr>"), ("Record-Route", "<sip:scscf.example.invalid;lr>"),
            ("From", from + ";tag=caller\(id)"), ("To", "<sip:LINE1@samsungims.com>"),
            ("Call-ID", "call-\(id)"), ("CSeq", "10 INVITE"), ("Contact", "<sip:peer@sbc.example.invalid;transport=tls>"),
            ("Content-Type", "application/sdp"),
        ], body: Data((body ?? offer()).utf8))
    }

    /// An in-dialog request from the network, with the tag of our 180.
    func request(_ method: String, id: String = "a", cseq: Int, toTag: String, branch: String, body: String? = nil) throws -> Data {
        var headers: [(String, String)] = [
            ("Via", "SIP/2.0/TLS pcscf.example.invalid;branch=z9hG4bK\(branch)"),
            ("From", "<sip:caller@samsungims.com>;tag=caller\(id)"), ("To", "<sip:LINE1@samsungims.com>;tag=\(toTag)"),
            ("Call-ID", "call-\(id)"), ("CSeq", "\(cseq) \(method)"),
        ]
        if body != nil { headers.append(("Content-Type", "application/sdp")) }
        return try SIPMessage.encode("\(method) sip:gruu@samsungims.com SIP/2.0", headers: headers, body: Data((body ?? "").utf8))
    }

    func setUp() async throws -> (ScriptedSIP, SIPRegistrar, Recorder) {
        let server = CallingRegistrarTests.friendlyServer()
        let registrar = SIPRegistrar(context: CallingRegistrarTests.context(), wlanNodeID: "", connector: { _ in server },
                                     timing: CallingRegistrarTests.fast, contextProvider: { CallingRegistrarTests.context() })
        registrar.ringsIncoming = true
        let recorder = Recorder()
        registrar.onIncomingCall = { call in
            if call.onMedia == nil { call.onMedia = { recorder.media.append($0) } }
            recorder.states.append(call.state)
        }
        try await registrar.connectAndRegister()
        return (server, registrar, recorder)
    }

    func responses(_ server: ScriptedSIP, _ method: String) -> [SIPMessage] {
        server.sent.filter { $0.status != nil && $0.cseq?.method == method }
    }

    func ringing(_ server: ScriptedSIP, _ registrar: SIPRegistrar, id: String = "a", body: String? = nil) async throws -> (IncomingCall, String) {
        server.inject(try invite(id, body: body))
        await waitFor { self.responses(server, "INVITE").contains { $0.status == 180 && $0.callID == "call-\(id)" } }
        let call = try #require(registrar.incomingCalls.first { $0.callID == "call-\(id)" })
        let tag = try #require(responses(server, "INVITE").first { $0.status == 180 }?.tag(of: "to"))
        return (call, tag)
    }

    @Test func callerIDComesFromTheDisplayNameNotTheSubscriberToken() async throws {
        let (server, registrar, _) = try await setUp()
        let (call, _) = try await ringing(server, registrar)
        #expect(call.caller.number == "+393330000000")
        #expect(call.caller.name.isEmpty && call.caller.label == "+393330000000")
        await registrar.stop()
    }

    @Test func callerIDCases() throws {
        func id(_ from: String?, pai: String? = nil) throws -> CallerID {
            var headers: [(String, String)] = [("Call-ID", "x"), ("CSeq", "1 INVITE")]
            if let from { headers.append(("From", from)) }
            if let pai { headers.append(("P-Asserted-Identity", pai)) }
            var stream = SIPStream()
            try stream.append(SIPMessage.encode("INVITE sip:x SIP/2.0", headers: headers))
            return CallerID.from(invite: try #require(try stream.next()))
        }
        #expect(try id("\"Mario Rossi\" <sip:1@x>;tag=1", pai: "\"0612345678\" <sip:2@x>") == CallerID(number: "0612345678", name: "Mario Rossi"))
        #expect(try id("<sip:00000000000000000000000000001@x>;tag=1", pai: "<tel:+3906123456>") == CallerID(number: "+3906123456", name: ""))
        #expect(try id("\"unknown\" <sip:1@x>;tag=1").label.isEmpty)
        #expect(try id("<sip:00000000000000000000000000000000000000000001@x>;tag=1").number.isEmpty) // opaque token is never a number
        #expect(try id("<sip:1@x>;tag=1", pai: "<TEL:+3906123456>").number == "+3906123456")
        #expect(try id("<tel:+3906123456>;tag=1", pai: "<tel:anonymous>").number == "+3906123456") // an unusable address is skipped
        // With a number in both headers, From wins as a display name and P-Asserted-Identity as an address.
        #expect(try id("\"0612345678\" <sip:1@x>;tag=1", pai: "\"0698765432\" <sip:2@x>") == CallerID(number: "0612345678", name: ""))
        #expect(try id("<tel:0612345678>;tag=1", pai: "<tel:0698765432>") == CallerID(number: "0698765432", name: ""))
        #expect(try id("\"0612345678\" <sip:1@x>;tag=1", pai: "<tel:0698765432>").number == "0612345678") // names before addresses
        #expect(try id(nil) == CallerID(number: "", name: ""))
    }

    @Test func answerSendsSDPThenTheACKMakesTheCallActive() async throws {
        let (server, registrar, recorder) = try await setUp()
        let (call, tag) = try await ringing(server, registrar)
        let plan = try call.accept(localIP: "192.0.2.10", port: 50000)
        #expect(plan.remoteIP == "203.0.113.5" && plan.remotePort == 30000 && plan.inboundKey == offerKey)
        await waitFor { self.responses(server, "INVITE").contains { $0.status == 200 } }
        let ok = try #require(responses(server, "INVITE").first { $0.status == 200 })
        #expect(ok.tag(of: "to") == tag)
        #expect(ok.header("content-type") == "application/sdp" && ok.header("contact") == "<sip:gruu@samsungims.com>")
        #expect(ok.values("record-route").count == 2)
        let answer = try SDP.parse(try #require(ok.bodyText))
        #expect(answer.ip == "192.0.2.10" && answer.port == 50000 && answer.cryptos.first?.key == plan.outboundKey)
        #expect(call.state == .connecting && recorder.media == [.start(plan)])

        server.inject(try request("ACK", cseq: 10, toTag: tag, branch: "ack"))
        await waitFor { call.state == .active }
        #expect(call.state == .active)
        await registrar.stop()
    }

    @Test func remoteHangupStopsTheMedia() async throws {
        let (server, registrar, recorder) = try await setUp()
        let (call, tag) = try await ringing(server, registrar)
        _ = try call.accept(localIP: "192.0.2.10", port: 50000)
        server.inject(try request("ACK", cseq: 10, toTag: tag, branch: "ack"))
        server.inject(try request("BYE", cseq: 11, toTag: tag, branch: "bye"))
        // Responses go out through the dispatcher's async outbox: wait for the 200 itself, not just the state.
        await waitFor { call.isOver && !self.responses(server, "BYE").isEmpty }
        #expect(call.state == .ended(.remoteHangup))
        #expect(responses(server, "BYE").map(\.status) == [200])
        #expect(recorder.media.last == .stop && recorder.media.count == 2) // started, then stopped once
        #expect(registrar.incomingCalls.isEmpty)
        await registrar.stop()
    }

    @Test func localHangupSendsAByeAlongTheRecordedRoute() async throws {
        let (server, registrar, recorder) = try await setUp()
        let (call, tag) = try await ringing(server, registrar)
        _ = try call.accept(localIP: "192.0.2.10", port: 50000)
        server.inject(try request("ACK", cseq: 10, toTag: tag, branch: "ack"))
        await waitFor { call.state == .active }
        call.hangUp()
        await waitFor { server.sent.contains { $0.method == "BYE" } }
        let bye = try #require(server.sent.first { $0.method == "BYE" })
        #expect(bye.requestURI == "sip:peer@sbc.example.invalid;transport=tls")
        #expect(bye.values("route") == ["<sip:pcscf.example.invalid;lr>", "<sip:scscf.example.invalid;lr>"])
        #expect(bye.tag(of: "from") == tag && bye.tag(of: "to") == "callera")
        #expect(bye.header("from")?.hasPrefix("<sip:LINE1@samsungims.com>") == true)
        // The friendly server answers every request with 200, so the BYE's 200 ends the call.
        await waitFor { call.isOver }
        #expect(call.state == .ended(.localHangup) && recorder.media.last == .stop)
        await registrar.stop()
    }

    /// The answer to the BYE may be lost: the audio doesn't wait for it, and nothing that arrives meanwhile starts it again.
    @Test func hangingUpStopsTheMediaBeforeTheAnswerToTheBye() async throws {
        let (server, registrar, recorder) = try await setUp()
        let (call, tag) = try await ringing(server, registrar)
        let plan = try call.accept(localIP: "192.0.2.10", port: 50000)
        server.inject(try request("ACK", cseq: 10, toTag: tag, branch: "ack"))
        await waitFor { call.state == .active }
        let answer = server.reply
        server.reply = { $0.method == "BYE" ? [] : answer($0) } // answered below
        call.hangUp()
        #expect(call.state == .ending && recorder.media == [.start(plan), .stop])
        await waitFor { server.sent.contains { $0.method == "BYE" } }
        let bye = try #require(server.sent.first { $0.method == "BYE" })

        let moved = offer(direction: "sendonly").replacingOccurrences(of: "203.0.113.5", with: "203.0.113.9")
        server.inject(try request("UPDATE", cseq: 11, toTag: tag, branch: "upd", body: moved))
        server.inject(try request("INVITE", cseq: 12, toTag: tag, branch: "hold", body: moved))
        await waitFor { self.responses(server, "INVITE").contains { $0.cseq?.number == 12 } }
        #expect(responses(server, "UPDATE").map(\.status) == [200])
        #expect(responses(server, "INVITE").last?.status == 491)
        #expect(call.state == .ending && recorder.media == [.start(plan), .stop])

        server.inject(try SIPBuild.response(to: bye, code: 200, reason: "OK"))
        await waitFor { call.isOver }
        #expect(call.state == .ended(.localHangup) && recorder.media == [.start(plan), .stop])
        #expect(server.sent.filter { $0.method == "BYE" }.count == 1)
        await registrar.stop()
    }

    /// Stopping the audio takes the main thread for as long as the audio devices need: the BYE leaves meanwhile.
    @Test func theByeDoesNotWaitForTheMediaToStop() async throws {
        let (server, registrar, _) = try await setUp()
        let (call, tag) = try await ringing(server, registrar)
        _ = try call.accept(localIP: "192.0.2.10", port: 50000)
        server.inject(try request("ACK", cseq: 10, toTag: tag, branch: "ack"))
        await waitFor { call.state == .active }
        let byeSent = DispatchSemaphore(value: 0)
        let answer = server.reply
        server.reply = { if $0.method == "BYE" { byeSent.signal() }; return answer($0) }
        var sentMeanwhile: [Bool] = []
        call.onMedia = { if $0 == .stop { sentMeanwhile.append(byeSent.wait(timeout: .now() + 5) == .success) } }
        call.hangUp()
        await waitFor { call.isOver }
        #expect(call.state == .ended(.localHangup) && sentMeanwhile == [true])
        await registrar.stop()
    }

    /// Both sides hang up at once: the BYE of the network crosses ours and ends the call, without a second stop.
    @Test func aByeThatCrossesOursStopsTheMediaOnce() async throws {
        let (server, registrar, recorder) = try await setUp()
        let (call, tag) = try await ringing(server, registrar)
        let plan = try call.accept(localIP: "192.0.2.10", port: 50000)
        server.inject(try request("ACK", cseq: 10, toTag: tag, branch: "ack"))
        await waitFor { call.state == .active }
        let answer = server.reply
        server.reply = { $0.method == "BYE" ? [] : answer($0) }
        call.hangUp()
        server.inject(try request("BYE", cseq: 11, toTag: tag, branch: "bye"))
        await waitFor { call.isOver && !self.responses(server, "BYE").isEmpty }
        #expect(call.state == .ended(.localHangup) && responses(server, "BYE").map(\.status) == [200])
        #expect(recorder.media == [.start(plan), .stop])
        await registrar.stop()
    }

    @Test func hangingUpBeforeTheAckSendsTheByeOnlyAfterIt() async throws {
        let (server, registrar, recorder) = try await setUp()
        let (call, tag) = try await ringing(server, registrar)
        _ = try call.accept(localIP: "192.0.2.10", port: 50000)
        call.hangUp()
        #expect(call.state == .ending)
        #expect(recorder.media.last == .stop) // the audio stops at once, the BYE waits
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(!server.sent.contains { $0.method == "BYE" }) // RFC 3261 15: no BYE before the ACK

        server.inject(try request("ACK", cseq: 10, toTag: tag, branch: "ack"))
        await waitFor { server.sent.contains { $0.method == "BYE" } }
        #expect(server.sent.filter { $0.method == "BYE" }.count == 1)
        await waitFor { call.isOver }
        #expect(call.state == .ended(.localHangup) && call.connectedAt == nil)
        #expect(recorder.media.filter { $0 == .stop }.count == 1)
        await registrar.stop()
    }

    @Test func cancelThatCrossesTheAnswerGets200AndNoEffect() async throws {
        let (server, registrar, recorder) = try await setUp()
        let (call, tag) = try await ringing(server, registrar)
        _ = try call.accept(localIP: "192.0.2.10", port: 50000)
        server.inject(try request("CANCEL", cseq: 10, toTag: "", branch: "a")) // same branch as the INVITE
        await waitFor { !self.responses(server, "CANCEL").isEmpty }
        #expect(responses(server, "CANCEL").map(\.status) == [200])
        #expect(!responses(server, "INVITE").contains { $0.status == 487 })
        #expect(call.state == .connecting)

        server.inject(try request("CANCEL", cseq: 10, toTag: "", branch: "other")) // no such transaction
        await waitFor { self.responses(server, "CANCEL").count == 2 }
        #expect(responses(server, "CANCEL").map(\.status) == [200, 481])

        server.inject(try request("ACK", cseq: 10, toTag: tag, branch: "ack"))
        await waitFor { call.state == .active }
        #expect(call.state == .active && recorder.media.count == 1)
        await registrar.stop()
    }

    @Test func holdAndResumeMirrorTheDirectionWithTheSameKeys() async throws {
        let (server, registrar, recorder) = try await setUp()
        let (call, tag) = try await ringing(server, registrar)
        let plan = try call.accept(localIP: "192.0.2.10", port: 50000)
        server.inject(try request("ACK", cseq: 10, toTag: tag, branch: "ack"))
        await waitFor { call.state == .active }

        server.inject(try request("INVITE", cseq: 11, toTag: tag, branch: "hold", body: offer(direction: "sendonly")))
        await waitFor { call.onHold && self.responses(server, "INVITE").contains { $0.status == 200 && $0.cseq?.number == 11 } }
        let held = try #require(responses(server, "INVITE").last { $0.status == 200 && $0.cseq?.number == 11 })
        let heldSDP = try SDP.parse(try #require(held.bodyText))
        #expect(heldSDP.direction == "recvonly" && heldSDP.cryptos.first?.key == plan.outboundKey && held.bodyText?.contains(" 2 IN IP4 ") == true)
        #expect(recorder.media.last == .direction("recvonly"))

        server.inject(try request("INVITE", cseq: 12, toTag: tag, branch: "resume", body: offer()))
        await waitFor { !call.onHold }
        #expect(recorder.media.last == .direction("sendrecv"))

        // A changed key cannot be honored: 488, the call goes on.
        server.inject(try request("INVITE", cseq: 13, toTag: tag, branch: "rekey", body: offer(key: Data(repeating: 9, count: 30))))
        await waitFor { self.responses(server, "INVITE").contains { $0.cseq?.number == 13 } }
        #expect(responses(server, "INVITE").last { $0.cseq?.number == 13 }?.status == 488)
        #expect(call.state == .active)
        await registrar.stop()
    }

    @Test func callAnsweredOnHoldResumesToSendAndReceive() async throws {
        let (server, registrar, recorder) = try await setUp()
        let (call, tag) = try await ringing(server, registrar, body: offer(direction: "inactive"))
        let plan = try call.accept(localIP: "192.0.2.10", port: 50000)
        #expect(plan.direction == "inactive" && !plan.sendsAudio && !plan.receivesAudio && call.onHold)
        server.inject(try request("ACK", cseq: 10, toTag: tag, branch: "ack"))
        await waitFor { call.state == .active }

        server.inject(try request("INVITE", cseq: 11, toTag: tag, branch: "resume", body: offer()))
        await waitFor { recorder.media.count == 2 }
        #expect(recorder.media.last == .direction("sendrecv"))
        #expect(!call.onHold)

        // A later UPDATE answers from the resumed direction, not the one of the initial answer.
        server.inject(try request("UPDATE", cseq: 12, toTag: tag, branch: "upd", body: offer()))
        await waitFor { !self.responses(server, "UPDATE").isEmpty }
        #expect(recorder.media.count == 2) // same plan: nothing to replace
        await registrar.stop()
    }

    @Test func updateReplacesTheMediaPlan() async throws {
        let (server, registrar, recorder) = try await setUp()
        let (call, tag) = try await ringing(server, registrar)
        let plan = try call.accept(localIP: "192.0.2.10", port: 50000)
        server.inject(try request("ACK", cseq: 10, toTag: tag, branch: "ack"))
        let moved = offer().replacingOccurrences(of: "203.0.113.5", with: "203.0.113.9")
        server.inject(try request("UPDATE", cseq: 11, toTag: tag, branch: "upd", body: moved))
        await waitFor { recorder.media.count == 2 && !self.responses(server, "UPDATE").isEmpty }
        guard case .replace(let updated) = recorder.media.last else { Issue.record("no replace"); return }
        #expect(updated.remoteIP == "203.0.113.9" && updated.outboundKey == plan.outboundKey)
        let ok = try #require(responses(server, "UPDATE").first)
        let updatedSDP = try SDP.parse(try #require(ok.bodyText))
        #expect(ok.status == 200 && updatedSDP.port == 50000)
        await registrar.stop()
    }

    /// The network may hold with a re-INVITE or an UPDATE, and resume with an UPDATE either way.
    @Test(arguments: ["UPDATE", "INVITE"]) func updateHoldsAndResumesLikeAReinvite(holdMethod: String) async throws {
        let (server, registrar, recorder) = try await setUp()
        let (call, tag) = try await ringing(server, registrar)
        var held = try call.accept(localIP: "192.0.2.10", port: 50000)
        let plan = held
        held.direction = "recvonly"
        server.inject(try request("ACK", cseq: 10, toTag: tag, branch: "ack"))
        await waitFor { call.state == .active }
        recorder.follow(call)

        server.inject(try request(holdMethod, cseq: 11, toTag: tag, branch: "hold", body: offer(direction: "sendonly")))
        await waitFor { self.responses(server, holdMethod).contains { $0.cseq?.number == 11 } }
        #expect(call.onHold)
        #expect(recorder.steps == [.changed(onHold: true), .media(holdMethod == "UPDATE" ? .replace(held) : .direction("recvonly"))])
        let answer = try #require(responses(server, holdMethod).last { $0.cseq?.number == 11 })
        #expect(try answer.status == 200 && SDP.parse(#require(answer.bodyText)).direction == "recvonly")

        recorder.steps = []
        server.inject(try request("UPDATE", cseq: 12, toTag: tag, branch: "resume", body: offer()))
        await waitFor { self.responses(server, "UPDATE").contains { $0.cseq?.number == 12 } }
        #expect(!call.onHold)
        #expect(recorder.steps == [.changed(onHold: false), .media(.replace(plan))])
        await registrar.stop()
    }

    /// The direction may also be given once for the whole session, before the audio (RFC 8866 6.7).
    @Test(arguments: ["UPDATE", "INVITE"], ["sendonly", "inactive"])
    func sessionDirectionHoldsAndResumes(method: String, direction: String) async throws {
        let (server, registrar, recorder) = try await setUp()
        let (call, tag) = try await ringing(server, registrar)
        let plan = try call.accept(localIP: "192.0.2.10", port: 50000)
        server.inject(try request("ACK", cseq: 10, toTag: tag, branch: "ack"))
        await waitFor { call.state == .active }
        recorder.follow(call)

        // Held, then resumed: what the network offers and what our side does.
        for (cseq, offered, ours) in [(11, direction, direction == "sendonly" ? "recvonly" : "inactive"), (12, "sendrecv", "sendrecv")] {
            recorder.steps = []
            server.inject(try request(method, cseq: cseq, toTag: tag, branch: "b\(cseq)", body: sessionOffer(direction: offered)))
            await waitFor { self.responses(server, method).contains { $0.cseq?.number == cseq } }
            let answer = try #require(responses(server, method).last { $0.cseq?.number == cseq })
            #expect(answer.status == 200 && answer.bodyText?.contains("a=\(ours)\r\n") == true)
            var changed = plan
            changed.direction = ours
            #expect(call.onHold == (cseq == 11))
            #expect(recorder.steps == [.changed(onHold: cseq == 11), .media(method == "UPDATE" ? .replace(changed) : .direction(ours))])
        }
        await registrar.stop()
    }

    @Test func callOfferedOnHoldForTheWholeSessionIsAnsweredOnHold() async throws {
        let (server, registrar, _) = try await setUp()
        let (call, _) = try await ringing(server, registrar, body: sessionOffer(direction: "sendonly"))
        let plan = try call.accept(localIP: "192.0.2.10", port: 50000)
        #expect(plan.direction == "recvonly" && !plan.sendsAudio && plan.receivesAudio && call.onHold)
        await waitFor { self.responses(server, "INVITE").contains { $0.status == 200 } }
        #expect(responses(server, "INVITE").last { $0.status == 200 }?.bodyText?.contains("a=recvonly\r\n") == true)
        await registrar.stop()
    }

    @Test func updateHoldsBeforeTheAck() async throws {
        let (server, registrar, recorder) = try await setUp()
        let (call, tag) = try await ringing(server, registrar)
        var held = try call.accept(localIP: "192.0.2.10", port: 50000)
        held.direction = "inactive"
        recorder.follow(call)
        server.inject(try request("UPDATE", cseq: 11, toTag: tag, branch: "hold", body: offer(direction: "inactive")))
        await waitFor { !self.responses(server, "UPDATE").isEmpty }
        #expect(call.state == .connecting && call.onHold)
        #expect(recorder.steps == [.changed(onHold: true), .media(.replace(held))])
        await registrar.stop()
    }

    @Test func updateThatLeavesTheDirectionAloneNotifiesNobody() async throws {
        let (server, registrar, recorder) = try await setUp()
        let (call, tag) = try await ringing(server, registrar)
        var moved = try call.accept(localIP: "192.0.2.10", port: 50000)
        moved.remoteIP = "203.0.113.9"
        server.inject(try request("ACK", cseq: 10, toTag: tag, branch: "ack"))
        await waitFor { call.state == .active }
        recorder.follow(call)
        let other = offer().replacingOccurrences(of: "203.0.113.5", with: "203.0.113.9")
        server.inject(try request("UPDATE", cseq: 11, toTag: tag, branch: "same", body: offer()))
        server.inject(try request("UPDATE", cseq: 12, toTag: tag, branch: "moved", body: other))
        await waitFor { self.responses(server, "UPDATE").count == 2 }
        #expect(!call.onHold && recorder.steps == [.media(.replace(moved))])
        await registrar.stop()
    }

    @Test func updateAfterHangingUpBeforeTheAckNotifiesNobody() async throws {
        let (server, registrar, recorder) = try await setUp()
        let (call, tag) = try await ringing(server, registrar)
        _ = try call.accept(localIP: "192.0.2.10", port: 50000)
        call.hangUp()
        recorder.follow(call)
        server.inject(try request("UPDATE", cseq: 11, toTag: tag, branch: "hold", body: offer(direction: "sendonly")))
        await waitFor { !self.responses(server, "UPDATE").isEmpty }
        #expect(responses(server, "UPDATE").map(\.status) == [200])
        #expect(call.state == .ending && recorder.steps.isEmpty)
        await registrar.stop()
    }

    @Test func cancelWhileRingingIsAMissedCall() async throws {
        let (server, registrar, recorder) = try await setUp()
        let (call, tag) = try await ringing(server, registrar)
        server.inject(try request("CANCEL", cseq: 10, toTag: "", branch: "a"))
        await waitFor { call.isOver && self.responses(server, "INVITE").contains { $0.status == 487 } }
        #expect(call.state == .ended(.cancelled))
        #expect(responses(server, "CANCEL").map(\.status) == [200])
        #expect(responses(server, "INVITE").last?.status == 487 && responses(server, "INVITE").last?.tag(of: "to") == tag)
        #expect(recorder.media.isEmpty) // never answered: no audio
        await registrar.stop()
    }

    @Test func declineEndsTheCallWith603() async throws {
        let (server, registrar, _) = try await setUp()
        let (call, _) = try await ringing(server, registrar)
        call.decline()
        await waitFor { self.responses(server, "INVITE").contains { $0.status == 603 } }
        #expect(call.state == .ended(.declined))
        #expect(responses(server, "INVITE").last?.status == 603)
        await registrar.stop()
    }

    @Test func unusableOfferIsRefusedWith488() async throws {
        let (server, registrar, recorder) = try await setUp()
        let (call, _) = try await ringing(server, registrar, body: offer().replacingOccurrences(of: "RTP/SAVP", with: "RTP/AVP"))
        #expect(throws: GalaxyError.self) { try call.accept(localIP: "192.0.2.10", port: 50000) }
        await waitFor { self.responses(server, "INVITE").contains { $0.status == 488 } }
        #expect(call.isOver && recorder.media.isEmpty)
        await registrar.stop()
    }

    @Test func secondCallWhileTalkingIsBusy() async throws {
        let (server, registrar, _) = try await setUp()
        let (call, tag) = try await ringing(server, registrar)
        _ = try call.accept(localIP: "192.0.2.10", port: 50000)
        server.inject(try request("ACK", cseq: 10, toTag: tag, branch: "ack"))
        server.inject(try invite("b"))
        await waitFor { self.responses(server, "INVITE").contains { $0.callID == "call-b" } }
        #expect(responses(server, "INVITE").filter { $0.callID == "call-b" }.map(\.status) == [486])
        await registrar.stop()
    }

    @Test func stoppingHangsUpAnAnsweredCall() async throws {
        let (server, registrar, recorder) = try await setUp()
        let (call, tag) = try await ringing(server, registrar)
        _ = try call.accept(localIP: "192.0.2.10", port: 50000)
        server.inject(try request("ACK", cseq: 10, toTag: tag, branch: "ack"))
        await waitFor { call.state == .active }
        await registrar.stop()
        let bye = try #require(server.sent.firstIndex { $0.method == "BYE" })
        let unregister = try #require(server.sent.lastIndex { $0.method == "REGISTER" && $0.header("expires") == "0" })
        #expect(bye < unregister)
        #expect(call.state == .ended(.localHangup) && recorder.media.last == .stop)
    }

    /// Hung up here, the BYE still waiting for the ACK, then calls are turned off: the BYE goes out before the
    /// unregister, and an ACK that arrives during the unregister doesn't send another one.
    @Test(arguments: [false, true]) func stoppingSendsTheByeThatWaitsForTheAck(ackDuringUnregister: Bool) async throws {
        let (server, registrar, recorder) = try await setUp()
        let (call, tag) = try await ringing(server, registrar)
        _ = try call.accept(localIP: "192.0.2.10", port: 50000)
        call.hangUp()
        #expect(call.state == .ending)
        if ackDuringUnregister {
            let ack = try request("ACK", cseq: 10, toTag: tag, branch: "ack")
            let answer = server.reply
            server.reply = { message in
                (message.method == "REGISTER" && message.header("expires") == "0" ? [ack] : []) + answer(message)
            }
        }
        await registrar.stop()
        let byes = server.sent.indices.filter { server.sent[$0].method == "BYE" }
        let unregister = try #require(server.sent.lastIndex { $0.method == "REGISTER" && $0.header("expires") == "0" })
        #expect(byes.count == 1)
        #expect(byes.allSatisfy { $0 < unregister })
        #expect(call.state == .ended(.localHangup))
        #expect(recorder.media.filter { $0 == .stop }.count == 1)
    }

    @Test func stoppingDoesNotRepeatAByeAlreadySent() async throws {
        let (server, registrar, _) = try await setUp()
        let (call, tag) = try await ringing(server, registrar)
        _ = try call.accept(localIP: "192.0.2.10", port: 50000)
        server.inject(try request("ACK", cseq: 10, toTag: tag, branch: "ack"))
        await waitFor { call.state == .active }
        let answer = server.reply
        server.reply = { $0.method == "BYE" ? [] : answer($0) } // no answer: the call is still ending at the stop
        call.hangUp()
        await waitFor { server.sent.contains { $0.method == "BYE" } }
        #expect(call.state == .ending)
        await registrar.stop()
        #expect(server.sent.filter { $0.method == "BYE" }.count == 1)
    }

    @Test func staleCSeqIsRejected() async throws {
        let (server, registrar, _) = try await setUp()
        let (call, tag) = try await ringing(server, registrar)
        _ = try call.accept(localIP: "192.0.2.10", port: 50000)
        server.inject(try request("ACK", cseq: 10, toTag: tag, branch: "ack"))
        server.inject(try request("INFO", cseq: 9, toTag: tag, branch: "old"))
        await waitFor { !self.responses(server, "INFO").isEmpty }
        #expect(responses(server, "INFO").map(\.status) == [500])
        #expect(call.state == .active)
        await registrar.stop()
    }
}

@MainActor final class Recorder {
    var media: [IncomingCall.MediaEvent] = []
    var states: [IncomingCall.State] = []
    var steps: [Step] = []

    enum Step: Equatable {
        case changed(onHold: Bool)
        case media(IncomingCall.MediaEvent)
    }

    /// Records in `steps`, in order, what `call` reports from now on.
    func follow(_ call: IncomingCall) {
        let (onChange, onMedia) = (call.onChange, call.onMedia)
        call.onChange = { [unowned self] in steps.append(.changed(onHold: $0.onHold)); onChange?($0) }
        call.onMedia = { [unowned self] in steps.append(.media($0)); onMedia?($0) }
    }
}
