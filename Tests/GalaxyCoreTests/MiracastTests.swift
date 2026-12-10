import Foundation
import Testing
@testable import GalaxyCore

@Suite struct MiracastTests {
    @Test func sourceReadyLayout() {
        let id = UUID(uuid: (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16))
        let data = [UInt8](MICE.sourceReady(name: "Mac", rtspPort: 7236, sourceID: id))
        #expect(data.count == 2 + 2 + 3 + 6 + 3 + 2 + 3 + 16)
        #expect(Int(data[0]) << 8 | Int(data[1]) == data.count)
        #expect(Array(data[2...3]) == [1, 1])
        #expect(Array(data[4...6]) == [0, 0, 6] && Array(data[7...12]) == [0x4D, 0, 0x61, 0, 0x63, 0])
        #expect(Array(data[13...17]) == [2, 0, 2, 0x1C, 0x44])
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
        for size in [10, 165, 166, 167, 176, 183, 184, 1000, 50_000] {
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
