import Foundation
import Testing
@testable import GalaxyCore

@Suite struct MiracastTests {
    @Test func sourceReadyLayout() {
        let id = UUID(uuid: (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16))
        let data = [UInt8](MICE.sourceReady(name: "Mac", rtspPort: 7236, sourceID: id))
        let source: [UInt8] = [3, 0, 16, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]
        #expect(data == [0, 37, 1, 1, 0, 0, 6, 0x4D, 0, 0x61, 0, 0x63, 0, 2, 0, 2, 0x1C, 0x44] + source)
        #expect([UInt8](MICE.stopProjection(sourceID: id)) == [0, 23, 1, 2] + source)
        // Lengths over one byte, and a letter outside ASCII: 200 times U+0142, 400 bytes.
        let long = [UInt8](MICE.sourceReady(name: String(repeating: "\u{142}", count: 200), rtspPort: 7236, sourceID: id))
        #expect(long.count == 0x01AF && Array(long.prefix(9)) == [0x01, 0xAF, 1, 1, 0, 0x01, 0x90, 0x42, 0x01])
    }

    /// The exchange recorded with a Galaxy Tab S9 (One UI 9).
    @Test func sessionUpToPlay() throws {
        var source = WFDSource()
        func text(_ outputs: [WFDSource.Output]) -> [String] {
            outputs.compactMap { if case .send(let d) = $0 { String(decoding: d, as: UTF8.self) } else { nil } }
        }
        #expect(text(source.start()).first?.hasPrefix("OPTIONS * RTSP/1.0\r\nCSeq: 1\r\nRequire: org.wfa.wfd1.0") == true)
        #expect(try source.receive(Data("RTSP/1.0 200 OK\r\nCSeq: 1\r\nPublic: org.wfa.wfd1.0, GET_PARAMETER, SET_PARAMETER\r\n\r\n".utf8)).isEmpty)
        let m2 = text(try source.receive(Data("OPTIONS * RTSP/1.0\r\nCSeq: 1\r\nRequire: org.wfa.wfd1.0\r\n\r\n".utf8)))
        #expect(m2.count == 2 && m2[0].contains("Public: org.wfa.wfd1.0") && m2[1].hasPrefix("GET_PARAMETER"))
        let caps = "wfd_video_formats: 00 00 01 01 0001bde1 00300000 000003c0 00 0000 0000 0f none none\r\nwfd_client_rtp_ports: RTP/AVP/UDP;unicast 19000 0 mode=play\r\n"
        let m4 = text(try source.receive(Data("RTSP/1.0 200 OK\r\nCSeq: 2\r\nContent-Type: text/parameters\r\nContent-Length: \(caps.utf8.count)\r\n\r\n\(caps)".utf8)))
        #expect(m4.first?.contains("wfd_client_rtp_ports: RTP/AVP/UDP;unicast 19000 0 mode=play") == true)
        let m5 = text(try source.receive(Data("RTSP/1.0 200 OK\r\nCSeq: 3\r\n\r\n".utf8)))
        #expect(m5.first?.contains("wfd_trigger_method: SETUP") == true)
        #expect(try source.receive(Data("RTSP/1.0 200 OK\r\nCSeq: 4\r\n\r\n".utf8)).isEmpty)
        let setup = text(try source.receive(Data("SETUP rtsp://127.0.0.1/wfd1.0/streamid=0 RTSP/1.0\r\nCSeq: 2\r\nTransport: RTP/AVP/UDP;unicast;client_port=19000\r\n\r\n".utf8)))
        #expect(setup.first?.contains("Session: \(source.session);timeout=30") == true)
        let play = try source.receive(Data("PLAY rtsp://127.0.0.1/wfd1.0/streamid=0 RTSP/1.0\r\nCSeq: 3\r\nSession: \(source.session)\r\n\r\n".utf8))
        #expect(play.contains(.play(rtpPort: 19000)))
        let idr = try source.receive(Data("SET_PARAMETER rtsp://localhost/wfd1.0 RTSP/1.0\r\nCSeq: 4\r\nContent-Length: 17\r\n\r\nwfd_idr_request\r\n".utf8))
        #expect(idr.contains(.keyFrameRequested))
    }

    /// M4 for a sink with these `wfd2_video_formats`, and the codec agreed on.
    private func m4(preferHEVC: Bool, formats: String?) throws -> (body: String, codec: WFDVideoCodec) {
        var source = WFDSource()
        source.preferHEVC = preferHEVC
        source.hevcSize = (2960, 1848)
        source.extraParameters = ["wfd2_video_formats: old", "x_other: 1"]
        _ = source.start()
        _ = try source.receive(Data("RTSP/1.0 200 OK\r\nCSeq: 1\r\n\r\n".utf8))
        _ = try source.receive(Data("OPTIONS * RTSP/1.0\r\nCSeq: 1\r\nRequire: org.wfa.wfd1.0\r\n\r\n".utf8))
        let caps = (formats.map { "wfd2_video_formats: \($0)\r\n" } ?? "") + "wfd_client_rtp_ports: RTP/AVP/UDP;unicast 19000 0 mode=play\r\n"
        let output = try source.receive(Data("RTSP/1.0 200 OK\r\nCSeq: 2\r\nContent-Length: \(caps.utf8.count)\r\n\r\n\(caps)".utf8))
        guard case .send(let data)? = output.first else { return ("", source.codec) }
        return (String(decoding: data, as: UTF8.self), source.codec)
    }

    /// The formats a Galaxy Tab S9 lists: H.264 twice, then H.265.
    private static let tabS9Formats = "00 01 01 0040 00000001bde1 0000c0300000 0000000003c0 00 0000 0000 0f 00, 01 02 0040 00000001bde1 0000c0300000 0000000003c0 00 0000 0000 0f 00, 02 01 0008 00000001bde1 0000c0300000 0000000003c0 00 0000 0000 0f 00"

    @Test func hevcWhenPreferredAndListed() throws {
        let (body, codec) = try m4(preferHEVC: true, formats: Self.tabS9Formats)
        #expect(codec == .hevc)
        #expect(body.contains("\r\nwfd2_video_formats: 00 02 01 0010 000000000000 000200000000 "))
        #expect(body.contains("\r\nwfd_sec_sink_resolution: 2960x1848\r\n"))
        // Ours replaces the one from the extra parameters; the others stay.
        #expect(!body.contains("wfd2_video_formats: old") && body.contains("x_other: 1"))
    }

    @Test(arguments: [(false, tabS9Formats), (true, "none"), (true, nil),
                      (true, "00 01 01 0040 00000001bde1 0000c0300000 0000000003c0 00 0000 0000 0f 00, 01 02 0040 000000000002 000000000000 000000000000 00 0000 0000 0f 00")] as [(Bool, String?)])
    func h264Otherwise(preferHEVC: Bool, formats: String?) throws {
        let (body, codec) = try m4(preferHEVC: preferHEVC, formats: formats)
        #expect(codec == .h264)
        #expect(!body.contains("wfd_sec_sink_resolution") && body.contains("wfd2_video_formats: old"))
    }

    @Test(arguments: [("SM-X710", 120), ("SM-X916B", 120), ("sm-x920", 120), ("SM-T870", 120), ("SM-T976B", 120),
                      ("SM-T860", 60), ("SM-T733", 60), ("SM-X510", 60), ("SM-X210", 60), (nil, 60)] as [(String?, Int)])
    func refreshRateByModel(model: String?, rate: Int) {
        #expect(SecondScreen.refreshRate(model: model) == rate)
    }

    /// A sink port beyond 65535 (in M3 or in the SETUP Transport) is ignored like a non-numeric one,
    /// so PLAY never hands out a port the app can't turn into a UInt16.
    @Test(arguments: [(m3: 70000, setup: 19000), (m3: 19000, setup: 70000), (m3: 70000, setup: 70000), (m3: 65536, setup: 65536)])
    func outOfRangeSinkPortIgnored(m3: Int, setup: Int) throws {
        var source = WFDSource()
        func text(_ outputs: [WFDSource.Output]) -> [String] {
            outputs.compactMap { if case .send(let d) = $0 { String(decoding: d, as: UTF8.self) } else { nil } }
        }
        _ = source.start()
        _ = try source.receive(Data("RTSP/1.0 200 OK\r\nCSeq: 1\r\n\r\n".utf8))
        _ = try source.receive(Data("OPTIONS * RTSP/1.0\r\nCSeq: 1\r\nRequire: org.wfa.wfd1.0\r\n\r\n".utf8))
        let caps = "wfd_client_rtp_ports: RTP/AVP/UDP;unicast \(m3) 0 mode=play\r\n"
        let m4 = text(try source.receive(Data("RTSP/1.0 200 OK\r\nCSeq: 2\r\nContent-Length: \(caps.utf8.count)\r\n\r\n\(caps)".utf8)))
        #expect(m4.first?.contains("wfd_client_rtp_ports: RTP/AVP/UDP;unicast 19000 0 mode=play") == true)
        _ = try source.receive(Data("SETUP rtsp://127.0.0.1/wfd1.0/streamid=0 RTSP/1.0\r\nCSeq: 2\r\nTransport: RTP/AVP/UDP;unicast;client_port=\(setup)\r\n\r\n".utf8))
        let play = try source.receive(Data("PLAY rtsp://127.0.0.1/wfd1.0/streamid=0 RTSP/1.0\r\nCSeq: 3\r\nSession: \(source.session)\r\n\r\n".utf8))
        #expect(play.contains(.play(rtpPort: 19000)))
        #expect(source.rtpPort == 19000)
    }

    @Test func messagesSplitAcrossReads() throws {
        var buffer = Data("RTSP/1.0 200 OK\r\nCSeq: 1\r\nContent-Length: 4\r\n\r\nab".utf8)
        #expect(try RTSPMessage.parse(&buffer).isEmpty)
        buffer += Data("cdOPTIONS".utf8)
        let messages = try RTSPMessage.parse(&buffer)
        #expect(messages.count == 1 && messages[0].body == "abcd")
        #expect(String(decoding: buffer, as: UTF8.self) == "OPTIONS")
    }

    /// A body line that is only ":" is skipped instead of crashing.
    @Test func bareColonBodyLine() throws {
        #expect(RTSPMessage(startLine: "RTSP/1.0 200 OK", body: ":\r\n").parameters.isEmpty)
        var buffer = Data("SET_PARAMETER rtsp://localhost/wfd1.0 RTSP/1.0\r\nCSeq: 4\r\nContent-Length: 3\r\n\r\n:\r\n".utf8)
        let messages = try RTSPMessage.parse(&buffer)
        #expect(messages.count == 1 && messages[0].parameters.isEmpty)
    }

    @Test func transportStream() {
        var packetizer = MPEGTSPacketizer()
        // 334 leaves exactly one spare byte in the second video packet: an adaptation field of length 0.
        for size in [10, 165, 166, 167, 176, 183, 184, 334, 1000, 50_000] {
            let au = Data([0, 0, 0, 1, 0x65]) + Data(repeating: 0xAB, count: size)
            let datagrams = packetizer.packetize(accessUnit: au, pts90k: 90_000, keyFrame: size == 10)
            var payload = Data()
            for (index, datagram) in datagrams.enumerated() {
                #expect(datagram[0] == 0x80)
                #expect(datagram[1] & 0x7F == 33)
                #expect((datagram[1] & 0x80 != 0) == (index == datagrams.count - 1))
                let ts = datagram.dropFirst(12)
                #expect(ts.count % 188 == 0 && ts.count / 188 <= 7)
                for offset in stride(from: ts.startIndex, to: ts.endIndex, by: 188) {
                    #expect(ts[offset] == 0x47)
                    let pid = UInt16(ts[offset + 1] & 0x1F) << 8 | UInt16(ts[offset + 2])
                    guard pid == 0x1011 else { continue }
                    var start = offset + 4
                    if ts[offset + 3] & 0x20 != 0 { start += 1 + Int(ts[offset + 4]) }
                    payload += ts[start..<(offset + 188)]
                }
            }
            // PES header (14) + AUD (6) + access unit, nothing lost or padded.
            #expect(payload.count == 14 + 6 + au.count)
            #expect(payload.suffix(au.count) == au)
        }
    }

    /// HEVC: its own stream type in the PMT, and the delimiter after the frame.
    @Test func hevcTransportStream() throws {
        var packetizer = MPEGTSPacketizer()
        packetizer.codec = .hevc
        let au = Data([0, 0, 0, 1, 0x26, 0x01]) + Data(repeating: 0xAB, count: 100)
        let ts = try #require(packetizer.packetize(accessUnit: au, pts90k: 90_000, keyFrame: true).first).dropFirst(12)
        let packets = stride(from: ts.startIndex, to: ts.endIndex, by: 188).map { [UInt8](ts[$0..<($0 + 188)]) }
        func pid(_ packet: [UInt8]) -> Int { Int(packet[1] & 0x1F) << 8 | Int(packet[2]) }
        let pmt = try #require(packets.first { pid($0) == 0x100 })
        // TS header (4), pointer (1), 12 bytes of section before the stream entry.
        #expect(pmt[17] == 0x24)
        let video = try #require(packets.first { pid($0) == 0x1011 })
        #expect(Data(video).suffix(au.count + 7) == au + Data([0, 0, 0, 1, 0x46, 0x01, 0x50]))
    }

    // MARK: Pacing

    /// Runs `count` frames at 120 fps captured from `start` on, each `transit` seconds on its way.
    private func run(_ pacing: inout SinkPacing, from start: Double, count: Int, transit: (Int) -> Double = { _ in 0.005 },
                     bytes: Int = 1000, isRepeat: Bool = false) -> [UInt64] {
        (0..<count).map { index in
            let captured = start + Double(index) / 120
            return pacing.timestamp(captured: captured, sent: captured + transit(index), bytes: bytes, isRepeat: isRepeat)
        }
    }

    @Test func pacingTakesANewReferenceOnceSettled() {
        var pacing = SinkPacing(lead: 0.02)
        // The first frame, a key frame, leaves 60 ms late.
        let pts = run(&pacing, from: 100, count: 600) { $0 == 0 ? 0.06 : 0.005 }
        let restarts = pts.indices.filter { pts[$0] == 0 }
        #expect(restarts.count == 2 && restarts[0] == 0)
        #expect((230...260).contains(restarts[1]))
        // Then the times are even, whatever the way took, and `lead` after a frame's arrival.
        let steady = pts[(restarts[1] + 2)...]
        #expect(zip(steady, steady.dropFirst()).allSatisfy { abs(Int($1) - Int($0) - 750) <= 1 })
        #expect(abs(pacing.delay - 0.025) < 0.001)
    }

    @Test func pacingIgnoresJitter() {
        var pacing = SinkPacing(lead: 0.02)
        let pts = run(&pacing, from: 100, count: 1200) { 0.005 + Double($0 % 7) * 0.0005 }
        let steady = pts.suffix(600)
        #expect(zip(steady, steady.dropFirst()).allSatisfy { abs(Int($1) - Int($0) - 750) <= 1 })
    }

    /// Heavy frames get more time at once; it goes back only after a while. Time never runs backwards.
    @Test func pacingFollowsTheLoad() {
        var pacing = SinkPacing(lead: 0.02)
        _ = run(&pacing, from: 100, count: 480)
        let light = pacing.delay
        let heavy = run(&pacing, from: 104, count: 240, bytes: 40_000)
        #expect(pacing.delay > light + 0.004)
        #expect(zip(heavy, heavy.dropFirst()).allSatisfy { $0 < $1 })
        let after = run(&pacing, from: 106, count: 600)
        #expect(pacing.delay > light + 0.004)
        #expect(zip(after, after.dropFirst()).allSatisfy { $0 < $1 })
        _ = run(&pacing, from: 111, count: 1200)
        #expect(abs(pacing.delay - light) < 0.001)
    }

    /// The reference is renewed every minute, and after 10 s already on a still screen.
    @Test func pacingRenewsTheReference() {
        var moving = SinkPacing(lead: 0.02)
        let pts = run(&moving, from: 100, count: 120 * 70)
        #expect(pts.filter { $0 == 0 }.count == 3)
        var still = SinkPacing(lead: 0.02)
        _ = run(&still, from: 100, count: 360)
        let repeats = (0..<48).map { still.timestamp(captured: 103 + Double($0) / 4, sent: 103.01 + Double($0) / 4, bytes: 500, isRepeat: true) }
        #expect(repeats.filter { $0 == 0 }.count == 1)
    }

    @Test func crcMatchesMPEG2() {
        // PAT section for program 1 -> PMT 0x100 (well-known value).
        let pat: [UInt8] = [0x00, 0xB0, 13, 0x00, 0x01, 0xC1, 0x00, 0x00, 0x00, 0x01, 0xE1, 0x00]
        #expect(MPEGTSPacketizer.crc32(pat) == [0xE8, 0xF9, 0x5E, 0x7D])
    }

    @Test func uibcTouches() {
        var parser = UIBCParser()
        // Touch down, one pointer (id 0) at (960, 540), with a timestamp; then a move split across reads.
        let down: [UInt8] = [0x20, 0x00, 0x00, 15, 0x12, 0x34, 0, 0x00, 6, 1, 0, 0x03, 0xC0, 0x02, 0x1C]
        #expect(parser.receive(Data(down)) == [.down(pointer: 0, x: 960, y: 540)])
        let move: [UInt8] = [0x00, 0x00, 0x00, 13, 2, 0x00, 6, 1, 0, 0x00, 0x0A, 0x00, 0x14]
        #expect(parser.receive(Data(move.prefix(5))).isEmpty)
        #expect(parser.receive(Data(move.dropFirst(5))) == [.move(pointer: 0, x: 10, y: 20)])
    }
}
