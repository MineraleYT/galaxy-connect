import Foundation
import Testing
@testable import GalaxyCore

@Suite struct ClipboardDeliveryTests {
    let mac = try! BluetoothAddress("02:00:00:00:00:01")
    let phone = try! BluetoothAddress("02:00:00:00:00:02")
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    /// Text that gzip cannot shrink much below 3/4.
    private func noise(_ bytes: Int) -> String { SessionCrypto.randomBytes(bytes * 3 / 4).base64EncodedString() }

    private func served(_ engine: inout ClipboardEngine) throws -> ClipText? {
        let out = try engine.handle(handler: 2, command: Command(id: 4, kind: .request, payload: Data([engine.localSequence])), context: Data(), now: t0)
        guard case .send(_, let reply)? = out.first, reply.payload[1] == 8 else { return nil }
        return try JSONDecoder().decode(ClipText.self, from: Gzip.decompress(reply.payload.dropFirst(2)))
    }

    private func phoneContext(sequence: UInt8, kind: UInt8) -> Data {
        ClipContext.make(local: phone, event: .init(sequence: sequence, kind: kind, flags: 2), contextSequence: 5)
    }

    /// A short text with bulky HTML reaches the phone as plain text; it used to get "unavailable".
    @Test(arguments: [40_000, 1_200_000]) func bulkyHTMLFallsBackToText(size: Int) throws {
        var engine = ClipboardEngine(local: mac)
        #expect((try? engine.copied(text: "ciao", html: noise(size), now: t0))?.count == 1)
        let clip = try #require(try served(&engine))
        #expect(clip.text == "ciao" && clip.html == nil && clip.type == "TEXT")
        #expect(try ClipContext.event(in: engine.nextContext())?.kind == 1)
    }

    @Test func smallHTMLIsKept() throws {
        var engine = ClipboardEngine(local: mac)
        _ = try engine.copied(text: "ciao", html: "<b>ciao</b>", now: t0)
        #expect(try served(&engine)?.html == "<b>ciao</b>")
    }

    /// Phone text, then a phone image, then the same text copied on the Mac: the phone must hear of it.
    @Test func sameTextAfterAnotherPhoneCopyIsAnnounced() throws {
        var engine = ClipboardEngine(local: mac)
        _ = try engine.handle(handler: 100, command: Command(id: 9, kind: .response), context: phoneContext(sequence: 7, kind: 1), now: t0)
        let metadata = try Gzip.compress(JSONEncoder().encode(ClipText(text: "ciao", source: phone, millis: 1)))
        _ = try engine.handle(handler: 2, command: Command(id: 4, kind: .response, payload: Data([7, 8]) + metadata), context: Data(), now: t0)
        _ = try engine.handle(handler: 100, command: Command(id: 9, kind: .response), context: phoneContext(sequence: 8, kind: 4), now: t0)
        #expect(try engine.copied(text: "ciao", now: t0).count == 1)
    }

    /// Sequences repeat after 254 copies: an old image must not answer for a text.
    @Test func oldImageIsNotServedForText() throws {
        var engine = ClipboardEngine(local: mac)
        _ = try engine.copied(image: Data([1, 2, 3]), fileName: "image.png", now: t0)
        for n in 0..<254 { _ = try engine.copied(text: "\(n)", now: t0) }
        let out = try engine.handle(handler: 2, command: Command(id: 1, kind: .request, payload: Data([engine.localSequence])), context: Data(), now: t0)
        #expect(out == [.send(.clipboard, Command(id: 1, kind: .response, payload: Data([engine.localSequence, 4, engine.localSequence])))])
    }

    /// Linked again after a copy on the Mac: it is sent only if the phone copied nothing meanwhile.
    @Test func phoneCopyMadeWhileAwayIsNoticed() throws {
        var engine = ClipboardEngine(local: mac)
        _ = try engine.handle(handler: 100, command: Command(id: 9, kind: .response), context: phoneContext(sequence: 7, kind: 1), now: t0)
        func newer(_ context: Data, adv: Bool = false, after seconds: TimeInterval = 0) -> Bool? {
            engine.hasNewCopy(in: context, fromAdvertisement: adv, linkedFor: seconds)
        }
        let old = phoneContext(sequence: 7, kind: 1), new = phoneContext(sequence: 8, kind: 4)
        #expect(newer(old) == false)
        #expect(newer(new) == true)
        // Advertisements lag: an old copy in one tells nothing at first, a new one always does.
        #expect(newer(old, adv: true) == nil)
        #expect(newer(old, adv: true, after: 10) == false)
        #expect(newer(new, adv: true) == true)
        // A phone that had shown a copy and now shows none may have restarted.
        let none = ClipContext.make(local: phone, event: nil, contextSequence: 5)
        #expect(newer(none) == nil && newer(Data()) == nil)
    }

    @Test func phoneThatNeverCopiedHasNothingNew() {
        let engine = ClipboardEngine(local: mac)
        let none = ClipContext.make(local: phone, event: nil, contextSequence: 5)
        #expect(engine.hasNewCopy(in: none, fromAdvertisement: false, linkedFor: 0) == false)
        #expect(engine.hasNewCopy(in: none, fromAdvertisement: true, linkedFor: 60) == nil)
        #expect(engine.hasNewCopy(in: Data(), fromAdvertisement: false, linkedFor: 60) == nil)
    }

    /// With clipboard sharing off the phone's Wi-Fi offer must still get an answer. `PhoneConnection`
    /// used to keep only `.send(.communication, _)`, which dropped it.
    @Test func wifiOfferIsNotClipboardSharing() throws {
        var engine = ClipboardEngine(local: mac)
        let offer = Data(#"{"CN":"ab12","ARRAY":[{"IP":"192.168.1.5","LPT":4000}]}"#.utf8)
        let out = try engine.handle(handler: 100, command: Command(id: 1, kind: .request, payload: offer), context: phoneContext(sequence: 3, kind: 1), now: t0)
        #expect(out.count == 2)
        let kept = out.filter { !$0.isClipboard }
        guard case .handoverOffer? = kept.first, kept.count == 1 else { Issue.record("offer dropped"); return }
        let before = out.filter { if case .send(.communication, _) = $0 { return true }; return false }
        #expect(before.isEmpty)
    }
}
