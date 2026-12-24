import Foundation

// Miracast (Wi-Fi Display) source, as used by Samsung Second screen.
//
// Over USB the tablet runs an MS-MICE server on its 127.0.0.1:7250. The PC
// sends SOURCE_READY with its RTSP port, the tablet connects back to that
// port and the usual WFD RTSP exchange (M1...M7) follows. Video is H.264 or
// HEVC in MPEG-TS over RTP/UDP to the port the tablet names (19000).

/// MS-MICE control messages (Miracast over Infrastructure).
public enum MICE {
    /// `[size:2][version 1][command 1 = SOURCE_READY]` + TLVs: friendly name
    /// (type 0, UTF-16LE), RTSP port (type 2), source id (type 3, 16 bytes).
    public static func sourceReady(name: String, rtspPort: UInt16, sourceID: UUID = UUID()) -> Data {
        let friendly = Data(name.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
        var body = Data([1, 1])
        body += tlv(0, friendly)
        body += tlv(2, Data([UInt8(rtspPort >> 8), UInt8(rtspPort & 0xFF)]))
        body += tlv(3, withUnsafeBytes(of: sourceID.uuid) { Data($0) })
        let size = UInt16(body.count + 2)
        return Data([UInt8(size >> 8), UInt8(size & 0xFF)]) + body
    }

    /// STOP_PROJECTION (command 2).
    public static func stopProjection(sourceID: UUID) -> Data {
        var body = Data([1, 2])
        body += tlv(3, withUnsafeBytes(of: sourceID.uuid) { Data($0) })
        let size = UInt16(body.count + 2)
        return Data([UInt8(size >> 8), UInt8(size & 0xFF)]) + body
    }

    static func tlv(_ type: UInt8, _ value: Data) -> Data {
        Data([type, UInt8(value.count >> 8), UInt8(value.count & 0xFF)]) + value
    }
}

/// One RTSP message (request or response).
public struct RTSPMessage: Equatable, Sendable {
    public var startLine: String
    public var headers: [(String, String)]
    public var body: String

    public static func == (a: RTSPMessage, b: RTSPMessage) -> Bool {
        a.startLine == b.startLine && a.body == b.body && a.headers.map { "\($0.0):\($0.1)" } == b.headers.map { "\($0.0):\($0.1)" }
    }

    public init(startLine: String, headers: [(String, String)] = [], body: String = "") {
        self.startLine = startLine
        self.headers = headers
        self.body = body
    }

    public func header(_ name: String) -> String? {
        headers.first { $0.0.caseInsensitiveCompare(name) == .orderedSame }?.1
    }

    public var isResponse: Bool { startLine.hasPrefix("RTSP/") }
    public var method: String { String(startLine.split(separator: " ").first ?? "") }
    public var cseq: Int { Int(header("CSeq") ?? "") ?? -1 }

    /// "key: value" lines of a text/parameters body.
    public var parameters: [String: String] {
        var out: [String: String] = [:]
        for line in body.components(separatedBy: "\r\n") where !line.isEmpty {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard let key = parts.first else { continue } // a bare ":" splits into nothing
            out[String(key).trimmingCharacters(in: .whitespaces)] =
                parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
        }
        return out
    }

    public var encoded: Data {
        var text = startLine + "\r\n"
        for (name, value) in headers { text += "\(name): \(value)\r\n" }
        if !body.isEmpty { text += "Content-Length: \(body.utf8.count)\r\n" }
        return Data((text + "\r\n" + body).utf8)
    }

    /// Splits complete messages off the front of `buffer`.
    public static func parse(_ buffer: inout Data) throws -> [RTSPMessage] {
        var out: [RTSPMessage] = []
        let separator = Data("\r\n\r\n".utf8)
        while let range = buffer.range(of: separator) {
            let head = String(decoding: buffer[buffer.startIndex..<range.lowerBound], as: UTF8.self)
            var lines = head.components(separatedBy: "\r\n")
            let start = lines.removeFirst()
            var headers: [(String, String)] = []
            for line in lines {
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2 else { continue }
                headers.append((String(parts[0]).trimmingCharacters(in: .whitespaces), String(parts[1]).trimmingCharacters(in: .whitespaces)))
            }
            let length = Int(headers.first { $0.0.caseInsensitiveCompare("Content-Length") == .orderedSame }?.1 ?? "0") ?? 0
            guard length >= 0, length < 65_536 else { throw GalaxyError.malformed("Invalid RTSP length.") }
            let bodyStart = range.upperBound
            guard buffer.endIndex - bodyStart >= length else { break }
            let body = String(decoding: buffer[bodyStart..<(bodyStart + length)], as: UTF8.self)
            buffer = Data(buffer[(bodyStart + length)...])
            out.append(RTSPMessage(startLine: start, headers: headers, body: body))
        }
        guard buffer.count < 65_536 else { throw GalaxyError.malformed("RTSP message too large.") }
        return out
    }
}

/// Video codecs a Samsung sink decodes. Its decoder path has no frame rate limit of its own:
/// the 60 in its format table is only a label.
public enum WFDVideoCodec: Equatable, Sendable {
    case h264, hevc

    /// MPEG-TS stream type in the PMT.
    var streamType: UInt8 { self == .h264 ? 0x1B : 0x24 }
}

/// The source side of a WFD RTSP session, as a pure state machine.
public struct WFDSource: Sendable {
    public enum Output: Equatable, Sendable {
        case send(Data)
        /// The sink is ready: send RTP/UDP to its `rtpPort`.
        case play(rtpPort: Int)
        /// The sink lost frames and wants a key frame.
        case keyFrameRequested
        case teardown
    }

    /// `wfd_video_formats` value we select. Default: H.264 Constrained High,
    /// level 4.2, CEA 1920x1080p60.
    public var videoFormat = "00 00 02 10 00000100 00000000 00000000 00 0000 0000 00 none none"
    /// `wfd_audio_codecs` for M4. We never send audio; "none" lets a sink
    /// skip audio/video sync.
    public var audioCodecs = "AAC 00000001 00"
    /// Send HEVC when the sink lists it (Wi-Fi Display R2). `codec` tells what was agreed.
    public var preferHEVC = false
    /// Resolution of the stream when HEVC is used. Samsung sinks take any size
    /// (`wfd_sec_sink_resolution`), not only the ones in the Wi-Fi Display tables.
    public var hevcSize: (width: Int, height: Int) = (1920, 1080)
    public private(set) var codec = WFDVideoCodec.h264
    /// Extra "key: value" lines for M4 (e.g. `wfd2_video_formats`).
    public var extraParameters: [String] = []
    /// TCP port on which we accept the sink's input (UIBC): touches come back to us.
    public var uibcPort: Int?
    /// Samsung sinks (libremotedisplay_wfd) answer these in M3; unknown ones are ignored.
    public var samsungQueries = ["wfd_sec_low_latency_mode", "wfd_sec_framerate", "wfd_sec_sink_resolution",
                                 "wfd_sec_max_pes_size", "wfd2_sec_version", "wfd_idr_request_capability"]
    public private(set) var sinkParameters: [String: String] = [:]
    public private(set) var rtpPort = 19000
    public let session = String(format: "%08X", UInt32.random(in: 0x1000_0000...0xFFFF_FFFE))

    private var buffer = Data()
    private var nextCSeq = 1
    private var pending: [Int: String] = [:]
    private static let presentationURL = "rtsp://127.0.0.1/wfd1.0/streamid=0"

    public init() {}

    /// M1: the source speaks first once the sink connects.
    public mutating func start() -> [Output] {
        [request("OPTIONS", url: "*", headers: [("Require", "org.wfa.wfd1.0")], tag: "M1")]
    }

    /// M16 keep-alive (the sink drops the session after its timeout, 30 s).
    public mutating func keepAlive() -> [Output] {
        [request("GET_PARAMETER", url: "rtsp://localhost/wfd1.0", tag: "M16")]
    }

    /// Asks the sink to tear the session down (M5 with TEARDOWN).
    public mutating func stop() -> [Output] {
        [request("SET_PARAMETER", url: "rtsp://localhost/wfd1.0", body: "wfd_trigger_method: TEARDOWN\r\n", tag: "M5-TEARDOWN")]
    }

    public mutating func receive(_ data: Data) throws -> [Output] {
        buffer += data
        var out: [Output] = []
        for message in try RTSPMessage.parse(&buffer) {
            out += message.isResponse ? handleResponse(message) : handleRequest(message)
        }
        return out
    }

    // MARK: Private

    private mutating func handleResponse(_ message: RTSPMessage) -> [Output] {
        guard let tag = pending.removeValue(forKey: message.cseq) else { return [] }
        switch tag {
        case "M3":
            sinkParameters = message.parameters
            if let ports = sinkParameters["wfd_client_rtp_ports"],
               let port = ports.split(separator: " ").dropFirst().first.flatMap({ UInt16($0) }), port > 0 {
                rtpPort = Int(port)
            }
            codec = preferHEVC && Self.listsHEVC(sinkParameters["wfd2_video_formats"]) ? .hevc : .h264
            // R2 format: native, then codec 02 (H.265), Main profile, level 5.1, one resolution
            // (VESA 2560x1600p60, a placeholder for the size below).
            let hevcFormat = codec == .hevc
                ? "wfd2_video_formats: 00 02 01 0010 000000000000 000200000000 000000000000 00 0000 0000 00 00\r\n"
                    + "wfd_sec_sink_resolution: \(hevcSize.width)x\(hevcSize.height)\r\n" : ""
            let extra = codec == .hevc ? extraParameters.filter { !$0.hasPrefix("wfd2_video_formats") } : extraParameters
            let body = "wfd_video_formats: \(videoFormat)\r\n" + hevcFormat
                + "wfd_audio_codecs: \(audioCodecs)\r\n"
                + "wfd_presentation_URL: \(Self.presentationURL) none\r\n"
                + "wfd_client_rtp_ports: RTP/AVP/UDP;unicast \(rtpPort) 0 mode=play\r\n"
                + (uibcPort.map { "wfd_uibc_capability: input_category_list=GENERIC;generic_cap_list=SingleTouch, MultiTouch, Mouse;hidc_cap_list=none;port=\($0)\r\nwfd_uibc_setting: enable\r\n" } ?? "")
                // Turns on a Samsung sink's low latency mode when it offers one.
                + (sinkParameters["wfd_sec_low_latency_mode"].map { $0 != "none" } ?? false ? "wfd_sec_low_latency_mode: on\r\n" : "")
                + extra.map { $0 + "\r\n" }.joined()
            return [request("SET_PARAMETER", url: "rtsp://localhost/wfd1.0", body: body, tag: "M4")]
        case "M4":
            return [request("SET_PARAMETER", url: "rtsp://localhost/wfd1.0", body: "wfd_trigger_method: SETUP\r\n", tag: "M5")]
        default:
            return []
        }
    }

    /// Whether an R2 format list (`native codec profile level ... , codec profile ... ntsc`) has an H.265 entry.
    static func listsHEVC(_ formats: String?) -> Bool {
        guard let formats, formats != "none" else { return false }
        return formats.split(separator: ",").enumerated().contains { index, entry in
            let fields = entry.split(separator: " ")
            // The first entry starts with the native resolution.
            let codec = index == 0 ? fields.dropFirst().first : fields.first
            return codec.flatMap { UInt8($0, radix: 16) } == 2
        }
    }

    private mutating func handleRequest(_ message: RTSPMessage) -> [Output] {
        let cseq = message.header("CSeq") ?? "0"
        switch message.method {
        case "OPTIONS":
            // M2. Then ask for the sink's capabilities (M3).
            let body = (["wfd_video_formats", "wfd2_video_formats", "wfd_audio_codecs", "wfd_client_rtp_ports"] + samsungQueries).map { $0 + "\r\n" }.joined()
            return [reply(cseq, [("Public", "org.wfa.wfd1.0, SETUP, TEARDOWN, PLAY, PAUSE, GET_PARAMETER, SET_PARAMETER")]),
                    request("GET_PARAMETER", url: "rtsp://localhost/wfd1.0", body: body, tag: "M3")]
        case "SETUP":
            let transport = message.header("Transport") ?? "RTP/AVP/UDP;unicast;client_port=\(rtpPort)"
            if let range = transport.range(of: "client_port="),
               let port = UInt16(transport[range.upperBound...].prefix { $0.isNumber }), port > 0 {
                rtpPort = Int(port)
            }
            return [reply(cseq, [("Session", "\(session);timeout=30"), ("Transport", "\(transport);server_port=\(rtpPort)-\(rtpPort + 1)")])]
        case "PLAY":
            return [reply(cseq, [("Session", session), ("Range", "npt=now-")]), .play(rtpPort: rtpPort)]
        case "TEARDOWN":
            return [reply(cseq, []), .teardown]
        case "SET_PARAMETER":
            let parameters = message.parameters
            var out = [reply(cseq, [])]
            if parameters["wfd_idr_request"] != nil { out.append(.keyFrameRequested) }
            if parameters["wfd_trigger_method"]?.uppercased() == "TEARDOWN" { out.append(.teardown) }
            return out
        default:
            return [reply(cseq, [])]
        }
    }

    private func reply(_ cseq: String, _ headers: [(String, String)]) -> Output {
        .send(RTSPMessage(startLine: "RTSP/1.0 200 OK", headers: [("CSeq", cseq)] + headers).encoded)
    }

    private mutating func request(_ method: String, url: String, headers: [(String, String)] = [], body: String = "", tag: String) -> Output {
        let cseq = nextCSeq
        nextCSeq += 1
        pending[cseq] = tag
        var all = [("CSeq", String(cseq))] + headers
        if !body.isEmpty { all.append(("Content-Type", "text/parameters")) }
        return .send(RTSPMessage(startLine: "\(method) \(url) RTSP/1.0", headers: all, body: body).encoded)
    }
}

/// Stream times that make a Samsung sink show frames evenly.
///
/// The sink shows a frame at `arrival of its reference frame + (PTS - PTS of that frame)`. The
/// reference is the first frame of the stream, a big key frame that arrives late by a random
/// amount, unless a later PTS goes back to the start (below 100 ms): the sink then takes that
/// frame as its new reference. So once the stream runs steadily we do that on purpose. From then
/// on we know the sink's clock, and schedule each frame a constant time after its capture, just
/// long enough to absorb the jitter of encoding and USB.
public struct SinkPacing: Sendable {
    /// What the sink needs between a frame's arrival and the refresh that shows it (seconds).
    public var lead: Double
    /// When the reference frame arrived, on our clock.
    private var reference: Double?
    private var settled = false
    /// From a frame's capture to the time it is scheduled for.
    public private(set) var delay = 0.0
    private var last = 0.0
    /// Capture to decoded, for the latest frames.
    private var recent: [Double] = []
    private var recentBytes: [Int] = []
    private var next = 0
    /// When everything sent so far will have arrived: a frame queues behind the one before it.
    private var lineFree = 0.0
    /// Since when a clearly shorter delay would do.
    private var tooLongSince: Double?

    static let window = 120
    /// The cable and the decoder take longer the bigger a frame is (bytes per second).
    static let throughput = 12_000_000.0
    static let decodeThroughput = 12_000_000.0
    static let maxJitter = 0.010
    /// The first second is not typical: wait before taking a new reference.
    static let settleTime = 2.0
    /// The two clocks drift apart by a few ms per minute: renew the reference this often...
    static let renewAfter = 60.0
    /// ...or sooner when the screen is still, where nobody can see it.
    static let renewWhenStillAfter = 10.0
    static let shortenAfter = 10.0

    public init(lead: Double) { self.lead = lead }

    /// PTS (90 kHz) of the frame captured at `captured` that leaves at `sent`.
    /// `isRepeat`: the last frame again, because the screen is still.
    public mutating func timestamp(captured: Double, sent: Double, bytes: Int, isRepeat: Bool) -> UInt64 {
        let queued = lineFree > sent
        let arrival = max(sent, lineFree) + Double(bytes) / Self.throughput
        lineFree = arrival
        let ready = arrival + Double(bytes) / Self.decodeThroughput - captured
        if !isRepeat {
            if recent.count < Self.window {
                recent.append(ready)
                recentBytes.append(bytes)
            } else {
                recent[next] = ready
                recentBytes[next] = bytes
            }
            next = (next + 1) % Self.window
        }
        guard let reference else { return restart(at: arrival) }
        let age = arrival - reference
        let due = settled ? age > (isRepeat ? Self.renewWhenStillAfter : Self.renewAfter) : age > Self.settleTime
        // An error in the reference moves every later frame, so take a frame that arrives at a
        // predictable time: with nothing ahead of it, and small. While the whole screen moves
        // none is tiny, so among the smaller ones.
        if due, !queued, bytes <= max(16_384, smallFrame) {
            if !settled {
                // The first frames take up to half a second, through a cold encoder.
                recent = [ready]
                recentBytes = [bytes]
                next = 1
            }
            settled = true
            return restart(at: arrival)
        }
        if next % 30 == 0, !isRepeat { adjustDelay(now: arrival) }
        last = max(captured + delay - reference, last + 0.001)
        return UInt64(last * 90_000)
    }

    private var smallFrame: Int {
        recentBytes.isEmpty ? 0 : recentBytes.sorted()[recentBytes.count / 5]
    }

    /// Enough for nearly every recent frame, but not for rare huge ones: they would make
    /// everything lag to save one refresh.
    private var needed: Double {
        guard !recent.isEmpty else { return lead }
        let sorted = recent.sorted()
        return min(sorted[(sorted.count - 1) * 98 / 100], sorted[sorted.count / 2] + Self.maxJitter) + lead
    }

    /// Longer at once when frames start to arrive late, shorter only after a while:
    /// each change costs a refresh.
    private mutating func adjustDelay(now: Double) {
        let needed = needed
        if needed > delay + 0.001 {
            delay = needed
            tooLongSince = nil
        } else if needed < delay - 0.004 {
            if let since = tooLongSince, now - since > Self.shortenAfter {
                delay = needed
                tooLongSince = nil
            } else if tooLongSince == nil { tooLongSince = now }
        } else { tooLongSince = nil }
    }

    private mutating func restart(at arrival: Double) -> UInt64 {
        reference = arrival
        delay = needed
        tooLongSince = nil
        last = 0
        return 0
    }
}

/// H.264 or HEVC access units -> MPEG-TS -> RTP packets (payload type 33), as WFD
/// sinks expect: PAT/PMT, video on PID 0x1011 carrying the PCR.
public struct MPEGTSPacketizer: Sendable {
    static let pmtPID: UInt16 = 0x100
    static let videoPID: UInt16 = 0x1011
    static let tsPerRTP = 7

    private var counters: [UInt16: UInt8] = [:]
    private var rtpSequence = UInt16.random(in: 0...UInt16.max)
    private let ssrc = UInt32.random(in: 0...UInt32.max)
    private var framesSinceTables = Int.max
    /// How far PTS runs ahead of PCR, in 90 kHz units: the sink's decode budget.
    public var presentationDelay: UInt64 = 90 * 40
    public var codec = WFDVideoCodec.h264

    public init() {}

    /// `accessUnit` is Annex B (start codes), `pts90k` the presentation time in 90 kHz units.
    /// Returns ready-to-send RTP datagrams.
    public mutating func packetize(accessUnit: Data, pts90k: UInt64, keyFrame: Bool) -> [Data] {
        var ts: [Data] = []
        if keyFrame || framesSinceTables >= 15 {
            ts.append(pat())
            ts.append(pmt())
            framesSinceTables = 0
        }
        framesSinceTables += 1
        // The decoder needs data before its presentation time: PCR runs a little behind PTS.
        let pcr = pts90k
        let pts = pts90k + presentationDelay
        ts += pes(accessUnit, pts: pts, pcr: pcr)

        var datagrams: [Data] = []
        var index = 0
        while index < ts.count {
            let end = min(index + Self.tsPerRTP, ts.count)
            let chunk = ts[index..<end]
            // The marker bit on the last datagram tells the sink the access
            // unit is complete (RFC 2250 / Miracast).
            datagrams.append(rtpHeader(timestamp: UInt32(truncatingIfNeeded: pts), marker: end == ts.count) + chunk.reduce(Data(), +))
            index = end
        }
        return datagrams
    }

    private mutating func rtpHeader(timestamp: UInt32, marker: Bool) -> Data {
        defer { rtpSequence &+= 1 }
        let payloadType: UInt8 = (marker ? 0x80 : 0) | 33
        var header = Data([0x80, payloadType])
        Self.appendBigEndian(UInt32(rtpSequence), bytes: 2, to: &header)
        Self.appendBigEndian(timestamp, bytes: 4, to: &header)
        Self.appendBigEndian(ssrc, bytes: 4, to: &header)
        return header
    }

    /// The low `bytes` bytes of `value`, most significant first.
    private static func appendBigEndian(_ value: UInt32, bytes: Int, to data: inout Data) {
        for shift in stride(from: (bytes - 1) * 8, through: 0, by: -8) {
            data.append(UInt8(truncatingIfNeeded: value >> UInt32(shift)))
        }
    }

    private mutating func counter(_ pid: UInt16) -> UInt8 {
        let value = counters[pid, default: 0]
        counters[pid] = (value + 1) & 0x0F
        return value
    }

    /// One 188-byte TS packet carrying a PSI section (with pointer field).
    private mutating func psi(pid: UInt16, section: [UInt8]) -> Data {
        var packet: [UInt8] = [0x47, 0x40 | UInt8(pid >> 8), UInt8(pid & 0xFF), 0x10 | counter(pid), 0x00]
        packet += section
        packet += [UInt8](repeating: 0xFF, count: 188 - packet.count)
        return Data(packet)
    }

    private mutating func pat() -> Data {
        var section: [UInt8] = [0x00, 0xB0, 13, 0x00, 0x01, 0xC1, 0x00, 0x00,
                                0x00, 0x01, 0xE0 | UInt8(Self.pmtPID >> 8), UInt8(Self.pmtPID & 0xFF)]
        section += Self.crc32(section)
        return psi(pid: 0, section: section)
    }

    private mutating func pmt() -> Data {
        var section: [UInt8] = [0x02, 0xB0, 18, 0x00, 0x01, 0xC1, 0x00, 0x00,
                                0xE0 | UInt8(Self.videoPID >> 8), UInt8(Self.videoPID & 0xFF), 0xF0, 0x00,
                                codec.streamType, 0xE0 | UInt8(Self.videoPID >> 8), UInt8(Self.videoPID & 0xFF), 0xF0, 0x00]
        section += Self.crc32(section)
        return psi(pid: Self.pmtPID, section: section)
    }

    private mutating func pes(_ payload: Data, pts: UInt64, pcr: UInt64) -> [Data] {
        let p = pts & 0x1_FFFF_FFFF
        let ptsBytes: [UInt8] = [0x21 | UInt8((p >> 29) & 0x0E), UInt8((p >> 22) & 0xFF), UInt8(((p >> 14) & 0xFE) | 1),
                                 UInt8((p >> 7) & 0xFF), UInt8(((p << 1) & 0xFE) | 1)]
        let header: [UInt8] = [0, 0, 1, 0xE0, 0, 0, 0x80, 0x80, 5] + ptsBytes
        // A slice, so taking a packet off the front does not move the rest of the frame each time.
        var data = switch codec {
        // Access unit delimiter first, as broadcast and WFD streams do.
        case .h264: (header + [0, 0, 0, 1, 0x09, 0xF0] + [UInt8](payload))[...]
        // Delimiter last: the sink's HEVC parser hands a frame to the decoder only when it sees
        // the next one start, which would hold every frame back by one refresh.
        case .hevc: (header + [UInt8](payload) + [0, 0, 0, 1, 0x46, 0x01, 0x50])[...]
        }

        var packets: [Data] = []
        var first = true
        while !data.isEmpty {
            var packet: [UInt8] = [0x47, (first ? 0x40 : 0) | UInt8(Self.videoPID >> 8), UInt8(Self.videoPID & 0xFF)]
            var adaptation: [UInt8] = []
            if first {
                let base = pcr & 0x1_FFFF_FFFF
                adaptation = [0x10, UInt8((base >> 25) & 0xFF), UInt8((base >> 17) & 0xFF), UInt8((base >> 9) & 0xFF),
                              UInt8((base >> 1) & 0xFF), UInt8(((base & 1) << 7) | 0x7E), 0x00]
            }
            var room = 184 - (adaptation.isEmpty ? 0 : adaptation.count + 1)
            if data.count < room {
                // Stuff the last packet through the adaptation field.
                if adaptation.isEmpty {
                    let needed = room - data.count
                    adaptation = needed == 1 ? [] : [0x00] + [UInt8](repeating: 0xFF, count: needed - 2)
                    packet.append(0x30 | counter(Self.videoPID))
                    packet.append(UInt8(adaptation.count))
                    packet += adaptation
                    room = data.count
                } else {
                    adaptation += [UInt8](repeating: 0xFF, count: room - data.count)
                    packet.append(0x30 | counter(Self.videoPID))
                    packet.append(UInt8(adaptation.count))
                    packet += adaptation
                    room = data.count
                }
            } else if adaptation.isEmpty {
                packet.append(0x10 | counter(Self.videoPID))
            } else {
                packet.append(0x30 | counter(Self.videoPID))
                packet.append(UInt8(adaptation.count))
                packet += adaptation
            }
            packet += data.prefix(room)
            data = data.dropFirst(room)
            packets.append(Data(packet))
            first = false
        }
        return packets
    }

    static func crc32(_ bytes: [UInt8]) -> [UInt8] {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte) << 24
            for _ in 0..<8 { crc = crc & 0x8000_0000 != 0 ? (crc << 1) ^ 0x04C1_1DB7 : crc << 1 }
        }
        return [UInt8(crc >> 24), UInt8(crc >> 16 & 0xFF), UInt8(crc >> 8 & 0xFF), UInt8(crc & 0xFF)]
    }
}

/// User input sent back by a WFD sink (UIBC, generic category): touches and
/// mouse in the coordinates of the negotiated video resolution.
public enum UIBCEvent: Equatable, Sendable {
    case down(pointer: UInt8, x: Int, y: Int)
    case up(pointer: UInt8, x: Int, y: Int)
    case move(pointer: UInt8, x: Int, y: Int)
    case scroll(vertical: Int, horizontal: Int)
}

public struct UIBCParser: Sendable {
    private var buffer = Data()

    public init() {}

    /// Packet: `[version:2|T:1|reserved:9|category:4][length:16]([timestamp:16])` + body.
    /// Generic body: `[type:8][length:16]` + describe. Down/up/move describe:
    /// `[pointers:8]` then `[id:8][x:16][y:16]` per pointer.
    public mutating func receive(_ data: Data) -> [UIBCEvent] {
        buffer += data
        var out: [UIBCEvent] = []
        while buffer.count >= 4 {
            let bytes = [UInt8](buffer.prefix(4))
            let length = Int(bytes[2]) << 8 | Int(bytes[3])
            guard length >= 4, length <= 4096 else { buffer.removeAll(); break }
            guard buffer.count >= length else { break }
            let packet = [UInt8](buffer.prefix(length))
            buffer.removeFirst(length)
            let hasTimestamp = packet[0] & 0x20 != 0
            let category = packet[1] & 0x0F
            guard category == 0 else { continue }   // generic only
            var index = hasTimestamp ? 6 : 4
            while index + 3 <= packet.count {
                let type = packet[index]
                let describeLength = Int(packet[index + 1]) << 8 | Int(packet[index + 2])
                let start = index + 3
                guard start + describeLength <= packet.count else { break }
                out += Self.decode(type: type, Array(packet[start..<(start + describeLength)]))
                index = start + describeLength
            }
        }
        return out
    }

    static func decode(type: UInt8, _ describe: [UInt8]) -> [UIBCEvent] {
        switch type {
        case 0, 1, 2:
            guard let count = describe.first else { return [] }
            var out: [UIBCEvent] = []
            for i in 0..<Int(count) {
                let base = 1 + i * 5
                guard base + 5 <= describe.count else { break }
                let id = describe[base]
                let x = Int(describe[base + 1]) << 8 | Int(describe[base + 2])
                let y = Int(describe[base + 3]) << 8 | Int(describe[base + 4])
                out.append(type == 0 ? .down(pointer: id, x: x, y: y) : type == 1 ? .up(pointer: id, x: x, y: y) : .move(pointer: id, x: x, y: y))
            }
            return out
        case 6, 7:
            guard describe.count >= 2 else { return [] }
            let amount = Int(Int16(bitPattern: UInt16(describe[0]) << 8 | UInt16(describe[1])))
            return [type == 6 ? .scroll(vertical: amount, horizontal: 0) : .scroll(vertical: 0, horizontal: amount)]
        default:
            return []
        }
    }
}
