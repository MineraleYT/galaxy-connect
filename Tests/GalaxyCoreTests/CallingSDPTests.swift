import Foundation
import Testing
@testable import GalaxyCore

/// Fixtures are synthetic: documentation addresses (192.0.2.x, 198.51.100.x, 203.0.113.x) and fixed fake keys.
@Suite struct CallingSDPTests {
    static func key(_ base: Int) -> Data { Data((0..<30).map { UInt8(base + $0) }) }
    let keyA = CallingSDPTests.key(0)
    let keyB = CallingSDPTests.key(100)

    func answerSDP(tag: Int = 1, suite: String = "AES_CM_128_HMAC_SHA1_80", ip: String = "198.51.100.7",
                   port: Int = 40000, key: Data? = nil, crypto: String? = nil, direction: String = "sendrecv") -> String {
        "v=0\r\no=- 1 1 IN IP4 \(ip)\r\ns=SS VOIP\r\nc=IN IP4 \(ip)\r\nt=0 0\r\nm=audio \(port) RTP/SAVP 116 120\r\n"
            + "a=rtpmap:116 AMR-WB/16000/1\r\na=fmtp:116 mode-set=0,1,2; mode-change-capability=2; max-red=0\r\n"
            + "a=rtpmap:120 telephone-event/16000\r\na=fmtp:120 0-15\r\n"
            + (crypto ?? "a=crypto:\(tag) \(suite) inline:\((key ?? keyB).base64EncodedString())\r\n")
            + "a=\(direction)\r\na=ptime:20\r\na=maxptime:240\r\n"
    }

    var offered: [SDPCrypto] { [SDPCrypto(tag: 1, suite: "AES_CM_128_HMAC_SHA1_80", key: keyA)] }

    @Test func offerParsesBack() throws {
        let cryptos = SDP.makeLocalCryptos()
        #expect(cryptos.count == 2)
        #expect(cryptos[0].key != cryptos[1].key)
        let offer = SDP.makeOffer(localIP: "192.0.2.10", port: 50000, cryptos: cryptos, id: "42")
        #expect(offer.contains("m=audio 50000 RTP/SAVP 116 120\r\n"))
        #expect(!offer.contains("octet-align"))
        let parsed = try SDP.parse(offer)
        #expect(parsed.ip == "192.0.2.10" && parsed.port == 50000)
        #expect(parsed.cryptos == cryptos)
        #expect(parsed.codecs.map(\.payloadType) == [116, 120])
    }

    @Test func answerPlanKeysAndFraming() throws {
        let both = [SDPCrypto(tag: 1, suite: "AES_CM_128_HMAC_SHA1_80", key: keyA),
                    SDPCrypto(tag: 2, suite: "AES_CM_128_HMAC_SHA1_32", key: keyA)]
        let plan = try SDP.plan(offered: both, answer: answerSDP(tag: 2, suite: "AES_CM_128_HMAC_SHA1_32"))
        #expect(plan.remoteIP == "198.51.100.7" && plan.remotePort == 40000)
        #expect(plan.payloadType == 116 && plan.dtmfPayloadType == 120)
        #expect(plan.modeSet == [0, 1, 2] && plan.encoderMode == 2)
        #expect(!plan.octetAligned)
        #expect(plan.tagBytes == 4 && plan.outboundKey == keyA && plan.inboundKey == keyB)
        #expect(try SDP.plan(offered: both, answer: answerSDP(tag: 1)).tagBytes == 10)
    }

    @Test func directionIsMirrored() throws {
        let receive = try SDP.plan(offered: offered, answer: answerSDP(direction: "sendonly"))
        #expect(receive.receivesAudio && !receive.sendsAudio)
        let send = try SDP.plan(offered: offered, answer: answerSDP(direction: "recvonly"))
        #expect(send.sendsAudio && !send.receivesAudio)
    }

    @Test func rejectsUnsupportedCombinations() {
        let b64 = keyB.base64EncodedString()
        func bad(_ sdp: String) -> Bool { (try? SDP.plan(offered: offered, answer: sdp)) == nil }
        #expect(bad(answerSDP(tag: 3)))
        #expect(bad(answerSDP(suite: "AES_CM_128_HMAC_SHA1_32")))
        #expect(bad(answerSDP(suite: "AEAD_AES_256_GCM")))
        #expect(bad(answerSDP(crypto: "a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:\(b64)|1000|1:4\r\n")))
        #expect(bad(answerSDP(crypto: "a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:\(b64)|2^20\r\n")))
        #expect(!bad(answerSDP(crypto: "a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:\(b64)|2^31\r\n")))
        #expect(bad(answerSDP(crypto: "a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:AAAA\r\n")))
        #expect(bad(answerSDP(port: 0)))
        #expect(bad(answerSDP().replacingOccurrences(of: "IN IP4", with: "IN IP6")))
        #expect(bad(answerSDP().replacingOccurrences(of: "AMR-WB/16000", with: "AMR/8000")))
        #expect(bad(answerSDP().replacingOccurrences(of: "RTP/SAVP", with: "RTP/AVP")))
        #expect(bad(answerSDP().replacingOccurrences(of: "ptime:20", with: "ptime:40")))
        #expect(bad(answerSDP().replacingOccurrences(of: "mode-set=0,1,2", with: "mode-set=9")))
        #expect(bad(""))
    }

    @Test func incomingOfferAnswer() throws {
        let offer = "v=0\r\no=- 9 9 IN IP4 203.0.113.5\r\ns=-\r\nc=IN IP4 203.0.113.5\r\nt=0 0\r\nm=audio 30000 RTP/SAVP 116 118 120 110\r\n"
            + "a=rtpmap:116 AMR-WB/16000/1\r\na=fmtp:116 mode-set=0,1,2,3,4,5,6,7,8; mode-change-capability=2; max-red=0\r\n"
            + "a=rtpmap:118 AMR/8000/1\r\na=rtpmap:120 telephone-event/16000\r\na=fmtp:120 0-15\r\n"
            + "a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:\(keyA.base64EncodedString())\r\n"
            + "a=sendrecv\r\na=ptime:20\r\na=maxptime:240\r\n"
        let result = try SDP.answer(offer: offer, localIP: "192.0.2.10", port: 51000, id: "7")
        #expect(result.plan.payloadType == 116 && result.plan.encoderMode == 2)
        #expect(result.plan.inboundKey == keyA && result.plan.outboundKey != keyA)
        let parsed = try SDP.parse(result.sdp)
        #expect(parsed.port == 51000 && parsed.cryptos.first?.key == result.plan.outboundKey)

        let held = try SDP.answer(offer: offer.replacingOccurrences(of: "a=sendrecv", with: "a=sendonly"), localIP: "192.0.2.10", port: 51000)
        #expect(try SDP.parse(held.sdp).direction == "recvonly" && !held.plan.sendsAudio)

        let aligned = try SDP.answer(offer: offer.replacingOccurrences(of: "mode-set=0,1,2,3,4,5,6,7,8;", with: "mode-set=1,3; octet-align=1;"),
                                     localIP: "192.0.2.10", port: 51000)
        #expect(aligned.plan.octetAligned && aligned.plan.modeSet == [1, 3] && aligned.plan.encoderMode == 1)
        #expect(aligned.sdp.contains("octet-align=1"))

        #expect(throws: GalaxyError.self) {
            try SDP.answer(offer: offer.replacingOccurrences(of: "AMR-WB/16000", with: "EVS/16000"), localIP: "192.0.2.10", port: 51000)
        }
        #expect(throws: GalaxyError.self) {
            try SDP.answer(offer: offer.replacingOccurrences(of: "RTP/SAVP", with: "RTP/AVP"), localIP: "192.0.2.10", port: 51000)
        }
    }

    @Test func reinviteMirrorsDirectionAndRejectsChanges() throws {
        let plan = try SDP.plan(offered: offered, answer: answerSDP())
        let reply = try SDP.reinviteAnswer(offer: answerSDP(direction: "sendonly"), plan: plan, localIP: "192.0.2.10", port: 50000, version: 3)
        #expect(reply.direction == "recvonly")
        let parsed = try SDP.parse(reply.sdp)
        #expect(reply.sdp.contains("o=- 1 3 IN IP4 ") && parsed.cryptos[0].key == keyA)
        #expect(try SDP.reinviteAnswer(offer: answerSDP(), plan: plan, localIP: "192.0.2.10", port: 50000, version: 4).direction == "sendrecv")
        #expect(throws: GalaxyError.self) {
            try SDP.reinviteAnswer(offer: answerSDP(key: keyA), plan: plan, localIP: "192.0.2.10", port: 50000, version: 5)
        }
        #expect(throws: GalaxyError.self) {
            try SDP.reinviteAnswer(offer: answerSDP().replacingOccurrences(of: "AMR-WB", with: "EVS"), plan: plan, localIP: "192.0.2.10", port: 50000, version: 6)
        }
    }

    @Test func updateKeepsOurSendKey() throws {
        let initial = try SDP.plan(offered: offered, answer: answerSDP())
        let changed = answerSDP(ip: "198.51.100.9", port: 41000, key: keyA, direction: "sendonly")
            .replacingOccurrences(of: "mode-set=0,1,2;", with: "mode-set=1; octet-align=1;")
        let reply = try SDP.updateAnswer(offer: changed, plan: initial, localIP: "192.0.2.10", port: 51000, version: 3, id: "42")
        let parsed = try SDP.parse(reply.sdp)
        #expect(parsed.port == 51000 && reply.sdp.contains("o=- 42 3 IN IP4 "))
        #expect(parsed.cryptos.first?.key == initial.outboundKey)
        #expect(reply.plan.inboundKey == keyA && reply.plan.remotePort == 41000 && reply.plan.remoteIP == "198.51.100.9")
        #expect(reply.plan.direction == "recvonly" && reply.plan.encoderMode == 1 && reply.plan.octetAligned)
        #expect(throws: GalaxyError.self) {
            try SDP.updateAnswer(offer: changed.replacingOccurrences(of: "RTP/SAVP", with: "RTP/AVP"), plan: initial, localIP: "192.0.2.10", port: 51000, version: 4)
        }
    }

    // The exact bytes we send: key 0, 1, 2... is `keyA`, whose base64 is spelled out here.
    static let keyALine = "inline:AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwd"

    @Test func offerBytes() {
        let cryptos = offered + [SDPCrypto(tag: 2, suite: "AES_CM_128_HMAC_SHA1_32", key: keyA)]
        #expect(SDP.makeOffer(localIP: "192.0.2.10", port: 50000, cryptos: cryptos, id: "42")
            == "v=0\r\no=- 42 2 IN IP4 192.0.2.10\r\ns=SS VOIP\r\nc=IN IP4 192.0.2.10\r\nt=0 0\r\n"
            + "m=audio 50000 RTP/SAVP 116 120\r\na=rtpmap:116 AMR-WB/16000/1\r\n"
            + "a=rtpmap:120 telephone-event/16000\r\na=fmtp:120 0-15\r\n"
            + "a=crypto:1 AES_CM_128_HMAC_SHA1_80 \(Self.keyALine)\r\na=crypto:2 AES_CM_128_HMAC_SHA1_32 \(Self.keyALine)\r\n"
            + "a=sendrecv\r\na=ptime:20\r\na=maxptime:240\r\n")
    }

    @Test func answerBytes() throws {
        let offer = answerSDP(tag: 3, suite: "AES_CM_128_HMAC_SHA1_32", direction: "sendonly")
        let result = try SDP.answer(offer: offer, localIP: "192.0.2.10", port: 51000, id: "7")
        let start = "v=0\r\no=- 7 1 IN IP4 192.0.2.10\r\ns=SS VOIP\r\nc=IN IP4 192.0.2.10\r\nt=0 0\r\n"
        let ending = "a=ptime:20\r\na=maxptime:240\r\n"
        #expect(result.sdp == start + "m=audio 51000 RTP/SAVP 116 120\r\na=rtpmap:116 AMR-WB/16000/1\r\n"
            + "a=fmtp:116 mode-set=0,1,2; mode-change-capability=2; max-red=0\r\n"
            + "a=rtpmap:120 telephone-event/16000\r\na=fmtp:120 0-15\r\n"
            + "a=crypto:3 AES_CM_128_HMAC_SHA1_32 inline:\(result.plan.outboundKey.base64EncodedString())\r\n"
            + "a=recvonly\r\n" + ending)
        #expect(result.plan == CallMediaPlan(
            remoteIP: "198.51.100.7", remotePort: 40000, payloadType: 116, dtmfPayloadType: 120, modeSet: [0, 1, 2],
            encoderMode: 2, octetAligned: false, suite: "AES_CM_128_HMAC_SHA1_32", tagBytes: 4,
            outboundKey: result.plan.outboundKey, inboundKey: keyB, direction: "recvonly", cryptoTag: 3))

        // An offer without `mode-set` (nor DTMF) gets an answer without it, though the plan allows every mode.
        let open = try SDP.answer(offer: offer.replacingOccurrences(of: "mode-set=0,1,2", with: "octet-align=1")
            .replacingOccurrences(of: "telephone-event/16000", with: "telephone-event/8000"), localIP: "192.0.2.10", port: 51000, id: "7")
        #expect(open.sdp == start + "m=audio 51000 RTP/SAVP 116\r\na=rtpmap:116 AMR-WB/16000/1\r\n"
            + "a=fmtp:116 octet-align=1; mode-change-capability=2; max-red=0\r\n"
            + "a=crypto:3 AES_CM_128_HMAC_SHA1_32 inline:\(open.plan.outboundKey.base64EncodedString())\r\n"
            + "a=recvonly\r\n" + ending)
        #expect(open.plan.modeSet == Array(0...8) && open.plan.dtmfPayloadType == nil)
    }

    /// Unlike the first answer, the answer to an UPDATE spells out the modes even when the offer had no `mode-set`.
    @Test func updateAnswerBytes() throws {
        let initial = try SDP.plan(offered: offered, answer: answerSDP())
        let offer = answerSDP(tag: 5, port: 41000, direction: "recvonly").replacingOccurrences(of: "mode-set=0,1,2; ", with: "")
        let reply = try SDP.updateAnswer(offer: offer, plan: initial, localIP: "192.0.2.10", port: 51000, version: 3, id: "42")
        #expect(reply.sdp == "v=0\r\no=- 42 3 IN IP4 192.0.2.10\r\ns=SS VOIP\r\nc=IN IP4 192.0.2.10\r\nt=0 0\r\n"
            + "m=audio 51000 RTP/SAVP 116 120\r\na=rtpmap:116 AMR-WB/16000/1\r\n"
            + "a=fmtp:116 mode-set=0,1,2,3,4,5,6,7,8; mode-change-capability=2; max-red=0\r\n"
            + "a=rtpmap:120 telephone-event/16000\r\na=fmtp:120 0-15\r\n"
            + "a=crypto:5 AES_CM_128_HMAC_SHA1_80 \(Self.keyALine)\r\n"
            + "a=sendonly\r\na=ptime:20\r\na=maxptime:240\r\n")
        #expect(reply.plan.cryptoTag == 5 && reply.plan.tagBytes == 10)
    }

    @Test func reinviteAnswerBytes() throws {
        let plan = try SDP.plan(offered: offered, answer: answerSDP())
        let reply = try SDP.reinviteAnswer(offer: answerSDP(direction: "inactive"), plan: plan,
                                           localIP: "192.0.2.10", port: 50000, version: 4, id: "42")
        #expect(reply.sdp == "v=0\r\no=- 42 4 IN IP4 192.0.2.10\r\ns=SS VOIP\r\nc=IN IP4 192.0.2.10\r\nt=0 0\r\n"
            + "m=audio 50000 RTP/SAVP 116 120\r\na=rtpmap:116 AMR-WB/16000/1\r\n"
            + "a=fmtp:116 mode-set=0,1,2; mode-change-capability=2; max-red=0\r\n"
            + "a=rtpmap:120 telephone-event/16000\r\na=fmtp:120 0-15\r\n"
            + "a=crypto:1 AES_CM_128_HMAC_SHA1_80 \(Self.keyALine)\r\n"
            + "a=inactive\r\na=ptime:20\r\na=maxptime:240\r\n")
        #expect(reply.direction == "inactive")
    }

    @Test func lineEndingsDoNotMatter() throws {
        let crlf = answerSDP()
        for text in [crlf, crlf.replacingOccurrences(of: "\r\n", with: "\n")] {
            let media = try SDP.parse(text)
            #expect(media.port == 40000 && media.codecs.map(\.payloadType) == [116, 120] && media.cryptos.count == 1)
        }
    }

    /// The audio section's own address wins over the session's, and without one the session's counts, not another section's (RFC 8866 5.7).
    /// With no session address either the SDP is invalid: another section's `c=` before the audio still counts, so the call goes ahead.
    @Test func mediaAddressPrecedence() throws {
        let session = "c=IN IP4 192.0.2.1\r\n", audio = "m=audio 4000 RTP/SAVP 116\r\n", own = "c=IN IP4 192.0.2.2\r\n"
        let video = "m=video 5000 RTP/SAVP 99\r\n", other = "c=IN IP4 192.0.2.3\r\n"
        #expect(try SDP.parse(session + audio).ip == "192.0.2.1")
        #expect(try SDP.parse(audio + own).ip == "192.0.2.2")
        #expect(try SDP.parse(session + audio + own).ip == "192.0.2.2")
        #expect(try SDP.parse(session + audio + own + video + other).ip == "192.0.2.2")
        #expect(try SDP.parse(session + audio + video + other).ip == "192.0.2.1")
        #expect(try SDP.parse(session + video + other + audio + own).ip == "192.0.2.2")
        #expect(try SDP.parse(session + video + other + audio).ip == "192.0.2.1")
        #expect(try SDP.parse(video + other + audio).ip == "192.0.2.3")
        #expect(try SDP.parse(video + other + audio + own).ip == "192.0.2.2")
        #expect(throws: GalaxyError.malformed("SDP has no media address.")) { try SDP.parse(audio) }
        #expect(throws: GalaxyError.malformed("SDP has no media address.")) { try SDP.parse(audio + video + other) }
        // An address we can't read is refused in any section.
        #expect(throws: GalaxyError.self) { try SDP.parse(session + video + "c=IN IP6 2001:db8::1\r\n" + audio) }
        #expect(throws: GalaxyError.self) { try SDP.parse(session + video + "c=IN IP4\r\n" + audio) }
    }

    /// An incoming call that also offers video, with its own address, before the audio.
    @Test func videoAddressDoesNotTakeTheAudio() throws {
        let offer = answerSDP().replacingOccurrences(of: "m=audio", with: "m=video 5000 RTP/SAVP 99\r\nc=IN IP4 192.0.2.3\r\nm=audio")
        let plan = try SDP.answer(offer: offer, localIP: "192.0.2.10", port: 51000).plan
        #expect(plan.remoteIP == "198.51.100.7" && plan.remotePort == 40000)
    }

    /// The audio section's own direction wins over the session's, which is its default. Another section's never counts (RFC 8866 6.7).
    @Test(arguments: ["sendrecv", "sendonly", "recvonly", "inactive"]) func mediaDirectionPrecedence(own: String) throws {
        let start = "v=0\r\nc=IN IP4 192.0.2.1\r\nt=0 0\r\n", audio = "m=audio 4000 RTP/SAVP 116\r\n", direction = "a=\(own)\r\n"
        for other in ["sendrecv", "sendonly", "recvonly", "inactive"] {
            let session = "a=\(other)\r\n", video = "m=video 5000 RTP/SAVP 99\r\na=\(other)\r\n"
            #expect(try SDP.parse(start + direction + audio).direction == own)
            #expect(try SDP.parse(start + session + audio + direction).direction == own)
            #expect(try SDP.parse(start + direction + video + audio).direction == own)
            #expect(try SDP.parse(start + direction + audio + video).direction == own)
            #expect(try SDP.parse(start + session + video + audio + direction).direction == own)
            #expect(try SDP.parse(start + session + audio + direction + video).direction == own)
            #expect(try SDP.parse(start + video + audio + direction).direction == own)
            // Nothing for the audio: `sendrecv`, whatever the video says.
            #expect(try SDP.parse(start + video + audio).direction == "sendrecv")
            #expect(try SDP.parse(start + audio + video).direction == "sendrecv")
        }
    }

    @Test func malformedInputFailsClosed() {
        #expect(throws: GalaxyError.self) { try SDP.parse(String(repeating: "a=x\r\n", count: 5000)) }
        #expect(throws: GalaxyError.self) { try SDP.parse("v=0\r\nm=audio abc RTP/SAVP 116\r\nc=IN IP4 192.0.2.1\r\n") }
        #expect(throws: GalaxyError.self) { try SDP.parse("v=0\r\nc=IN IP4 999.0.0.1\r\nm=audio 4000 RTP/SAVP 116\r\n") }
    }
}

@Suite struct CallingSIPTests {
    @Test func partialAndCoalescedStreamWithKeepalive() throws {
        let packet = Data("SIP/2.0 200 OK\r\nCall-ID: synthetic\r\nCSeq: 1 REGISTER\r\nContent-Length: 3\r\n\r\nabc".utf8)
        var stream = SIPStream()
        try stream.append(Data([13, 10, 13, 10]) + packet.prefix(20))
        #expect(try stream.next() == nil)
        try stream.append(packet.dropFirst(20) + packet)
        #expect(try stream.next()?.body == Data("abc".utf8))
        #expect(try stream.next()?.status == 200)
        #expect(try stream.next() == nil)
    }

    @Test func compactHeadersAreNormalized() throws {
        var stream = SIPStream()
        try stream.append(Data("INVITE sip:a@b SIP/2.0\r\ni: abc\r\nv: SIP/2.0/TLS x\r\nl: 0\r\n\r\n".utf8))
        let message = try #require(try stream.next())
        #expect(message.method == "INVITE" && message.status == nil)
        #expect(message.header("Call-ID") == "abc" && message.header("i") == "abc" && message.header("via") != nil)
    }

    /// A caller name (CNAP) in Latin-1 must not tear down the signaling connection:
    /// the INVITE is still delivered, readable, and the next message in the buffer follows it.
    @Test func nonUTF8HeaderBytesAreDecodedAsLatin1() throws {
        var stream = SIPStream()
        let invite = Data("INVITE sip:a@b SIP/2.0\r\nCall-ID: latin1\r\nFrom: \"Societ".utf8) + Data([0xE0])
            + Data("\" <sip:+390000000@example.invalid>;tag=1\r\nContent-Length: 2\r\n\r\nok".utf8)
        let next = Data("SIP/2.0 200 OK\r\nCall-ID: after\r\nContent-Length: 0\r\n\r\n".utf8)
        try stream.append(invite + next)
        let message = try #require(try stream.next())
        #expect(message.method == "INVITE" && message.header("call-id") == "latin1" && message.body == Data("ok".utf8))
        #expect(message.header("from") == "\"Società\" <sip:+390000000@example.invalid>;tag=1")
        let following = try #require(try stream.next())
        #expect(following.status == 200 && following.header("call-id") == "after")
        #expect(try stream.next() == nil)
    }

    @Test func ambiguousLengthAndInjectionFailClosed() throws {
        var stream = SIPStream()
        try stream.append(Data("SIP/2.0 200 OK\r\nContent-Length: 0\r\nl: 3\r\n\r\nabc".utf8))
        #expect(throws: GalaxyError.self) { try stream.next() }
        #expect(throws: GalaxyError.self) {
            try SIPMessage.encode("REGISTER sip:example SIP/2.0", headers: [("From", "a\r\nInjected: b")])
        }
        #expect(throws: GalaxyError.self) {
            try SIPMessage.encode("REGISTER sip:example SIP/2.0", headers: [("Bad Name", "x")])
        }
    }

    @Test func encodeRoundTrips() throws {
        let data = try SIPMessage.encode("OPTIONS sip:x SIP/2.0", headers: [("Call-ID", "1"), ("Content-Length", "99")], body: Data("hi".utf8))
        var stream = SIPStream()
        try stream.append(data)
        let message = try #require(try stream.next())
        #expect(message.header("call-id") == "1" && message.body == Data("hi".utf8))
    }
}
