import Foundation
import Testing
@testable import GalaxyCore

@Suite struct HandoffTests {
    /// A context envelope (bytes 14/15 locate the LTV area) around `ltv`.
    private func context(_ ltv: [UInt8]) -> Data {
        Data([2, 24, 0, 0, 0x65] + [UInt8](repeating: 0, count: 8) + [0x21, 16, UInt8(ltv.count)] + ltv)
    }

    /// The phone's context as recorded on One UI 8, with or without a handoff item.
    private func phone(_ handoff: [UInt8]? = nil) -> Data {
        context([0x61, 0x00, 0xc6, 0x0a, 0x0f, 0x11, 0x58] + (handoff.map { [0x42] + $0 } ?? [])
                + [0x96, 0x08, 0x10, 0x20, 0x30, 0x5b, 0x02, 0xed, 0x00, 0xf0, 0x17, 0x69, 0x34, 0x26, 0xba, 0x66])
    }

    @Test func readsAnnouncements() {
        #expect(Handoff.announcement(in: phone([3, 0x19, 2, 5])) == .some(Handoff.Announcement(sequence: 0x19, app: 2, version: 5)))
        #expect(Handoff.announcement(in: phone()) == .some(nil))
        // A clipboard event uses the same LTV type with its own handler tag.
        #expect(Handoff.announcement(in: phone([2, 7, 1, 2])) == .some(nil))
        #expect(Handoff.announcement(in: context([0x42, 2, 7, 1, 2, 0x42, 3, 4, 1, 9])) == .some(.init(sequence: 4, app: 1, version: 9)))
        // App 0 means nothing to continue.
        #expect(Handoff.announcement(in: phone([3, 4, 0, 0])) == .some(nil))
    }

    @Test func rejectsUnreadableContexts() {
        #expect(Handoff.announcement(in: Data()) == nil)
        #expect(Handoff.announcement(in: Data([2, 24, 0])) == nil)
        var truncated = [UInt8](context([0x42, 3, 4, 1]))
        truncated[15] = 40
        #expect(Handoff.announcement(in: Data(truncated)) == nil)
        #expect(Handoff.announcement(in: context([0x52, 3, 4, 1, 9])) == nil)
        // An empty item, or an area that starts inside the header.
        #expect(Handoff.announcement(in: context([0x07, 0x42, 3, 4, 1, 9])) == nil)
        var early = [UInt8](context([0x42, 3, 4, 1, 9]))
        early[14] = 8
        #expect(Handoff.announcement(in: Data(early)) == nil)
        // An announcement before a damaged item still counts.
        #expect(Handoff.announcement(in: context([0x42, 3, 4, 1, 9, 0x57, 1])) == .some(.init(sequence: 4, app: 1, version: 9)))
    }

    @Test func buildsCommands() {
        let get = Handoff.getData(app: 1)
        #expect(get.id == 1 && get.kind == Command.Kind.request.rawValue && get.payload == Data([1]))
        let ack = Handoff.dataReceived(app: 1)
        #expect(ack.id == 2 && ack.kind == Command.Kind.event.rawValue && ack.payload == Data([1]))
    }

    @Test func parsesReplies() {
        let url = Data("https://example.com/a?b=1".utf8)
        let ok = Command(id: 1, kind: .response, payload: Data([1, 1]) + url)
        #expect(Handoff.reply(handler: 3, command: ok) == .init(app: 1, result: .ok(url)))
        #expect(Handoff.reply(handler: 2, command: ok) == nil)
        #expect(Handoff.reply(handler: 3, command: Command(id: 1, kind: .request, payload: Data([1]))) == nil)
        #expect(Handoff.reply(handler: 3, command: Command(id: 1, kind: .response, payload: Data([1, 2])))?.result == .noData)
        #expect(Handoff.reply(handler: 3, command: Command(id: 1, kind: .response, payload: Data([9, 4])))?.result == .unknownApp)
        #expect(Handoff.reply(handler: 3, command: Command(id: 1, kind: .response, payload: Data([1, 7])))?.result == .failed(7))
        #expect(Handoff.reply(handler: 3, command: Command(id: 1, kind: .response, payload: Data([1]))) == nil)
    }

    @Test func opensOnlyWebPages() {
        #expect(Handoff.webPage(Data("https://example.com/path?q=1#top".utf8))?.host() == "example.com")
        #expect(Handoff.webPage(Data("  HTTP://example.com\n".utf8)) != nil)
        #expect(Handoff.webPage(Data("file:///etc/passwd".utf8)) == nil)
        #expect(Handoff.webPage(Data("javascript:alert(1)".utf8)) == nil)
        #expect(Handoff.webPage(Data("intent://scan/#Intent;scheme=zxing;end".utf8)) == nil)
        #expect(Handoff.webPage(Data("https://".utf8)) == nil)
        #expect(Handoff.webPage(Data("https://a.com b".utf8)) == nil)
        #expect(Handoff.webPage(Data()) == nil)
        #expect(Handoff.App.isBrowser(1) && Handoff.App.isBrowser(3) && !Handoff.App.isBrowser(2))
    }

    /// Samsung Internet's answer on One UI 8 (Galaxy S26 Ultra), with another page.
    @Test func readsSamsungInternetReplies() {
        let reply = #"{"handoffDataType":1,"handoffDataUrl":"https:\/\/example.com\/it\/","handoffDataWebState":"{\"web_state\":{\"current_url\":\"https:\\\/\\\/example.com\\\/it\\\/\",\"node_in_view\":{\"duration\":0,\"is_image\":false,\"is_media\":false,\"media_class_names\":\"\",\"media_url\":\"\",\"scrollY\":0,\"scroll_to_text\":\"Testo\",\"time\":0}}}"}"#
        let command = Command(id: 1, kind: .response, payload: Data([1, 1]) + Data(reply.utf8))
        guard case .ok(let data) = Handoff.reply(handler: 3, command: command)?.result else {
            Issue.record("no data")
            return
        }
        #expect(Handoff.webPage(data) == URL(string: "https://example.com/it/"))
        // Without handoffDataUrl, the web state's URL.
        let state = #"{"handoffDataType":1,"handoffDataWebState":"{\"web_state\":{\"current_url\":\"https://example.org/\"}}"}"#
        #expect(Handoff.webPage(Data(state.utf8)) == URL(string: "https://example.org/"))
        #expect(Handoff.webPage(Data(#"{"handoffDataUrl":"file:///etc/hosts"}"#.utf8)) == nil)
        // Samsung Notes answers a note's state: nothing to open.
        #expect(Handoff.webPage(Data(#"{"sdoc_uuid":"x","app_id":"com.samsung.android.app.notes"}"#.utf8)) == nil)
    }

    @Test func tracksTheSuggestion() {
        var tracker = HandoffTracker()
        let start = Date(timeIntervalSince1970: 1_000)
        let page = Handoff.Announcement(sequence: 0x19, app: 1, version: 5)
        #expect(tracker.observe(phone([3, 0x19, 1, 5]), now: start) == .offer(page))
        #expect(tracker.observe(phone([3, 0x19, 1, 5]), now: start + 1) == nil)
        // A new page bumps the version: offered again.
        #expect(tracker.observe(phone([3, 0x19, 1, 6]), now: start + 2) == .offer(.init(sequence: 0x19, app: 1, version: 6)))
        // Commands without a context change nothing.
        #expect(tracker.observe(Data(), now: start + 3) == nil)
        // Missing briefly (a lagging advertisement) keeps it; missing for the grace period withdraws it.
        #expect(tracker.observe(phone(), now: start + 3) == nil)
        #expect(tracker.observe(phone([3, 0x19, 1, 6]), now: start + 4) == nil)
        #expect(tracker.observe(phone(), now: start + 5) == nil)
        #expect(tracker.expire(now: start + 6) == nil)
        #expect(tracker.expire(now: start + 5 + HandoffTracker.absenceGrace) == .withdraw)
        #expect(tracker.current == nil)
        #expect(tracker.expire(now: start + 100) == nil)
    }

    @Test func staleSuggestionsExpire() {
        var tracker = HandoffTracker()
        let start = Date(timeIntervalSince1970: 1_000)
        _ = tracker.observe(phone([3, 1, 1, 1]), now: start)
        #expect(tracker.expire(now: start + HandoffTracker.staleAfter - 1) == nil)
        #expect(tracker.expire(now: start + HandoffTracker.staleAfter) == .withdraw)
        // Announced again afterwards: a new suggestion.
        #expect(tracker.observe(phone([3, 1, 1, 1]), now: start + 200) == .offer(.init(sequence: 1, app: 1, version: 1)))
    }

    /// After leaving Samsung Internet the advertisements drop the item: withdrawn within the grace
    /// period plus the 2 s between two `expire` calls, whatever else arrives meanwhile.
    @Test func leavingTheBrowserWithdraws() {
        var tracker = HandoffTracker()
        let start = Date(timeIntervalSince1970: 1_000)
        _ = tracker.observe(phone([3, 0x1a, 1, 0]), now: start)
        var withdrawn: TimeInterval?
        for tick in 1...20 where withdrawn == nil {
            let now = start + TimeInterval(tick)
            var change = tracker.observe(phone(), now: now)
            if change == nil, tick % 2 == 0 { change = tracker.expire(now: now) }
            if change == .withdraw { withdrawn = TimeInterval(tick) }
        }
        #expect(withdrawn.map { $0 <= 1 + HandoffTracker.absenceGrace + 2 } == true)
    }

    /// No advertisements heard: one answer to the 10 s ping without the item is enough.
    @Test func leavingIsNoticedFromOneContext() {
        var tracker = HandoffTracker()
        let start = Date(timeIntervalSince1970: 1_000)
        _ = tracker.observe(phone([3, 0x1a, 1, 0]), now: start)
        #expect(tracker.observe(phone(), now: start + 10) == nil)
        #expect(tracker.expire(now: start + 12) == nil)
        #expect(tracker.expire(now: start + 14) == .withdraw)
        // Back in the browser: offered again.
        #expect(tracker.observe(phone([3, 0x1c, 1, 2]), now: start + 20) == .offer(.init(sequence: 0x1c, app: 1, version: 2)))
    }

    /// Switching to another app that can be continued replaces the page (the app then drops non-browsers).
    @Test func anotherAppReplacesThePage() {
        var tracker = HandoffTracker()
        let start = Date(timeIntervalSince1970: 1_000)
        _ = tracker.observe(phone([3, 0x1a, 1, 0]), now: start)
        #expect(tracker.observe(phone([3, 0x1b, 2, 1]), now: start + 1) == .offer(.init(sequence: 0x1b, app: 2, version: 1)))
    }

    @Test func rememberedPageIsNotOfferedAfterReconnecting() {
        var opened = OpenedPages()
        let page = Handoff.Announcement(sequence: 0x1a, app: 1, version: 3)
        #expect(!opened.contains(page, from: "phone"))
        opened.opened(page, from: "phone")
        // The link drops: the tracker starts over and reports the same page as new.
        var tracker = HandoffTracker()
        _ = tracker.observe(phone([3, 0x1a, 1, 3]))
        tracker.reset()
        guard case .offer(let again) = tracker.observe(phone([3, 0x1a, 1, 3])) else {
            Issue.record("not announced again")
            return
        }
        #expect(opened.contains(again, from: "phone"))
        // Only that page, on that device.
        #expect(!opened.contains(page, from: "tablet"))
        let next = Handoff.Announcement(sequence: 0x1d, app: 1, version: 4)
        #expect(!opened.contains(next, from: "phone"))
        // A late advertisement of the opened page stays quiet; opening another page replaces it.
        #expect(opened.contains(page, from: "phone"))
        opened.opened(next, from: "phone")
        #expect(opened.contains(next, from: "phone") && !opened.contains(page, from: "phone"))
    }

    /// Samsung Internet Beta (app 3) goes through the same path.
    @Test func handlesSamsungInternetBeta() {
        var tracker = HandoffTracker()
        #expect(tracker.observe(phone([3, 2, 3, 1])) == .offer(.init(sequence: 2, app: Handoff.App.samsungInternetBeta, version: 1)))
        #expect(Handoff.getData(app: 3).payload == Data([3]))
        let answer = Command(id: 1, kind: .response, payload: Data([3, 1]) + Data(#"{"handoffDataUrl":"https://example.com/"}"#.utf8))
        guard let reply = Handoff.reply(handler: 3, command: answer), case .ok(let data) = reply.result else {
            Issue.record("no data")
            return
        }
        #expect(reply.app == Handoff.App.samsungInternetBeta && Handoff.webPage(data)?.host() == "example.com")
    }

    @Test func refusesOversizedAnswers() {
        let long = "https://example.com/" + String(repeating: "a", count: 16_384)
        #expect(Handoff.webPage(Data(long.utf8)) == nil)
        #expect(Handoff.webPage(Data(#"{"handoffDataUrl":"\#(long)"}"#.utf8)) == nil)
        let padded = #"{"handoffDataUrl":"https://example.com/","pad":""# + String(repeating: "a", count: 262_144) + "\"}"
        #expect(Handoff.webPage(Data(padded.utf8)) == nil)
        #expect(Handoff.webPage(Data(#"{"handoffDataUrl":"smb://example.com/share"}"#.utf8)) == nil)
    }

    // MARK: Old advertisements

    private func offers(_ heard: [(at: TimeInterval, item: [UInt8])]) -> [UInt8] {
        var tracker = HandoffTracker()
        let start = Date(timeIntervalSince1970: 1_000)
        return heard.compactMap { heard in
            guard case .offer(let offer) = tracker.observe(phone([3] + heard.item), now: start + heard.at) else { return nil }
            return offer.version
        }
    }

    /// A page change as logged with a Galaxy S26 Ultra: old and new alternate for 1.6 s. The log has
    /// only the versions, so both with the sequence standing still and moving with them.
    @Test(arguments: [UInt8(0), 1]) func oldAdvertisementsDoNotOfferThePreviousPage(sequenceStep: UInt8) {
        let log: [(TimeInterval, UInt8)] = [(0, 12), (51.035, 13), (51.293, 12), (51.365, 13), (51.915, 12), (51.992, 13),
                                            (52.225, 12), (52.352, 13), (52.531, 12), (52.652, 13)]
        #expect(offers(log.map { ($0.0, [0x20 + sequenceStep * $0.1, 1, $0.1]) }) == [12, 13])
    }

    @Test func versionsStartOverAfter15() {
        let versions: [UInt8] = [14, 15, 14, 15, 0, 15, 0, 1, 0, 1]
        #expect(offers(versions.enumerated().map { (Double($0.offset) * 0.3, [0x20, 1, $0.element]) }) == [14, 15, 0, 1])
        // And so may sequences, after 255.
        #expect(offers([(0, [255, 1, 4]), (1, [0, 1, 5]), (1.2, [255, 1, 4]), (1.4, [0, 1, 5])]) == [4, 5])
    }

    /// Right after connecting, the newest can be heard first, in a command.
    @Test func anOldAdvertisementHeardLaterIsIgnoredToo() {
        #expect(offers([(0, [0x20, 1, 13]), (0.2, [0x20, 1, 12]), (0.4, [0x20, 1, 13])]) == [13])
    }

    @Test func realChangesAreNotTakenForOldOnes() {
        // Another app, with the next sequence or the same one; a new sequence with a lower version.
        #expect(offers([(0, [0x20, 1, 9]), (0.5, [0x21, 2, 1]), (1, [0x22, 1, 2])]) == [9, 1, 2])
        #expect(offers([(0, [0x20, 1, 9]), (0.5, [0x20, 2, 8])]) == [9, 8])
        #expect(offers([(0, [0x20, 1, 9]), (0.5, [0x21, 1, 8])]) == [9, 8])
        // A count that started over far back is a change at once, a little back after `supersededFor`.
        #expect(offers([(0, [0x20, 1, 9]), (0.5, [1, 1, 1])]) == [9, 1])
        #expect(offers([(0, [3, 1, 3]), (5, [1, 1, 1]), (HandoffTracker.supersededFor, [1, 1, 1])]) == [3, 1])
    }

    @Test func reconnectingAcceptsARestartedCount() {
        var tracker = HandoffTracker()
        let start = Date(timeIntervalSince1970: 1_000)
        _ = tracker.observe(phone([3, 3, 1, 3]), now: start)
        tracker.reset()
        #expect(tracker.observe(phone([3, 1, 1, 1]), now: start + 1) == .offer(.init(sequence: 1, app: 1, version: 1)))
    }

    /// Old advertisements do not keep a page that is gone.
    @Test func oldAdvertisementsDoNotDelayTheWithdrawal() {
        var tracker = HandoffTracker()
        let start = Date(timeIntervalSince1970: 1_000)
        _ = tracker.observe(phone([3, 0x20, 1, 13]), now: start)
        #expect(tracker.observe(phone(), now: start + 1) == nil)
        #expect(tracker.observe(phone([3, 0x20, 1, 12]), now: start + 3) == nil)
        #expect(tracker.observe(phone([3, 0x20, 1, 12]), now: start + 5) == .withdraw)
    }

    // MARK: What the menu shows

    private let first = Handoff.Announcement(sequence: 1, app: 1, version: 1)
    private let second = Handoff.Announcement(sequence: 2, app: 1, version: 2)
    private let third = Handoff.Announcement(sequence: 3, app: 1, version: 3)
    private let firstURL = URL(string: "https://www.example.com/a")!
    private let secondURL = URL(string: "https://example.org/b")!

    @Test func previousDomainStaysUntilTheNewPageArrives() {
        var offer = OfferedPage(announcement: first)
        // Nothing known yet: the menu shows the app's name, and a click may ask for the page.
        #expect(offer.domain == nil && !offer.isChanging)
        offer.loaded(firstURL, for: first)
        #expect(offer.domain == "example.com" && offer.page == firstURL && !offer.isChanging)
        offer.announce(second)
        #expect(offer.domain == "example.com")
        // Shown, but not to be opened.
        #expect(offer.page == nil && offer.isChanging)
        offer.loaded(secondURL, for: second)
        #expect(offer.domain == "example.org" && offer.page == secondURL && !offer.isChanging)
    }

    @Test func previousDomainGoesWhenThePageDoesNotArrive() {
        var offer = OfferedPage(announcement: first, page: firstURL)
        offer.announce(second)
        offer.forgetPrevious(for: second)
        #expect(offer.domain == nil && !offer.isChanging)
        // A late answer still counts, and forgetting later does not remove it.
        offer.loaded(secondURL, for: second)
        offer.forgetPrevious(for: second)
        #expect(offer.domain == "example.org")
    }

    @Test func quickPageChangesKeepTheLastKnownDomain() {
        var offer = OfferedPage(announcement: first, page: firstURL)
        offer.announce(second)
        offer.announce(third)
        #expect(offer.domain == "example.com" && offer.isChanging)
        // What was still on its way for the page in between changes nothing.
        offer.loaded(secondURL, for: second)
        offer.forgetPrevious(for: second)
        #expect(offer.domain == "example.com" && offer.isChanging && offer.page == nil)
        // The same page announced again neither.
        offer.announce(third)
        #expect(offer.domain == "example.com")
    }

    @Test func anotherBrowserDoesNotKeepTheDomain() {
        var offer = OfferedPage(announcement: first, page: firstURL)
        offer.announce(Handoff.Announcement(sequence: 2, app: Handoff.App.samsungInternetBeta, version: 1))
        #expect(offer.domain == nil && !offer.isChanging)
    }
}
