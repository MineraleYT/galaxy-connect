import Foundation
import Testing
@testable import GalaxyCore

/// Frames captured from a Galaxy S26 Ultra (One UI 8) playing Spotify.
@Suite struct PhoneMediaTests {
    private func hex(_ text: String) -> Data {
        let digits = Array(text.filter(\.isHexDigit))
        return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...$0 + 1]), radix: 16)! })
    }

    private func sent(_ outputs: [PhoneMediaSession.Output]) -> [Data] {
        outputs.compactMap { if case .send(let data) = $0 { data } else { nil } }
    }

    private func changes(_ outputs: [PhoneMediaSession.Output]) -> [NowPlaying] {
        outputs.compactMap { if case .changed(let value) = $0 { value } else { nil } }
    }

    @Test func opening() {
        var session = PhoneMediaSession()
        let frames = sent(session.start())
        #expect(frames == [
            hex("10 11 0e 03 48 00 00 19 58 31 00 00 05 01 00 00 00 00"),
            hex("20 11 0e 03 48 00 00 19 58 31 00 00 05 02 00 00 00 00"),
            hex("30 11 0e 01 48 00 00 19 58 20 00 00 19 00 00 00 00 00 00 00 00 04 00 00 00 01 00 00 00 02 00 00 00 03 00 00 00 07"),
            hex("40 11 0e 01 48 00 00 19 58 30 00 00 00"),
        ])
    }

    @Test func lengthOverOneByte() {
        let parameters = [UInt8](repeating: 7, count: 300)
        let body = AVRCP.Vendor(pdu: 0x20, parameters: parameters).body(.status)
        #expect(body == [0x01, 0x48, 0x00, 0x00, 0x19, 0x58, 0x20, 0x00, 0x01, 0x2C] + parameters)
        #expect(AVRCP.Frame(label: 5, isResponse: true, body: [9, 8]).bytes == hex("52 11 0e 09 08"))
    }

    @Test func trackAndStatus() {
        var session = PhoneMediaSession()
        _ = session.start()
        let track = hex("""
            32 11 0e 0c 48 00 00 19 58 20 00 00 68 07 00 00 00 01 00 6a 00 12 53 65 72 70 65 6e 74 69 20 41 20 53 6f 6e 61 67 6c 69
            00 00 00 02 00 6a 00 0d 53 66 65 72 61 20 45 62 62 61 73 74 61 00 00 00 03 00 6a 00 08 52 6f 63 6b 73 74 61 72
            00 00 00 04 00 6a 00 01 31 00 00 00 05 00 6a 00 01 31 00 00 00 06 00 6a 00 00 00 00 00 07 00 6a 00 06 31 39 34 31 37 33
            """)
        let afterTrack = try! #require(changes(session.receive(track)).last)
        #expect(afterTrack.title == "Serpenti A Sonagli" && afterTrack.artist == "Sfera Ebbasta" && afterTrack.album == "Rockstar")
        #expect(afterTrack.duration == 194.173)

        let at = Date(timeIntervalSince1970: 1_000)
        let status = hex("62 11 0e 0c 48 00 00 19 58 30 00 00 09 00 02 f6 7d 00 02 43 01 01")
        let playing = try! #require(changes(session.receive(status, now: at)).last)
        #expect(playing.status == .playing && playing.position == 148.225 && playing.isPlaying)
        #expect(playing.position(at: at.addingTimeInterval(10)) == 158.225)
        // Never past the end of the track.
        #expect(playing.position(at: at.addingTimeInterval(1_000)) == 194.173)
    }

    @Test func notifications() {
        var session = PhoneMediaSession()
        _ = session.start()
        // Interim answers to the registrations: the current status, no new requests.
        let interim = session.receive(hex("12 11 0e 0f 48 00 00 19 58 31 00 00 02 01 01"))
        #expect(changes(interim).last?.status == .playing && sent(interim).isEmpty)
        #expect(session.receive(hex("22 11 0e 0f 48 00 00 19 58 31 00 00 09 02 00 00 00 00 00 00 00 00")).isEmpty)

        // Paused: registered again (AVRCP notifications fire once) and the position asked again.
        let at = Date(timeIntervalSince1970: 50)
        _ = session.receive(hex("62 11 0e 0c 48 00 00 19 58 30 00 00 09 00 02 f6 7d 00 00 27 10 01"), now: at)
        let paused = session.receive(hex("52 11 0e 0d 48 00 00 19 58 31 00 00 02 01 02"), now: at.addingTimeInterval(5))
        let state = try! #require(changes(paused).last)
        #expect(state.status == .paused && state.position == 15)
        let pausedFrames = sent(paused).map { [UInt8]($0) }
        #expect(pausedFrames.count == 2)
        #expect(Array(pausedFrames[0][3...]) == [0x03, 0x48, 0x00, 0x00, 0x19, 0x58, 0x31, 0x00, 0x00, 0x05, 0x01, 0, 0, 0, 0])
        #expect(pausedFrames[1][9] == 0x30)

        // New track: register again, ask for the track and the status.
        let track = sent(session.receive(hex("72 11 0e 0d 48 00 00 19 58 31 00 00 09 02 00 00 00 00 00 00 00 01"))).map { [UInt8]($0) }
        #expect(track.map { $0[9] } == [0x31, 0x20, 0x30])
        #expect(track[0][13] == 0x02)
    }

    @Test func fragmentedTrack() {
        var session = PhoneMediaSession()
        _ = session.start()
        // Start packet: one attribute whose value continues in the end packet.
        let start = sent(session.receive(hex("32 11 0e 0c 48 00 00 19 58 20 01 00 0b 01 00 00 00 01 00 6a 00 05 41 42")))
        #expect(start.count == 1 && [UInt8](start[0])[9] == 0x40 && [UInt8](start[0])[13] == 0x20)
        let end = changes(session.receive(hex("42 11 0e 0c 48 00 00 19 58 20 03 00 03 43 44 45")))
        #expect(end.last?.title == "ABCDE")
    }

    /// macOS delivers the channel as a byte stream: the phone's two notifications on a
    /// player switch came in one read, and long answers may come in pieces.
    @Test func byteStream() {
        var session = PhoneMediaSession()
        _ = session.start()
        _ = session.receive(hex("12 11 0e 0f 48 00 00 19 58 31 00 00 02 01 01"))
        let merged = hex("52 11 0e 0d 48 00 00 19 58 31 00 00 02 01 02") + hex("62 11 0e 0d 48 00 00 19 58 31 00 00 09 02 00 00 00 00 00 00 00 00")
        let out = session.receive(merged)
        #expect(changes(out).last?.status == .paused)
        // Both events registered again, and the new track asked for.
        let pdus = sent(out).map { [UInt8]($0) }.map { ($0[9], $0.count > 13 ? $0[13] : 0) }
        #expect(pdus.filter { $0.0 == 0x31 }.map(\.1) == [0x01, 0x02])
        #expect(pdus.contains { $0.0 == 0x20 })

        let status = [UInt8](hex("72 11 0e 0c 48 00 00 19 58 30 00 00 09 00 02 f6 7d 00 02 43 01 01"))
        #expect(session.receive(Data(status[..<7])).isEmpty)
        #expect(session.receive(Data(status[7..<15])).isEmpty)
        #expect(changes(session.receive(Data(status[15...]))).last?.status == .playing)
    }

    @Test func rejectedRegistration() {
        var session = PhoneMediaSession()
        _ = session.start()
        // Addressed player changed (0x16): register again and read the track and status.
        let out = sent(session.receive(hex("12 11 0e 0a 48 00 00 19 58 31 00 00 01 16"))).map { [UInt8]($0)[9] }
        #expect(out == [0x31, 0x31, 0x20, 0x30])
        // Any other rejection is left alone.
        #expect(session.receive(hex("22 11 0e 0a 48 00 00 19 58 31 00 00 01 01")).isEmpty)
        // The periodic refresh reads the track too.
        #expect(sent(session.refresh()).map { [UInt8]($0)[9] } == [0x20, 0x30])
    }

    @Test func answersThePhone() {
        var session = PhoneMediaSession()
        // The phone registers for VOLUME_CHANGED on the Mac right after connecting.
        let reply = sent(session.receive(hex("00 11 0e 03 48 00 00 19 58 31 00 00 05 0d 00 00 00 00")))
        #expect(reply == [hex("02 11 0e 08 48 00 00 19 58 31 00 00 05 0d 00 00 00 00")])
        // Another profile, a fragment or garbage: ignored.
        #expect(session.receive(hex("00 11 0f 03 48 00")).isEmpty)
        #expect(session.receive(hex("04 11 0e 03 48 00")).isEmpty)
        #expect(session.receive(Data([1, 2])).isEmpty)
    }

    @Test func volumeKeys() {
        var session = PhoneMediaSession()
        // Press only: One UI steps the volume on the release too.
        #expect(sent(session.press(.volumeUp)) == [hex("10 11 0e 00 48 7c 41 00")])
        #expect(sent(session.press(.volumeDown)) == [hex("20 11 0e 00 48 7c 42 00")])
        // Labels wrap at 16.
        for _ in 0..<12 { _ = session.press(.volumeUp) }
        #expect([UInt8](sent(session.press(.volumeUp))[0])[0] == 0xF0)
        #expect([UInt8](sent(session.press(.volumeUp))[0])[0] == 0x00)
    }

    @Test func multiControlMediaKeys() {
        #expect(MultiControlWire.press(.playPause) == [Data([0x4B, 0, 0, 164]), Data([0x4B, 1, 0, 164])])
        #expect(MultiControlWire.MediaKey.next.rawValue == 163 && MultiControlWire.MediaKey.previous.rawValue == 165)
    }
}
