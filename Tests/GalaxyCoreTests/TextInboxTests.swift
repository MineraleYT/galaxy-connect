import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import GalaxyCore

/// Made-up numbers and texts throughout.
@Suite struct TextInboxTests {
    static let start = Date(timeIntervalSince1970: 1_800_000_000)

    func message(_ id: String, _ direction: TextMessage.Direction = .incoming, party: String = "+390000000002", text: String = "ciao",
                 context: String = "pager-message", tag: String = "", at offset: TimeInterval = 0, flags: [String] = ["\\Recent"],
                 dated: Bool = true) -> TextMessage {
        TextMessage(resourceURL: URL(string: "https://nms.samsungmdec.com/nms/v1/msgstore/box:L/objects/\(id)"), correlationTag: tag,
                    direction: direction, context: context, from: direction == .incoming ? [party] : ["+390000000001"],
                    to: direction == .incoming ? ["+390000000001"] : [party], text: text,
                    date: dated ? Self.start.addingTimeInterval(offset) : nil, flags: flags)
    }

    @Test func numbers() {
        #expect(PhoneNumber.normalized(" +39 (000) 000-0002 ") == "+390000000002")
        #expect(PhoneNumber.normalized("0039 000 0000002") == "+390000000002")
        #expect(PhoneNumber.normalized("٠١٢") == "012")
        #expect(PhoneNumber.normalized("40404") == "40404")
        for wrong in ["", "+", "Galaxy Air", "333 12a4567", "333+1234567", "*100#"] { #expect(PhoneNumber.normalized(wrong) == nil) }

        #expect(PhoneNumber.matches(national: "2025550143", international: "+12025550143"))
        #expect(PhoneNumber.matches(national: "02025550143", international: "+442025550143"))
        #expect(PhoneNumber.matches(national: "0255501432", international: "+390255501432"))
        #expect(!PhoneNumber.matches(national: "2025550144", international: "+12025550143"))
        #expect(!PhoneNumber.matches(national: "50143", international: "+12025550143"))
        #expect(!PhoneNumber.matches(national: "+12025550143", international: "+12025550143"))
    }

    @Test func onePersonIsOneConversationHoweverTheNumberIsWritten() {
        var inbox = TextInbox()
        #expect(inbox.conversation(for: "2025550143") == "2025550143")
        #expect(inbox.add(id: "a", tag: "t", body: "ciao", to: "2025550143", date: Self.start) == "2025550143")
        inbox.merge([message("b", party: "+12025550143", at: 10)], announce: true)
        #expect(inbox.conversations.map(\.party) == ["+12025550143"])
        #expect(inbox.conversations[0].texts.map(\.id) == ["a", "b"])
        #expect(inbox.conversation(for: "2025550143") == "+12025550143")
        // A number that fits two countries is nobody's.
        inbox.merge([message("c", party: "+442025550143", at: 20)], announce: true)
        #expect(Set(inbox.conversations.map(\.party)) == ["2025550143", "+12025550143", "+442025550143"])
    }

    @Test func newTextsAreUnreadUntilOpenedHereOrOnThePhone() {
        var inbox = TextInbox()
        #expect(inbox.merge([message("old")], announce: false).isEmpty)
        #expect(inbox.conversations[0].unread == 0)
        #expect(inbox.merge([message("n1", at: 1), message("n2", at: 2), message("old")], announce: true).map(\.id) == ["n1", "n2"])
        #expect(inbox.conversations[0].unread == 2)
        // The same texts again are not new.
        #expect(inbox.merge([message("n1", at: 1), message("n2", at: 2)], announce: true).isEmpty)
        // Read on the phone.
        inbox.merge([message("n1", at: 1, flags: ["\\Seen"])], announce: true)
        #expect(inbox.conversations[0].unread == 1)
        inbox.markRead("+390000000002")
        #expect(inbox.conversations[0].unread == 0)
        // Already read on the phone when it gets here, or in the conversation on screen.
        #expect(inbox.merge([message("n3", at: 3, flags: ["\\Seen"])], announce: true).isEmpty)
        #expect(inbox.merge([message("n4", at: 4)], announce: true, open: "+390000000002").count == 1)
        #expect(inbox.conversations[0].unread == 0)
    }

    @Test func aReadWithNothingNewChangesNothing() {
        var inbox = TextInbox()
        inbox.merge([message("a", dated: false)], announce: false, now: Self.start)
        let before = inbox
        inbox.merge([message("a", dated: false)], announce: true, now: Self.start.addingTimeInterval(5))
        #expect(inbox == before)
    }

    @Test func sentTextIsReplacedByTheStoresCopy() {
        // The answer gave no URL: the correlation tag pairs them.
        var inbox = TextInbox()
        inbox.add(id: "tag1", tag: "tag1", body: "ciao", to: "+390000000002", date: Self.start)
        #expect(inbox.conversations[0].last?.isPending == true)
        inbox.merge([message("x", .outgoing, tag: "tag1", flags: ["\\Delivered"])], announce: true)
        #expect(inbox.conversations[0].texts.map(\.id) == ["x"] && inbox.conversations[0].last?.isDelivered == true)
        // A read was faster than the answer.
        inbox.merge([message("y", .outgoing, tag: "tag2", at: 1, flags: ["\\Delivered"])], announce: true)
        inbox.add(id: "y", tag: "tag2", body: "ciao", to: "+390000000002", date: Self.start)
        #expect(inbox.conversations[0].texts.count == 2 && inbox.conversations[0].last?.isDelivered == true)
    }

    @Test func multimediaTextsShowAndTeachNoNumber() {
        var inbox = TextInbox()
        let arrived = inbox.merge([message("m", text: "", context: "multimedia-message")], announce: true)
        #expect(arrived.first?.isMultimedia == true && inbox.ownNumber == nil)
        inbox.merge([message("s")], announce: true)
        #expect(inbox.ownNumber == "+390000000001")
        inbox.merge([message("other", context: "something-else")], announce: true)
        #expect(inbox.conversations[0].texts.count == 2)
    }

    @Test func readsGoBackFarEnough() {
        var sync = TextSync(), inbox = TextInbox()
        let now = Self.start
        #expect(sync.isFirst && sync.start(now: now, inbox: inbox) == now.addingTimeInterval(-TextSync.history))
        sync.succeeded(started: now)
        #expect(!sync.isFirst)
        // A text dated minutes ago can still turn up.
        #expect(sync.start(now: now.addingTimeInterval(5), inbox: inbox) == now.addingTimeInterval(-600))
        // One that is still waiting to go out is followed, not for ever.
        inbox.add(id: "p", tag: "p", body: "ciao", to: "+390000000002", date: now)
        for offset in stride(from: 300.0, through: 1500, by: 300) { sync.succeeded(started: now.addingTimeInterval(offset)) }
        #expect(sync.start(now: now.addingTimeInterval(1505), inbox: inbox) == now.addingTimeInterval(-60))
        // Now and then a whole day; after a night asleep, from before it.
        #expect(sync.start(now: now.addingTimeInterval(1500 + 600), inbox: inbox) == now.addingTimeInterval(1500 - 86400))
        // The clock was set back.
        #expect(sync.start(now: now.addingTimeInterval(-7200), inbox: inbox) == now.addingTimeInterval(-7200 - 86400))
    }

    @Test func givesUpOnlyWhenWaitingIsNoUse() {
        let offline = URLError(.notConnectedToInternet), refused = SamsungHTTPError(status: 401, path: "/", code: nil)
        var sync = TextSync()
        #expect(sync.pause == .seconds(5))
        #expect([offline, offline, offline].map { sync.failed($0) } == [false, false, false]) // no network at launch
        sync = TextSync()
        sync.succeeded(started: Self.start)
        #expect((0..<50).allSatisfy { _ in !sync.failed(offline) } && sync.pause == .seconds(60))
        #expect(!sync.failed(refused) && !sync.failed(GalaxyError.rejected("scaduto")))
        #expect(!sync.failed(offline) && !sync.failed(refused) && !sync.failed(refused) && sync.failed(refused))
        sync.succeeded(started: Self.start)
        #expect(sync.pause == .seconds(5) && !sync.failed(refused))
    }
}

/// Reading and sending through the store when tokens run out.
@Suite struct TextTokenTests {
    final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_800_000_000) }
    let http = FakeCallServices()
    let clock = Clock()

    func device() async throws -> (SamsungAccount, TextDeviceContext) {
        http.numbersTokens = true
        http.store = { request in
            request.url!.path.hasSuffix("/search")
                ? (200, ["objectList": ["object": [], "cursor": "same"]])
                : (201, ["reference": ["resourceURL": "https://nms.samsungmdec.com/nms/v1/msgstore/box:LINE1/objects/new"]])
        }
        let store = MemoryStore()
        try store.save(SamsungCredentials(authServer: "https://eu-auth2.samsungosp.com", masterToken: "MASTER",
                                          userID: "user1", loginID: "me@example.invalid", deviceID: "install-1"))
        let account = SamsungAccount(http: http, store: store, now: { [clock] in clock.now })
        return (account, try #require(TextDeviceContext(calling: try await account.callingContext())))
    }

    func stored(_ suffix: String) -> [URLRequest] { http.requests.filter { $0.url!.path.hasSuffix(suffix) } }

    @Test func aRefusedTokenIsReplacedAndTheTextSentOnce() async throws {
        let (account, device) = try await device()
        http.expiredTokens = ["PHONE1"]
        let sent = try await account.sendText("ciao", to: "+390000000002", in: device)
        #expect(sent.resourceURL?.lastPathComponent == "new")
        #expect(sent.device.calling.headers["Access-Token"] == "PHONE2" && sent.device.deviceID == device.deviceID)
        let tries = stored("/objects")
        #expect(tries.compactMap { $0.value(forHTTPHeaderField: "Access-Token") } == ["PHONE1", "PHONE2"])
        // The same text with the same tag both times.
        #expect(tries[0].httpBody == tries[1].httpBody)
        #expect(String(decoding: tries[0].httpBody!, as: UTF8.self).contains(sent.correlationTag))
    }

    @Test func aTokenAboutToExpireIsRenewedBeforeReading() async throws {
        let (account, device) = try await device()
        var current = try await account.texts(since: clock.now, in: device).device
        #expect(http.tokens == 1)
        clock.now += 3600
        current = try await account.texts(since: clock.now, in: current).device
        current = try await account.texts(since: clock.now, in: current).device
        #expect(http.tokens == 2 && current.calling.headers["Access-Token"] == "PHONE2")
        // The page's cursor never changed: one more page each time, not twenty.
        #expect(stored("/search").count == 6)
    }

    @Test func refusedAgainWithANewTokenIsAnError() async throws {
        let (account, device) = try await device()
        http.store = { _ in (403, [:]) }
        await #expect(throws: SamsungHTTPError.self) { try await account.texts(since: clock.now, in: device) }
        #expect(http.tokens == 2 && stored("/search").count == 2)
    }
}
