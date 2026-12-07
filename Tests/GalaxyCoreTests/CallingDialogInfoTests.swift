import Foundation
import Testing
@testable import GalaxyCore

@Suite struct CallingDialogInfoTests {
    func document(state: String = "full", _ dialogs: String) -> String {
        "<?xml version=\"1.0\"?><dialog-info xmlns=\"urn:ietf:params:xml:ns:dialog-info\" version=\"3\" state=\"\(state)\" entity=\"sip:LINE1@samsungims.com\">\(dialogs)</dialog-info>"
    }

    func dialog(id: String, direction: String? = nil, state: String, identity: String = "sip:+390000000000@samsungims.com") -> String {
        let attribute = direction.map { " direction=\"\($0)\"" } ?? ""
        return "<dialog id=\"\(id)\" call-id=\"cid-\(id)\"\(attribute)><state>\(state)</state><remote><identity>\(identity)</identity></remote></dialog>"
    }

    @Test func parsesDirectionAndStateAndIgnoresIdentities() throws {
        let body = document(dialog(id: "a", direction: "recipient", state: "early") + dialog(id: "b", direction: "initiator", state: "confirmed"))
        let info = try #require(DialogInfo.parse(body))
        #expect(info.isFull)
        #expect(info.entries == [
            .init(id: "a", direction: .incoming, state: "early"),
            .init(id: "b", direction: .outgoing, state: "confirmed"),
        ])
        #expect(!String(describing: info).contains("390000000000")) // numbers never reach the model
    }

    @Test func emptyFullDocumentMeansNoCalls() throws {
        let info = try #require(DialogInfo.parse(document("")))
        #expect(info.isFull && info.entries.isEmpty)
    }

    @Test func partialDocumentsAndStateWithAttributes() throws {
        let body = document(state: "partial", "<dialog id=\"x\"><state reason=\"local\">Terminated</state></dialog>")
        let info = try #require(DialogInfo.parse(body))
        #expect(!info.isFull)
        #expect(info.entries == [.init(id: "x", direction: .unknown, state: "terminated")])
    }

    @Test func malformedAndForeignDocumentsAreIgnored() {
        #expect(DialogInfo.parse("") == nil)
        #expect(DialogInfo.parse("<reginfo state=\"full\"></reginfo>") == nil)
        #expect(DialogInfo.parse(document(String(repeating: "<dialog id=\"\">", count: 3)))?.entries.isEmpty == true)
        #expect(DialogInfo.parse(document("<dialog id=\"z\"><state>unterminated"))?.entries.isEmpty == true)
        #expect(DialogInfo.parse(String(repeating: "x", count: 70_000)) == nil)
        let many = document((0..<40).map { dialog(id: "c\($0)", state: "early") }.joined())
        #expect(DialogInfo.parse(many)?.entries.count == DialogInfo.maximumEntries)
    }

    @Test func tagsFollowedByLineBreaks() throws {
        let body = "<dialog-info\r\n state=\"full\">\r\n<dialog\r\n id=\"a\" direction=\"recipient\">\r\n<state>early</state></dialog></dialog-info>"
        let info = try #require(DialogInfo.parse(body))
        #expect(info.entries.map(\.state) == ["early"])
    }

    @Test func dialogInfoRootIsNotMistakenForADialog() throws {
        // The root tag starts with "<dialog" too: it must not be counted as a call.
        let info = try #require(DialogInfo.parse(document("")))
        #expect(info.entries.isEmpty)
    }

    @Test func trackerFollowsACallFromRingingToHangup() throws {
        var tracker = LineCallTracker()
        let t0 = Date(timeIntervalSince1970: 1_000)
        #expect(tracker.apply(try #require(DialogInfo.parse(document(dialog(id: "a", direction: "recipient", state: "early")))), now: t0))
        #expect(tracker.calls.first?.isRinging == true && tracker.calls.first?.direction == .incoming)

        let t1 = Date(timeIntervalSince1970: 1_005)
        #expect(tracker.apply(try #require(DialogInfo.parse(document(state: "partial", dialog(id: "a", state: "confirmed")))), now: t1))
        let call = try #require(tracker.calls.first)
        #expect(call.isConnected && call.direction == .incoming) // partial update without direction keeps it
        #expect(call.since == t0) // first seen, not the last update

        #expect(!tracker.apply(try #require(DialogInfo.parse(document(state: "partial", dialog(id: "a", state: "confirmed"))))))
        #expect(tracker.apply(try #require(DialogInfo.parse(document(state: "partial", dialog(id: "a", state: "terminated"))))))
        #expect(tracker.calls.isEmpty)
    }

    @Test func fullDocumentDropsCallsItNoLongerListsAndTerminatedNeverAppears() throws {
        var tracker = LineCallTracker()
        tracker.apply(try #require(DialogInfo.parse(document(dialog(id: "a", state: "confirmed") + dialog(id: "b", state: "early")))))
        #expect(tracker.calls.map(\.id) == ["a", "b"])
        tracker.apply(try #require(DialogInfo.parse(document(dialog(id: "b", state: "confirmed") + dialog(id: "c", state: "terminated")))))
        #expect(tracker.calls.map(\.id) == ["b"])
        tracker.reset()
        #expect(tracker.calls.isEmpty)
    }
}

@MainActor @Suite struct CallingLineCallsTests {
    func notify(_ body: String, id: String) throws -> Data {
        try SIPMessage.encode("NOTIFY sip:gruu@samsungims.com SIP/2.0", headers: [
            ("Via", "SIP/2.0/TLS pcscf.example.invalid;branch=z9hG4bK\(id)"), ("From", "<sip:server@samsungims.com>;tag=s"),
            ("To", "<sip:LINE1@samsungims.com>;tag=t"), ("Call-ID", "sub-call"), ("CSeq", "\(id.count) NOTIFY"),
            ("Event", "dialog"), ("Subscription-State", "active"), ("Content-Type", "application/dialog-info+xml"),
        ], body: Data(body.utf8))
    }

    @Test func registrarExposesCallsFromNotifications() async throws {
        let server = CallingRegistrarTests.friendlyServer()
        let registrar = SIPRegistrar(context: CallingRegistrarTests.context(), wlanNodeID: "", connector: { _ in server },
                                     timing: CallingRegistrarTests.fast, contextProvider: { CallingRegistrarTests.context() })
        try await registrar.connectAndRegister()
        #expect(registrar.lineCalls.isEmpty)

        let ring = "<dialog-info state=\"full\"><dialog id=\"k\" direction=\"recipient\"><state>early</state></dialog></dialog-info>"
        server.inject(try notify(ring, id: "1"))
        let deadline = Date().addingTimeInterval(2)
        while registrar.lineCalls.isEmpty, Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        #expect(registrar.lineCalls.map(\.state) == ["early"])

        let hangup = "<dialog-info state=\"partial\"><dialog id=\"k\"><state>terminated</state></dialog></dialog-info>"
        server.inject(try notify(hangup, id: "22"))
        while !registrar.lineCalls.isEmpty, Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        #expect(registrar.lineCalls.isEmpty)
        await registrar.stop()
        #expect(registrar.lineCalls.isEmpty)
    }
}
