import Foundation
import Testing
@testable import GalaxyCore

@Suite struct ClipboardTests {
    let mac = try! BluetoothAddress("02:00:00:00:00:01")
    let phone = try! BluetoothAddress("02:00:00:00:00:02")
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func phoneContext(sequence: UInt8, kind: UInt8 = 1) -> Data {
        ClipContext.make(local: phone, event: .init(sequence: sequence, kind: kind, flags: 2), contextSequence: 5)
    }

    func metadata(_ text: String, id: Int64 = 1) throws -> Data {
        try Gzip.compress(JSONEncoder().encode(ClipText(text: text, source: phone, millis: id)))
    }

    @Test func gzipRoundTrip() throws {
        let text = Data(String(repeating: "café 日本語 🚀\n", count: 300).utf8)
        let compressed = try Gzip.compress(text)
        #expect(compressed.prefix(2) == Data([0x1F, 0x8B]))
        #expect(try Gzip.decompress(compressed) == text)
        #expect(throws: GalaxyError.self) { try Gzip.decompress(Data([0, 1, 2])) }
    }

    @Test func contextRoundTrip() throws {
        let context = ClipContext.make(local: mac, event: .init(sequence: 41, kind: 1, flags: 2), contextSequence: 2)
        #expect(try ClipContext.event(in: context) == .init(sequence: 41, kind: 1, flags: 2))
        #expect(try ClipContext.event(in: ClipContext.make(local: mac, event: nil, contextSequence: 2)) == nil)
        #expect(throws: GalaxyError.self) { try ClipContext.event(in: context.dropLast()) }
    }

    @Test func contextToleratesWhatItCanRead() throws {
        func context(_ ltv: [UInt8]) -> Data {
            Data([2, 24, 0, 0, 0x65] + [UInt8](repeating: 0, count: 8) + [0x21, 16, UInt8(ltv.count)] + ltv)
        }
        let event = ClipContext.Event(sequence: 7, kind: 1, flags: 2)
        // Empty items are skipped, and an event before a damaged item still counts.
        #expect(try ClipContext.event(in: context([0x07, 0x42, 2, 7, 1, 2])) == event)
        #expect(try ClipContext.event(in: context([0x42, 2, 7, 1, 2, 0x57, 1])) == event)
        #expect(throws: GalaxyError.self) { try ClipContext.event(in: context([0x57, 1])) }
        // The area may start inside the header.
        #expect(try ClipContext.event(in: Data([2, 24, 0, 0, 0x65, 0, 0, 0, 0x42, 2, 7, 1, 2, 0x21, 8, 5])) == event)
    }

    @Test func phoneCopyIsRequestedAndDelivered() throws {
        var engine = ClipboardEngine(local: mac)
        // Phone announces copy #7 in the context of any command.
        let out = try engine.handle(handler: 100, command: Command(id: 9, kind: .response), context: phoneContext(sequence: 7), now: t0)
        #expect(out == [.send(.clipboard, Command(id: 4, kind: .request, payload: Data([7])))])
        // Phone answers with inline metadata.
        let reply = Command(id: 4, kind: .response, payload: Data([7, 8]) + (try metadata("ciao 👋")))
        let got = try engine.handle(handler: 2, command: reply, context: phoneContext(sequence: 7), now: t0)
        guard case .received(let clip) = got.first else { Issue.record("no clip"); return }
        #expect(clip.text == "ciao 👋")
        // Writing it to the Mac pasteboard must not bounce back to the phone.
        #expect(try engine.copied(text: "ciao 👋", now: t0) == [])
        #expect(try engine.copied(text: "nuovo testo", now: t0).count == 1)
    }

    @Test func macCopyIsAnnouncedAndServed() throws {
        var engine = ClipboardEngine(local: mac, localSequence: 9)
        #expect(try engine.copied(text: "dal Mac", now: t0) == [.send(.clipboard, Command(id: 255, kind: .event))])
        #expect(engine.localSequence == 10)
        // The outgoing context carries our copy event.
        #expect(try ClipContext.event(in: engine.nextContext()) == .init(sequence: 10, kind: 1, flags: 2))
        // Phone requests sequence 10.
        let out = try engine.handle(handler: 2, command: Command(id: 4, kind: .request, payload: Data([10])), context: Data(), now: t0)
        guard case .send(_, let response) = out.first else { Issue.record("no response"); return }
        #expect(Array(response.payload.prefix(2)) == [10, 8])
        let clip = try JSONDecoder().decode(ClipText.self, from: Gzip.decompress(response.payload.dropFirst(2)))
        #expect(clip.text == "dal Mac")
        #expect(clip.source == mac.description)
        // Unknown sequence -> unavailable.
        let missing = try engine.handle(handler: 2, command: Command(id: 4, kind: .request, payload: Data([3])), context: Data(), now: t0)
        #expect(missing == [.send(.clipboard, Command(id: 4, kind: .response, payload: Data([3, 9])))])
    }

    @Test func ignoresStaleEventRightAfterLocalCopy() throws {
        var engine = ClipboardEngine(local: mac)
        _ = try engine.copied(text: "x", now: t0)
        #expect(try engine.handle(handler: 2, command: Command(id: 4, kind: .request, payload: Data([2])), context: phoneContext(sequence: 5), now: t0.addingTimeInterval(0.5)).count == 1)
        // The same sequence later from an advertisement is a real copy.
        #expect(try engine.observed(advertisement: phoneContext(sequence: 5), now: t0.addingTimeInterval(1)).count == 1)
    }

    @Test func sameSequenceIsRequestedOnce() throws {
        var engine = ClipboardEngine(local: mac)
        #expect(try engine.observed(advertisement: phoneContext(sequence: 3), now: t0).count == 1)
        #expect(try engine.observed(advertisement: phoneContext(sequence: 3), now: t0).isEmpty)
    }

    @Test func staleEventsDoNotCauseRequestLoops() throws {
        var engine = ClipboardEngine(local: mac)
        // Commands carry #8 while lagging advertisements still carry #7.
        #expect(try engine.observed(advertisement: phoneContext(sequence: 7), now: t0).count == 1)
        #expect(try engine.observed(advertisement: phoneContext(sequence: 8), now: t0).count == 1)
        for _ in 0..<5 {
            #expect(try engine.observed(advertisement: phoneContext(sequence: 7), now: t0).isEmpty)
            #expect(try engine.observed(advertisement: phoneContext(sequence: 8), now: t0).isEmpty)
        }
        // The outdated answer is dropped; the latest one is delivered.
        let seven = Command(id: 4, kind: .response, payload: Data([7, 8]) + (try metadata("sette", id: 7)))
        let eight = Command(id: 4, kind: .response, payload: Data([8, 8]) + (try metadata("otto", id: 8)))
        #expect(try engine.handle(handler: 2, command: seven, context: Data(), now: t0).isEmpty)
        guard case .received(let clip) = try engine.handle(handler: 2, command: eight, context: Data(), now: t0).first else { Issue.record("lost"); return }
        #expect(clip.text == "otto")
    }

    @Test func phoneImageOpensDataChannel() throws {
        var engine = ClipboardEngine(local: mac)
        #expect(try engine.observed(advertisement: phoneContext(sequence: 4, kind: 4), now: t0)
                == [.send(.clipboard, Command(id: 6, kind: .request, payload: Data([4])))])
        #expect(try engine.handle(handler: 2, command: Command(id: 6, kind: .response, payload: Data([10])), context: Data(), now: t0)
                == [.openImageChannel(sequence: 4)])
        let refused = Command(id: 2, kind: .response, payload: Data(#"{"RC":3,"CN":"ab12"}"#.utf8))
        #expect(try engine.handle(handler: 100, command: refused, context: Data(), now: t0) == [.channelRefused(code: 3)])
    }

    @Test func otherKindsAreUnsupported() throws {
        var engine = ClipboardEngine(local: mac)
        #expect(try engine.observed(advertisement: phoneContext(sequence: 4, kind: 3), now: t0) == [.unsupported(kind: 3)])
    }

    @Test func answersPingsAndReportsWifiOffer() throws {
        var engine = ClipboardEngine(local: mac)
        #expect(try engine.handle(handler: 100, command: Command(id: 6, kind: .request), context: Data()) == [.send(.communication, Command(id: 6, kind: .response))])
        let offer = Command(id: 1, kind: .request, payload: Data(#"{"CN":"abc","ARRAY":[{"IP":"192.168.1.10","LPT":4000,"SUBNET":"192.168.1.0"}]}"#.utf8))
        #expect(try engine.handle(handler: 100, command: offer, context: Data())
                == [.handoverOffer(channel: "abc", endpoints: [.init(ip: "192.168.1.10", port: 4000, subnet: "192.168.1.0")])])
        #expect(String(decoding: WifiOffer.reply(channel: "abc", accepted: false), as: UTF8.self) == #"{"CN":"abc","RC":2}"#)
    }

    @Test func macImageSmallIsServedInline() throws {
        var engine = ClipboardEngine(local: mac, localSequence: 20)
        #expect(try engine.copied(image: Data(repeating: 1, count: 100), fileName: "image.png", now: t0).count == 1)
        #expect(try ClipContext.event(in: engine.nextContext())?.kind == 4)
        // Metadata is a FILE clip.
        guard case .send(_, let meta) = try engine.handle(handler: 2, command: Command(id: 4, kind: .request, payload: Data([21])), context: Data(), now: t0).first else { Issue.record("no meta"); return }
        let clip = try JSONDecoder().decode(ClipText.self, from: Gzip.decompress(meta.payload.dropFirst(2)))
        #expect(clip.type == "FILE")
        #expect(clip.files?.first?.fileLength == 100)
        // Phone opens its session, we confirm.
        #expect(try engine.handle(handler: 2, command: Command(id: 6, kind: .request, payload: Data([21])), context: Data(), now: t0) == [.prepareImageSession(sequence: 21)])
        #expect(engine.imageSession(sequence: 21, ready: true) == [.send(.clipboard, Command(id: 6, kind: .response, payload: Data([10])))])
        // GET_CLIP: inline archive.
        guard case .send(_, let clipResponse) = try engine.handle(handler: 2, command: Command(id: 1, kind: .request, payload: Data([21])), context: Data(), now: t0).first else { Issue.record("no clip"); return }
        #expect(Array(clipResponse.payload.prefix(2)) == [21, 1])
        #expect(Array(clipResponse.payload.dropFirst(2).prefix(4)) == [0x50, 0x4B, 0x03, 0x04])
    }

    @Test func macImageLargeGoesThroughDataChannel() throws {
        var engine = ClipboardEngine(local: mac, localSequence: 1)
        _ = try engine.copied(image: Data(repeating: 7, count: 50_000), fileName: "image.jpg", now: t0)
        guard case .send(_, let clipResponse) = try engine.handle(handler: 2, command: Command(id: 1, kind: .request, payload: Data([2])), context: Data(), now: t0).first else { Issue.record("no clip"); return }
        #expect(Array(clipResponse.payload.prefix(2)) == [2, 7])
        let length = try ClipboardData.length(clipResponse.payload.dropFirst(2))
        let request = Command(id: 2, kind: .request, payload: Data(#"{"CN":"f00d","HI":2,"ARRAY":[{"IP":"192.168.1.10","LPT":5000}]}"#.utf8))
        let out = try engine.handle(handler: 100, command: request, context: Data(), now: t0)
        guard case .uploadChannel(let channel, let endpoints, let sequence, let data) = out.first else { Issue.record("no upload"); return }
        #expect(channel == "f00d")
        #expect(endpoints.first?.port == 5000)
        #expect(sequence == 2)
        #expect(data.count == length)
        // A second request has nothing left to send.
        guard case .send(_, let refusal) = try engine.handle(handler: 100, command: request, context: Data(), now: t0).first else { Issue.record("no refusal"); return }
        #expect(String(decoding: refusal.payload, as: UTF8.self).contains(#""RC":2"#))
    }

    /// The context is read whatever the command: a copy announced by one we don't know is still requested.
    @Test(arguments: [(12, 4, 1), (2, 4, 9), (100, 6, 0), (2, 99, 1)] as [(UInt64, UInt64, UInt64)])
    func unknownCommandStillAnnouncesCopy(handler: UInt64, id: UInt64, kind: UInt64) throws {
        var engine = ClipboardEngine(local: mac)
        var command = Command(id: id, kind: .request, payload: Data([7]))
        command.kind = kind
        #expect(try engine.handle(handler: handler, command: command, context: phoneContext(sequence: 7), now: t0)
                == [.send(.clipboard, Command(id: 4, kind: .request, payload: Data([7])))])
        #expect(try engine.handle(handler: handler, command: command, context: phoneContext(sequence: 7), now: t0).isEmpty)
        #expect(throws: GalaxyError.self) {
            try engine.handle(handler: handler, command: command, context: phoneContext(sequence: 8).dropLast(), now: t0)
        }
    }

    /// The phone may still fetch an image it asked for after a text copy, but not after another image.
    @Test func onlyAnImageCopyDropsThePendingUpload() throws {
        var engine = ClipboardEngine(local: mac, localSequence: 1)
        let getClip = Command(id: 1, kind: .request, payload: Data([2]))
        let request = Command(id: 2, kind: .request, payload: Data(#"{"CN":"f00d","HI":2,"ARRAY":[{"IP":"192.168.1.10","LPT":5000}]}"#.utf8))
        _ = try engine.copied(image: Data(repeating: 7, count: 50_000), fileName: "image.jpg", now: t0)
        _ = try engine.handle(handler: 2, command: getClip, context: Data(), now: t0)

        var afterText = engine
        _ = try afterText.copied(text: "ciao", now: t0)
        guard case .uploadChannel(_, _, 2, _) = try afterText.handle(handler: 100, command: request, context: Data(), now: t0).first else { Issue.record("upload lost"); return }

        _ = try engine.copied(image: Data([1]), fileName: "image.png", now: t0)
        #expect(try engine.handle(handler: 100, command: request, context: Data(), now: t0)
                == [.send(.communication, Command(id: 2, kind: .response, payload: WifiOffer.reply(channel: "f00d", accepted: false)))])
    }

    @Test func contextSequenceWraps() {
        var engine = ClipboardEngine(local: mac, contextSequence: 62)
        _ = engine.nextContext()
        #expect(engine.contextSequence == 1)
    }
}
