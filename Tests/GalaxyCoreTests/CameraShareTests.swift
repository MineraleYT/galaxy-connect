import Foundation
import Testing
@testable import GalaxyCore

@Suite struct CameraShareTests {
    @Test func myDevicesFeature() throws {
        let command = Command(id: 2, kind: .request, payload: Data([5, 7, 1]))
        let request = try #require(MyDeviceCommand.request(handler: 11, command: command))
        #expect(request.feature == MyDeviceCommand.Feature.cameraShare.rawValue && request.on)
        #expect(DeviceResources.availabilityBits([2, 5]) == 0x4400_0000)
    }

    @Test func mediaConfigRequest() throws {
        let data = CameraShare.mediaConfig(.init(lens: .front, resolution: "1440P", bitrate: 99, fps: 30), now: Date(timeIntervalSince1970: 0))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["type"] as? String == "REQ" && object["message"] as? String == "MediaConfig")
        let entry = try #require(((object["param"] as? [String: Any])?["MediaConfigArr"] as? [[String: Any]])?.first)
        #expect(entry["mediaType"] as? String == "video")
        let property = try #require(entry["property"] as? [String: Any])
        #expect(property["cameraLens"] as? String == "front" && property["resolution"] as? String == "1440P")
        #expect(property["bitrate"] as? Int == 50 && property["fps"] as? Int == 30)
        #expect((object["timestamp"] as? String)?.count == 23)
    }

    @Test func legacyStart() {
        #expect(CameraShare.startStreaming(name: "Ale's Mac: Pro", lens: .rear) == Data("startStreamingRTP:Ale's Mac  Pro:rear".utf8))
        #expect(CameraShare.startStreaming(name: " ", lens: .front) == Data("startStreamingRTP:Mac:front".utf8))
    }

    @Test func phoneMessages() {
        let resp = #"{"type":"RESP","timestamp":"2026-12-07 10:00:00.000","message":"MediaConfig","result":{"error":0}}"#
        #expect(CameraShare.message(Data(resp.utf8)) == .mediaConfig(error: 0))
        let status = #"{"type":"INFO","message":"server_status","param":{"server_started":true}}"#
        #expect(CameraShare.message(Data(status.utf8)) == .serverStarted(true))
        let battery = #"{"type":"INFO","message":"PhoneBatteryStatus","param":{"PhoneBatteryStatus":81,"isCharging":true}}"#
        #expect(CameraShare.message(Data(battery.utf8)) == .battery(level: 81, charging: true))
        let effects = #"{"type":"RESP","message":"CameraEffectList","param":{"cameraEffects":{"cameraType":"1","hdr":"0"}}}"#
        #expect(CameraShare.message(Data(effects.utf8)) == .effects(["cameraType": "1", "hdr": "0"]))
        #expect(CameraShare.message(Data("disconnectStreamingRTP".utf8)) == .disconnect)
        #expect(CameraShare.message(Data("hostCameraOpened".utf8)) == .cameraOpened)
        #expect(CameraShare.message(Data("unableToStreamRTP:Flip_Closed".utf8)) == .unable("Flip_Closed"))
        #expect(CameraShare.message(Data("hostDeviceOrientation:90".utf8)) == .orientation(90))
        #expect(CameraShare.message(Data("hostDeviceOrientation:x".utf8)) == nil)
    }

    @Test func streamCommands() throws {
        let info = #"{"TYPE":1,"PORT":40123,"ENABLE_OPTION":2,"CONFIGURE_OPTION":{"AC":"","AS":"","CH":"","VC":"H264","VR":"Q1920p"},"CODEC_OPTION":{"AE":"","VE":"c2.qti.avc.encoder"},"SECURE_OPTION":0}"#
        #expect(CameraShare.streamCommand(Data(info.utf8)) == .streamInfo(.init(port: 40123, videoCodec: "H264", videoResolution: "Q1920p", secure: 0)))
        #expect(CameraShare.streamCommand(Data(#"{"TYPE":1,"PORT":0}"#.utf8)) == nil)
        #expect(CameraShare.streamCommand(Data(#"{"TYPE":3,"SC":3000}"#.utf8)) == .serverStopped(3000))
        #expect(CameraShare.streamCommand(Data(#"{"TYPE":6}"#.utf8)) == .clientInfoRequest)
        let reply = try #require(try JSONSerialization.jsonObject(with: CameraShare.clientInfo()) as? [String: Any])
        #expect(reply["TYPE"] as? Int == 7 && reply["SECURE_STREAM_SUPPORT"] as? Int == 0 && reply["FEATURES"] != nil)
    }

    @Test func streamCommandsUseType10() throws {
        let key = Data(repeating: 7, count: 32), iv = Data(repeating: 9, count: 16)
        var channel = FeatureProtocol.Channel(key: key, iv: iv)
        let packet = try channel.seal(CameraShare.clientInfo(), type: FeatureProtocol.streamCommandType)
        #expect(packet.handler == 10 && packet.sequence == 0)
        #expect(try channel.open(packet) == CameraShare.clientInfo())
        #expect(try channel.seal(Data([1])).sequence == 1)
    }
}

@Suite struct RTSPTests {
    @Test func requestWire() {
        let url = RTSPRequest.base(host: "192.168.1.20", port: 40123)
        let setup = RTSPRequest(method: "SETUP", url: url + "trackID=1", cseq: 3, headers: [("Transport", "RTP/AVP;unicast;client_port=50000-50001")])
        #expect(String(decoding: setup.encoded, as: UTF8.self) ==
                "SETUP rtsp://192.168.1.20:40123/trackID=1 RTSP/1.0\r\nCSeq: 3\r\nUser-Agent: GalaxyConnect\r\nTransport: RTP/AVP;unicast;client_port=50000-50001\r\n\r\n")
    }

    @Test func phoneResponses() throws {
        // As the phone's RtspResponseMaker writes them.
        let sdp = "v=0\r\no=-  IN IP4 192.168.1.20\r\ns=Unnamed\r\ni=N/A\r\nc=IN IP4 192.168.1.30\r\nt=0 0\r\na=recvonly\r\nm=video 0 RTP/AVP 96\r\na=rtpmap:96 H264/90000\r\na=fmtp:96 packetization-mode=1;profile-level-id=640029;sprop-parameter-sets=Z2QAKaw=,aO48sA==;\r\na=control:trackID=1\r\n"
        let attributes = "Content-Base: 192.168.1.20:40123/\r\nContent-Type: application/sdp\r\n"
        var buffer = Data("RTSP/1.0 200 OK\r\nServer: MCF RTSP SERVER\r\nCseq: 2\r\nContent-Length: \(sdp.utf8.count)\r\nAttributes-Length: \(attributes.count)\r\n\(attributes)\r\n\(sdp)".utf8)
        let setup = "Transport: RTP/AVP/UDP;unicast;destination=192.168.1.30;client_port=50000-50001;server_port=41000-0;ssrc=1a2b;mode=play\r\nSession: abcdefghijklmno\r\nCache-Control: no-cache\r\n"
        buffer += Data("RTSP/1.0 200 OK\r\nServer: MCF RTSP SERVER\r\nCseq: 3\r\nContent-Length: 0\r\nAttributes-Length: \(setup.count)\r\n\(setup)\r\n".utf8)
        let describe = try #require(try RTSPResponse.take(from: &buffer))
        #expect(describe.status == 200 && describe.cseq == 2 && describe.body == sdp)
        let parsed = try #require(H264SDP(describe.body))
        #expect(parsed.payloadType == 96 && parsed.control == "trackID=1" && !parsed.secure)
        #expect(parsed.parameterSets == [Data([0x67, 0x64, 0x00, 0x29, 0xAC]), Data([0x68, 0xEE, 0x3C, 0xB0])])
        let second = try #require(try RTSPResponse.take(from: &buffer))
        #expect(second.cseq == 3 && second.session == "abcdefghijklmno")
        #expect(buffer.isEmpty)
        #expect(try RTSPResponse.take(from: &buffer) == nil)
    }

    @Test func partialAndBadResponses() throws {
        var partial = Data("RTSP/1.0 200 OK\r\nContent-Length: 10\r\n\r\nabc".utf8)
        #expect(try RTSPResponse.take(from: &partial) == nil)
        var bad = Data("HTTP/1.1 200 OK\r\n\r\n".utf8)
        #expect(throws: GalaxyError.self) { try RTSPResponse.take(from: &bad) }
    }
}

@Suite struct H264DepacketizerTests {
    func rtp(_ seq: UInt16, _ ts: UInt32, marker: Bool, _ payload: [UInt8]) -> RTPPacket {
        var b: [UInt8] = [0x80, (marker ? 0x80 : 0) | 96, UInt8(seq >> 8), UInt8(seq & 0xFF)]
        b += [UInt8(ts >> 24), UInt8(ts >> 16 & 0xFF), UInt8(ts >> 8 & 0xFF), UInt8(ts & 0xFF), 0, 0, 0, 1]
        return try! RTPPacket(packet: Data(b + payload))
    }

    @Test func rtpHeader() throws {
        // CSRC count 1, extension of one word, two bytes of padding.
        let raw: [UInt8] = [0xB1, 0xE0, 0x00, 0x05, 0, 0, 0, 9, 0, 0, 0, 1, 0, 0, 0, 2, 0xBE, 0xDE, 0, 1, 1, 2, 3, 4, 0x41, 0xAA, 0, 2]
        let packet = try RTPPacket(packet: Data(raw))
        #expect(packet.marker && packet.payloadType == 96 && packet.sequence == 5 && packet.timestamp == 9)
        #expect(packet.payload == Data([0x41, 0xAA]))
        #expect(throws: GalaxyError.self) { try RTPPacket(packet: Data([0x40] + [UInt8](repeating: 0, count: 11))) }
    }

    @Test func keyframeWithParameterSets() {
        var d = H264Depacketizer()
        // SPS and PPS in one single-NAL packet joined by a start code, marker set.
        #expect(d.push(rtp(1, 100, marker: true, [0x67, 0x64, 0x00, 0x29, 0, 0, 0, 1, 0x68, 0xEE]) ).isEmpty)
        // STAP-A with SPS + PPS, then the IDR in three FU-A fragments.
        #expect(d.push(rtp(2, 100, marker: false, [0x18, 0, 2, 0x67, 0x01, 0, 2, 0x68, 0x02])).isEmpty)
        #expect(d.push(rtp(3, 100, marker: false, [0x7C, 0x85, 0xA1])).isEmpty)
        #expect(d.push(rtp(4, 100, marker: false, [0x7C, 0x05, 0xA2])).isEmpty)
        let units = d.push(rtp(5, 100, marker: true, [0x7C, 0x45, 0xA3]))
        #expect(units.count == 1)
        let unit = units[0]
        #expect(unit.complete && unit.isKeyframe && unit.timestamp == 100)
        #expect(unit.nalUnits.last == Data([0x65, 0xA1, 0xA2, 0xA3]))
        #expect(d.sps == Data([0x67, 0x01]) && d.pps == Data([0x68, 0x02]))
        #expect(H264Depacketizer.avcc(unit.nalUnits) == Data([0, 0, 0, 4, 0x65, 0xA1, 0xA2, 0xA3]))
        // A P frame as a single NAL.
        let next = d.push(rtp(6, 3100, marker: true, [0x41, 0x9A]))
        #expect(next == [.init(timestamp: 3100, nalUnits: [Data([0x41, 0x9A])], complete: true)])
    }

    @Test func lossMarksUnitIncomplete() {
        var d = H264Depacketizer()
        _ = d.push(rtp(10, 0, marker: false, [0x7C, 0x81, 0x01]))
        // Sequence 11 lost; the end fragment arrives without its middle.
        let units = d.push(rtp(12, 0, marker: true, [0x7C, 0x41, 0x03]))
        #expect(units.isEmpty)
        let after = d.push(rtp(13, 3000, marker: true, [0x41, 0x01]))
        #expect(after.count == 1 && !after[0].complete)
        // Duplicates and late packets are ignored.
        #expect(d.push(rtp(13, 3000, marker: true, [0x41, 0x01])).isEmpty)
        #expect(d.push(rtp(9, 0, marker: true, [0x41, 0x01])).isEmpty)
        #expect(d.push(rtp(14, 6000, marker: true, [0x41, 0x02])).first?.complete == true)
    }

    @Test func timestampChangeClosesUnitWithoutMarker() {
        var d = H264Depacketizer()
        #expect(d.push(rtp(1, 0, marker: false, [0x41, 0x01])).isEmpty)
        #expect(d.push(rtp(2, 3000, marker: false, [0x41, 0x02])).first?.nalUnits == [Data([0x41, 0x01])])
    }
}

@Suite struct RTCPTests {
    @Test func lossCounterAndReport() {
        var counter = RTPLossCounter()
        for seq: UInt16 in [65530, 65531, 65532, 65535, 0, 1, 2] { counter.record(sequence: seq, ssrc: 0xABCD) }
        // 65533, 65534 missing across the wrap: 9 expected, 7 received.
        let first = counter.interval()
        #expect(first.cumulative == 2 && first.highest == 0x1_0002 && first.fraction == UInt8((2 << 8) / 9))
        for seq: UInt16 in 3...12 { counter.record(sequence: seq, ssrc: 0xABCD) }
        #expect(counter.interval().fraction == 0)
        let report = RTCPReport.receiver(ssrc: 1, source: 0xABCD, fraction: 56, cumulative: 2, highest: 0x1_0002)
        // What the phone's ReceiverReportParser reads: PT 201, source SSRC at 8, fraction at 12, 32 bytes.
        #expect(report.count == 32 && report[1] == 201 && report[12] == 56)
        #expect(Array(report[8..<12]) == [0, 0, 0xAB, 0xCD])
    }

    @Test func setupServerPorts() throws {
        var buffer = Data("RTSP/1.0 200 OK\r\nCseq: 3\r\nContent-Length: 0\r\nTransport: RTP/AVP/UDP;unicast;destination=192.168.1.30;client_port=50000-50001;server_port=41000-41002;ssrc=1a2b;mode=play\r\n\r\n".utf8)
        let response = try #require(try RTSPResponse.take(from: &buffer))
        #expect(response.serverPorts?.rtp == 41000 && response.serverPorts?.rtcp == 41002)
    }
}
