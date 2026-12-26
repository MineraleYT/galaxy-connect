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
        #expect(CameraShare.streamCommand(Data(info.utf8)) == .streamInfo(.init(port: 40123, secure: 0)))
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
        let setup = RTSPMessage.request("SETUP", "rtsp://192.168.1.20:40123/trackID=1", cseq: 3, headers: [("Transport", "RTP/AVP;unicast;client_port=50000-50001")])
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
        #expect(describe.status == 200 && describe.headers["cseq"] == "2" && describe.body == sdp)
        let parsed = try #require(H264SDP(describe.body))
        #expect(parsed.payloadType == 96 && !parsed.secure)
        #expect(parsed.parameterSets == [Data([0x67, 0x64, 0x00, 0x29, 0xAC]), Data([0x68, 0xEE, 0x3C, 0xB0])])
        let second = try #require(try RTSPResponse.take(from: &buffer))
        #expect(second.headers["cseq"] == "3" && second.session == "abcdefghijklmno")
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

    @Test func avccLengths() {
        // Parameter sets and delimiters are left out; the longer unit is 0x010203 bytes.
        let long = Data([0x41]) + Data(repeating: 0xEE, count: 0x01_0202)
        let sample = H264Depacketizer.avcc([Data([0x67, 1]), Data([0x68, 2]), Data([0x09, 3]), Data([0x65, 4]), long])
        #expect(sample.prefix(10) == Data([0, 0, 0, 2, 0x65, 4, 0, 1, 2, 3]))
        #expect(sample.dropFirst(10) == long)
    }

    @Test func lossMarksUnitIncomplete() {
        var d = H264Depacketizer()
        _ = d.push(rtp(10, 0, marker: false, [0x7C, 0x81, 0x01]))
        // Sequence 11 lost; the end fragment arrives without its middle.
        let units = d.push(rtp(12, 0, marker: true, [0x7C, 0x41, 0x03]))
        #expect(units.isEmpty)
        // The frame at 0 never came out whole: the next one is intact but follows a loss.
        let after = d.push(rtp(13, 3000, marker: true, [0x41, 0x81]))
        #expect(after.count == 1 && after[0].complete && after[0].afterLoss)
        // Duplicates and late packets are ignored.
        #expect(d.push(rtp(13, 3000, marker: true, [0x41, 0x01])).isEmpty)
        #expect(d.push(rtp(9, 0, marker: true, [0x41, 0x01])).isEmpty)
        let clean = d.push(rtp(14, 6000, marker: true, [0x41, 0x82])).first
        #expect(clean?.complete == true && clean?.afterLoss == false)
    }

    @Test func lostFrameHeadMarksNextUnitIncomplete() {
        var d = H264Depacketizer()
        #expect(d.push(rtp(1, 0, marker: true, [0x65, 0x88])).first?.complete == true)
        // Sequence 2 (first slice of the frame at 3000) lost; its second slice
        // (first_mb_in_slice != 0, leading bit 0) arrives.
        let units = d.push(rtp(3, 3000, marker: true, [0x41, 0x40]))
        #expect(units.count == 1 && !units[0].complete && units[0].afterLoss)
        #expect(d.lastDamage == "frame head lost")
    }

    @Test func lostMarkerAttributedToPendingFrame() {
        var d = H264Depacketizer()
        // Two-slice frame at 0: second slice (with the marker) lost.
        #expect(d.push(rtp(1, 0, marker: false, [0x41, 0x80])).isEmpty)
        let units = d.push(rtp(3, 3000, marker: true, [0x41, 0x80]))
        #expect(units.count == 2)
        #expect(!units[0].complete && units[0].timestamp == 0)
        #expect(units[1].complete && units[1].afterLoss && units[1].timestamp == 3000)
    }

    @Test func joiningMidFrame() {
        var d = H264Depacketizer()
        #expect(d.push(rtp(50, 0, marker: true, [0x41, 0x40])).first?.complete == false)
        #expect(d.push(rtp(51, 3000, marker: true, [0x41, 0x80])).first?.complete == true)
    }

    @Test func frameStartDetection() {
        #expect(H264Depacketizer.beginsAccessUnit(Data([0x41, 0x9A])))                 // first slice
        #expect(!H264Depacketizer.beginsAccessUnit(Data([0x41, 0x1A])))                // later slice
        #expect(H264Depacketizer.beginsAccessUnit(Data([0x67, 0x64, 0, 0, 0, 1, 0x68])))  // SPS + PPS
        #expect(H264Depacketizer.beginsAccessUnit(Data([0x18, 0, 2, 0x67, 0x01])))     // STAP-A with SPS
        #expect(H264Depacketizer.beginsAccessUnit(Data([0x7C, 0x85, 0x88])))           // FU-A start, IDR first slice
        #expect(!H264Depacketizer.beginsAccessUnit(Data([0x7C, 0x05, 0x88])))          // FU-A middle
        #expect(!H264Depacketizer.beginsAccessUnit(Data([0x7C, 0x81, 0x08])))          // FU-A start, later slice
    }

    @Test func referenceFrames() {
        #expect(H264Depacketizer.AccessUnit(timestamp: 0, nalUnits: [Data([0x41, 0x80])], complete: true).isReference)
        #expect(!H264Depacketizer.AccessUnit(timestamp: 0, nalUnits: [Data([0x01, 0x80])], complete: true).isReference)
        #expect(!H264Depacketizer.AccessUnit(timestamp: 0, nalUnits: [Data([0x06, 0x05])], complete: false).hasSlice)
    }

    @Test func timestampChangeClosesUnitWithoutMarker() {
        var d = H264Depacketizer()
        #expect(d.push(rtp(1, 0, marker: false, [0x41, 0x01])).isEmpty)
        #expect(d.push(rtp(2, 3000, marker: false, [0x41, 0x02])).first?.nalUnits == [Data([0x41, 0x01])])
    }

    @Test func endlessFragmentStaysBounded() {
        var d = H264Depacketizer(maxUnitBytes: 1000)
        // One FU-A start, then continuations that never end, same timestamp, no marker.
        #expect(d.push(rtp(1, 0, marker: false, [0x7C, 0x85] + [UInt8](repeating: 0xAA, count: 100))).isEmpty)
        var dropped = false
        for seq in UInt16(2)..<5000 {
            #expect(d.push(rtp(seq, 0, marker: false, [0x7C, 0x05] + [UInt8](repeating: 0xAA, count: 100))).isEmpty)
            #expect(d.pendingBytes <= 1000)
            dropped = dropped || d.lastDamage?.hasPrefix("unit over") == true
        }
        #expect(dropped)
        // The next frame comes out whole, flagged so the decoder waits for a keyframe.
        let next = d.push(rtp(5000, 3000, marker: true, [0x41, 0x81]))
        #expect(next.count == 1 && next[0].complete && next[0].afterLoss)
        #expect(d.pendingBytes == 0)
    }

    @Test func oversizeFragmentIsDropped() {
        var d = H264Depacketizer(maxUnitBytes: 1000)
        #expect(d.push(rtp(1, 0, marker: false, [0x7C, 0x85] + [UInt8](repeating: 0xAA, count: 600))).isEmpty)
        // The end fragment would take the NAL past the cap: nothing is emitted for this frame.
        #expect(d.push(rtp(2, 0, marker: true, [0x7C, 0x45] + [UInt8](repeating: 0xAA, count: 600))).isEmpty)
        #expect(d.pendingBytes == 0)
        let next = d.push(rtp(3, 3000, marker: true, [0x65, 0x88]))
        #expect(next.count == 1 && next[0].complete && next[0].afterLoss && next[0].isKeyframe)
    }

    @Test func fragmentAtTheCapIsKept() {
        var d = H264Depacketizer(maxUnitBytes: 1000)
        #expect(d.push(rtp(1, 0, marker: false, [0x7C, 0x85] + [UInt8](repeating: 0xAA, count: 500))).isEmpty)
        let units = d.push(rtp(2, 0, marker: true, [0x7C, 0x45] + [UInt8](repeating: 0xAA, count: 499)))
        #expect(units.count == 1 && units[0].complete && units[0].nalUnits.first?.count == 1000)
    }

    @Test func tooManyNALUnitsAreDropped() {
        var d = H264Depacketizer(maxNALUnits: 8)
        // Small single-NAL packets that never close the frame.
        for seq in UInt16(1)...100 {
            #expect(d.push(rtp(seq, 0, marker: false, [0x41, seq == 1 ? 0x80 : 0x00])).isEmpty)
        }
        #expect(d.lastDamage?.hasPrefix("unit over") == true)
        #expect(d.pendingBytes <= 8 * 2)
    }
}

@Suite struct H264DecodeGateTests {
    typealias Unit = H264Depacketizer.AccessUnit
    let idr = Unit(timestamp: 0, nalUnits: [Data([0x65, 0x88])], complete: true)
    let p = Unit(timestamp: 0, nalUnits: [Data([0x41, 0x88])], complete: true)
    let brokenP = Unit(timestamp: 0, nalUnits: [Data([0x41, 0x88])], complete: false)
    let brokenB = Unit(timestamp: 0, nalUnits: [Data([0x01, 0x88])], complete: false)
    let pAfterLoss = Unit(timestamp: 0, nalUnits: [Data([0x41, 0x88])], complete: true, afterLoss: true)

    @Test func waitsForFirstKeyframe() {
        var gate = H264DecodeGate()
        #expect(gate.admit(p) == .wait)
        #expect(gate.admit(Unit(timestamp: 0, nalUnits: [Data([0x65, 0x88])], complete: false)) == .wait)
        #expect(gate.admit(idr) == .decode)
        #expect(gate.admit(p) == .decode)
    }

    @Test func lostReferenceHoldsUntilKeyframe() {
        var gate = H264DecodeGate()
        _ = gate.admit(idr)
        #expect(gate.admit(brokenP) == .freeze)
        #expect(gate.admit(p) == .wait)   // would smear: it predicts from the lost frame
        #expect(gate.admit(idr) == .decode)
        #expect(gate.admit(p) == .decode)
        #expect(gate.admit(pAfterLoss) == .freeze)
        #expect(gate.admit(p) == .wait)
    }

    @Test func nonReferenceLossIsHarmless() {
        var gate = H264DecodeGate()
        _ = gate.admit(idr)
        #expect(gate.admit(brokenB) == .drop)
        #expect(gate.admit(p) == .decode)
        // Something unknown was lost before it: it may have been a reference.
        #expect(gate.admit(Unit(timestamp: 0, nalUnits: [Data([0x01, 0x88])], complete: false, afterLoss: true)) == .freeze)
    }

    @Test func intactKeyframeAfterLossRecovers() {
        var gate = H264DecodeGate()
        _ = gate.admit(idr)
        #expect(gate.admit(Unit(timestamp: 0, nalUnits: [Data([0x65, 0x88])], complete: true, afterLoss: true)) == .decode)
        gate.referenceLost()
        #expect(gate.admit(p) == .wait)
    }
}

@Suite struct RTPReorderTests {
    func packet(_ seq: UInt16, ssrc: UInt32 = 1) -> RTPPacket { RTPPacket(payloadType: 96, sequence: seq, timestamp: 0, ssrc: ssrc, payload: Data([UInt8(seq & 0xFF)])) }
    func seqs(_ packets: [RTPPacket]) -> [UInt16] { packets.map(\.sequence) }

    @Test func inOrderPassesStraightThrough() {
        var buffer = RTPReorderBuffer()
        for seq: UInt16 in 10...14 { #expect(seqs(buffer.push(packet(seq), now: 0)) == [seq]) }
        #expect(buffer.reordered == 0)
    }

    @Test func swappedPacketsAreRestored() {
        var buffer = RTPReorderBuffer()
        #expect(seqs(buffer.push(packet(1), now: 0)) == [1])
        #expect(seqs(buffer.push(packet(3), now: 0.001)).isEmpty)
        #expect(seqs(buffer.push(packet(4), now: 0.002)).isEmpty)
        #expect(seqs(buffer.push(packet(2), now: 0.003)) == [2, 3, 4])
        #expect(buffer.reordered == 1 && buffer.heldCount == 0)
    }

    @Test func lossIsSkippedAfterDelay() {
        var buffer = RTPReorderBuffer(maxDelay: 0.03)
        _ = buffer.push(packet(1), now: 0)
        #expect(seqs(buffer.push(packet(3), now: 0.01)).isEmpty)
        #expect(seqs(buffer.push(packet(4), now: 0.02)).isEmpty)
        #expect(seqs(buffer.push(packet(5), now: 0.045)) == [3, 4, 5])
        // Sequence 2 shows up after we gave up on it.
        #expect(buffer.push(packet(2), now: 0.05).isEmpty)
        #expect(buffer.tooLate == 1)
        #expect(seqs(buffer.push(packet(6), now: 0.06)) == [6])
    }

    @Test func capacityForcesRelease() {
        var buffer = RTPReorderBuffer(maxDelay: 10, maxHeld: 3)
        _ = buffer.push(packet(1), now: 0)
        for seq: UInt16 in 3...5 { #expect(buffer.push(packet(seq), now: 0).isEmpty) }
        #expect(seqs(buffer.push(packet(6), now: 0)) == [3, 4, 5, 6])
    }

    @Test func wrapsAroundAndRestarts() {
        var buffer = RTPReorderBuffer()
        _ = buffer.push(packet(65534), now: 0)
        #expect(seqs(buffer.push(packet(0), now: 0)).isEmpty)
        #expect(seqs(buffer.push(packet(65535), now: 0)) == [65535, 0])
        // A jump far ahead (sender restarted) is taken at once.
        #expect(seqs(buffer.push(packet(30000), now: 0)) == [30000])
        #expect(seqs(buffer.push(packet(30001), now: 0)) == [30001])
    }

    @Test func restartWithLowerSequenceIsTakenAtOnce() {
        var buffer = RTPReorderBuffer()
        for seq: UInt16 in 40000...40004 { #expect(seqs(buffer.push(packet(seq), now: 0)) == [seq]) }
        // A packet only a few numbers late is still dropped.
        #expect(buffer.push(packet(40001), now: 0).isEmpty)
        #expect(buffer.tooLate == 1)
        // The sender restarted on the same ports with a lower sequence (less
        // than half the range behind, so it does not wrap into a jump ahead).
        #expect(seqs(buffer.push(packet(20000), now: 0)) == [20000])
        #expect(seqs(buffer.push(packet(20001), now: 0)) == [20001])
        #expect(seqs(buffer.push(packet(20002), now: 0)) == [20002])
        #expect(buffer.push(packet(19999), now: 0).isEmpty)
        #expect(buffer.tooLate == 2)
    }

    @Test func newSSRCStartsOver() {
        var buffer = RTPReorderBuffer()
        for seq: UInt16 in 500...504 { _ = buffer.push(packet(seq), now: 0) }
        // A new source whose sequence lands just behind the old one.
        #expect(seqs(buffer.push(packet(490, ssrc: 2), now: 0)) == [490])
        #expect(seqs(buffer.push(packet(491, ssrc: 2), now: 0)) == [491])
        #expect(buffer.tooLate == 0)
    }
}

@Suite struct RTCPTests {
    @Test func keyframeRequests() {
        let pli = RTCPReport.pictureLossIndication(ssrc: 0x01020304, source: 0xABCD)
        #expect(pli == Data([0x81, 206, 0, 2, 1, 2, 3, 4, 0, 0, 0xAB, 0xCD]))
        let fir = RTCPReport.fullIntraRequest(ssrc: 0x01020304, source: 0xABCD, sequence: 7)
        #expect(fir == Data([0x84, 206, 0, 4, 1, 2, 3, 4, 0, 0, 0, 0, 0, 0, 0xAB, 0xCD, 7, 0, 0, 0]))
        // Length field: 32-bit words minus one.
        #expect(Int(pli[3]) == pli.count / 4 - 1 && Int(fir[3]) == fir.count / 4 - 1)
    }

    @Test func lossCounterAndReport() {
        var counter = RTPLossCounter()
        #expect(counter.interval() == (0, 0, 0))  // nothing received yet
        for seq: UInt16 in [65530, 65531, 65532, 65535, 0, 1, 2] { counter.record(sequence: seq, ssrc: 0xABCD) }
        // 65533, 65534 missing across the wrap: 9 expected, 7 received.
        let first = counter.interval()
        #expect(first.cumulative == 2 && first.highest == 0x1_0002 && first.fraction == UInt8((2 << 8) / 9))
        for seq: UInt16 in 3...12 { counter.record(sequence: seq, ssrc: 0xABCD) }
        #expect(counter.interval().fraction == 0)
        let report = RTCPReport.receiver(ssrc: 1, source: 0xABCD, fraction: 56, cumulative: 2, highest: 0x1_0002)
        // What the phone's ReceiverReportParser reads: PT 201, source SSRC at 8, fraction at 12, 32 bytes.
        let zeros = [UInt8](repeating: 0, count: 12)
        #expect([UInt8](report) == [0x81, 201, 0, 7, 0, 0, 0, 1, 0, 0, 0xAB, 0xCD, 56, 0, 0, 2, 0, 1, 0, 2] + zeros)
        // More packets than expected: the 24-bit count is negative and leaves the fraction alone.
        let negative = RTCPReport.receiver(ssrc: 1, source: 0xABCD, fraction: 0, cumulative: -2, highest: 0x1_0002)
        #expect(Array(negative[12..<16]) == [0, 0xFF, 0xFF, 0xFE])
    }

    @Test func lossCounterStartsOverOnANewSource() {
        var counter = RTPLossCounter()
        // 0 is a valid SSRC: it must count as a source like any other.
        for (ssrc, first) in [(UInt32(0), UInt16(65535)), (7, 100)] {
            counter.record(sequence: first, ssrc: ssrc)
            counter.record(sequence: first &+ 2, ssrc: ssrc)
            #expect(counter.sourceSSRC == ssrc)
            #expect(counter.interval() == (UInt8((1 << 8) / 3), 1, UInt32(first) + 2))
        }
    }

    @Test func setupServerPorts() throws {
        var buffer = Data("RTSP/1.0 200 OK\r\nCseq: 3\r\nContent-Length: 0\r\nTransport: RTP/AVP/UDP;unicast;destination=192.168.1.30;client_port=50000-50001;server_port=41000-41002;ssrc=1a2b;mode=play\r\n\r\n".utf8)
        let response = try #require(try RTSPResponse.take(from: &buffer))
        #expect(response.serverPorts?.rtp == 41000 && response.serverPorts?.rtcp == 41002)
    }
}
