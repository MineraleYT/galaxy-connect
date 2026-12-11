import Foundation

/// Camera Share: the phone's camera as this Mac's webcam (Samsung's
/// `com.samsung.android.hwresourceshare`, "Condivisione fotocamera").
///
/// The phone is the host, we are the guest. My Devices feature 5 asks us to
/// connect; we open SDK app 6 (handshake as in `FeatureProtocol`). On that
/// socket:
/// - type 11 session messages: JSON `{type, message, param, result, timestamp}`
///   or legacy `name:arg:arg` strings;
/// - type 10 streaming commands: JSON `{"TYPE": n, ...}`.
///
/// Sequence: we send `REQ MediaConfig`, the phone answers `RESP MediaConfig`;
/// we send `startStreamingRTP:<name>:<lens>`; the phone opens the camera and
/// an RTSP server, reports `INFO server_status` and sends streaming command
/// TYPE 1 with the RTSP port. We then DESCRIBE / SETUP trackID=1 / PLAY and
/// receive H.264 over RTP/UDP. `stopStreaming` ends it.
public enum CameraShare {
    public static let appID: UInt8 = 6

    public enum Lens: String, Sendable, CaseIterable {
        case front, rear
    }

    /// Video the phone encodes. Resolutions the phone knows: 720P, 1080P,
    /// 1440P (1920x1440), 2K (2560x1440), 4K. Bitrate in Mbit/s (1...50).
    public struct VideoConfig: Equatable, Sendable {
        public var lens: Lens
        public var resolution: String
        public var bitrate: Int
        public var fps: Int

        public init(lens: Lens = .rear, resolution: String = "720P", bitrate: Int = 4, fps: Int = 30) {
            self.lens = lens
            self.resolution = resolution
            self.bitrate = bitrate
            self.fps = fps
        }
    }

    // MARK: Session messages (type 11)

    static func envelope(_ type: String, _ message: String, param: [String: Any]? = nil, now: Date = Date()) -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        var object: [String: Any] = ["type": type, "message": message, "timestamp": formatter.string(from: now)]
        if let param { object["param"] = param }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    /// `REQ MediaConfig`: what a guest sends when an app opens its camera.
    public static func mediaConfig(_ video: VideoConfig, now: Date = Date()) -> Data {
        let property: [String: Any] = ["cameraLens": video.lens.rawValue, "resolution": video.resolution,
                                       "bitrate": min(max(video.bitrate, 1), 50), "fps": video.fps]
        return envelope("REQ", "MediaConfig", param: ["MediaConfigArr": [["mediaType": "video", "property": property]]], now: now)
    }

    /// Legacy start message; the phone shows `name` as the device using its camera.
    public static func startStreaming(name: String, lens: Lens) -> Data {
        let safe = name.replacingOccurrences(of: ":", with: " ").trimmingCharacters(in: .whitespaces)
        return Data("startStreamingRTP:\(safe.isEmpty ? "Mac" : safe):\(lens.rawValue)".utf8)
    }

    public static let stopStreaming = Data("stopStreaming".utf8)

    /// Switches lens or an effect while streaming. Names: cameraType (lens),
    /// autoFraming, hdr, face, backgroundBlur.
    public static func cameraEffect(_ name: String, value: Int, now: Date = Date()) -> Data {
        envelope("REQ", "CameraEffectApply", param: ["cameraEffects": [name: String(value)]], now: now)
    }

    public static func cameraEffectList(now: Date = Date()) -> Data {
        envelope("REQ", "CameraEffectList", now: now)
    }

    public enum Message: Equatable, Sendable {
        /// `RESP MediaConfig`: error 0 means we may start.
        case mediaConfig(error: Int)
        case serverStarted(Bool)
        case battery(level: Int, charging: Bool)
        case effects([String: String])
        case effectResult(error: Int)
        /// The phone ends the session (also after its own camera use).
        case disconnect
        case pause
        case play
        case unable(String)
        /// The phone's camera is open and streaming is about to start.
        case cameraOpened
        case orientation(Int)
        case foldState(Int)
        case other(String)
    }

    public static func message(_ data: Data) -> Message? {
        guard data.count < 65_536, let text = String(data: data, encoding: .utf8) else { return nil }
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            let type = object["type"] as? String ?? "", name = object["message"] as? String ?? ""
            let param = object["param"] as? [String: Any] ?? [:], result = object["result"] as? [String: Any] ?? [:]
            switch (type, name) {
            case ("RESP", "MediaConfig"): return .mediaConfig(error: result["error"] as? Int ?? 1)
            case ("INFO", "server_status"): return .serverStarted(param["server_started"] as? Bool ?? false)
            case ("INFO", "PhoneBatteryStatus"):
                return .battery(level: param["PhoneBatteryStatus"] as? Int ?? -1, charging: param["isCharging"] as? Bool ?? false)
            case ("RESP", "CameraEffectList"):
                let effects = param["cameraEffects"] as? [String: Any] ?? [:]
                return .effects(effects.mapValues { "\($0)" })
            case ("RESP", "CameraEffectApply"), ("RESP", "ResetCameraEffects"):
                return .effectResult(error: result["error"] as? Int ?? 1)
            default: return .other("\(type) \(name)")
            }
        }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        let argument = parts.count > 1 ? parts[1] : ""
        switch parts[0] {
        case "disconnectStreamingRTP": return .disconnect
        case "pauseStreamingRTP": return .pause
        case "playStreamingRTP": return .play
        case "unableToStreamRTP": return .unable(argument)
        case "hostCameraOpened": return .cameraOpened
        case "hostDeviceOrientation": return Int(argument).map(Message.orientation)
        case "hostDeviceFoldState": return Int(argument).map(Message.foldState)
        default: return .other(parts[0])
        }
    }

    // MARK: Streaming commands (type 10)

    public struct StreamInfo: Equatable, Sendable {
        public let port: UInt16
        public let videoCodec: String
        public let videoResolution: String
        /// 1 = SRTP (AES_CM_128_HMAC_SHA1_80, key in the SDP), 0 = plain RTP.
        public let secure: Int
    }

    public enum StreamCommand: Equatable, Sendable {
        /// TYPE 1: the RTSP server is ready for us.
        case streamInfo(StreamInfo)
        /// TYPE 3: the server stopped (status 3000).
        case serverStopped(Int)
        /// TYPE 5: answer to a server info request.
        case serverInfo(port: UInt16)
        /// TYPE 6: the phone asks what we support; answer with `clientInfo`.
        case clientInfoRequest
        case other(Int)
    }

    public static func streamCommand(_ data: Data) -> StreamCommand? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let type = object["TYPE"] as? Int else { return nil }
        let port = (object["PORT"] as? Int).flatMap { UInt16(exactly: $0) }
        switch type {
        case 1:
            guard let port, port > 0 else { return nil }
            let configure = object["CONFIGURE_OPTION"] as? [String: Any] ?? [:]
            return .streamInfo(StreamInfo(port: port, videoCodec: configure["VC"] as? String ?? "",
                                          videoResolution: configure["VR"] as? String ?? "", secure: object["SECURE_OPTION"] as? Int ?? 0))
        case 3: return .serverStopped(object["SC"] as? Int ?? 0)
        case 5:
            guard let port, port > 0 else { return nil }
            return .serverInfo(port: port)
        case 6: return .clientInfoRequest
        default: return .other(type)
        }
    }

    /// TYPE 7. We ask for plain RTP: the SRTP key would travel in clear RTSP anyway.
    public static func clientInfo(secure: Bool = false) -> Data {
        let features: [String: Any] = [
            "AUDIO_SAMPLING_SUPPORTED": ["8kHz", "48kHz"],
            "VIDEO_RESOLUTION_SUPPORTED": ["720p", "1080p", "Q2560p", "Q1920p", "U3840p", "N360p"],
            "AUDIO_CONFIG_SUPPORTED": [1, 2, 3, 5],
            "AUDIO_CODEC_SUPPORTED": ["mp4a-latm", "g711-mlaw"],
            "VIDEO_CONFIG_SUPPORTED": [8, 9, 10, 11, 12],
            "VIDEO_CODEC_SUPPORTED": ["OMX.google.h264.encoder", "c2.qti.avc.encoder", "c2.exynos.h264.encoder"],
        ]
        let object: [String: Any] = ["TYPE": 7, "FEATURES": features, "STREAM_MODE": 3, "SECURE_STREAM_SUPPORT": secure ? 1 : 0]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }
}

// MARK: - RTSP

/// The few RTSP requests the phone's server ("MCF RTSP SERVER") understands.
/// It looks the stream up by our IP, so the URL carries no path.
public struct RTSPRequest: Equatable, Sendable {
    public var method: String
    public var url: String
    public var cseq: Int
    public var headers: [(String, String)]

    public init(method: String, url: String, cseq: Int, headers: [(String, String)] = []) {
        self.method = method
        self.url = url
        self.cseq = cseq
        self.headers = headers
    }

    public static func == (a: RTSPRequest, b: RTSPRequest) -> Bool {
        a.method == b.method && a.url == b.url && a.cseq == b.cseq && a.headers.map { "\($0.0):\($0.1)" } == b.headers.map { "\($0.0):\($0.1)" }
    }

    public var encoded: Data {
        var text = "\(method) \(url) RTSP/1.0\r\nCSeq: \(cseq)\r\nUser-Agent: GalaxyConnect\r\n"
        for (name, value) in headers { text += "\(name): \(value)\r\n" }
        return Data((text + "\r\n").utf8)
    }

    public static func base(host: String, port: UInt16) -> String { "rtsp://\(host):\(port)/" }
}

public struct RTSPResponse: Equatable, Sendable {
    public let status: Int
    public let headers: [String: String]
    public let body: String

    public var cseq: Int? { headers["cseq"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } }
    public var session: String? { headers["session"]?.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } }

    /// Takes one complete response off the front of `buffer`; nil until one is there.
    public static func take(from buffer: inout Data) throws -> RTSPResponse? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            if buffer.count > 16_384 { throw GalaxyError.malformed("Risposta RTSP troppo lunga.") }
            return nil
        }
        guard let head = String(data: buffer[buffer.startIndex..<end.lowerBound], encoding: .utf8) else {
            throw GalaxyError.malformed("Risposta RTSP non valida.")
        }
        var lines = head.components(separatedBy: "\r\n")
        let status = lines.removeFirst().split(separator: " ")
        guard status.count >= 2, status[0].hasPrefix("RTSP/"), let code = Int(status[1]) else {
            throw GalaxyError.malformed("Risposta RTSP non valida.")
        }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        guard (0...1_000_000).contains(length) else { throw GalaxyError.malformed("Risposta RTSP non valida.") }
        guard buffer.distance(from: end.upperBound, to: buffer.endIndex) >= length else { return nil }
        let bodyEnd = buffer.index(end.upperBound, offsetBy: length)
        let body = String(decoding: buffer[end.upperBound..<bodyEnd], as: UTF8.self)
        buffer = Data(buffer[bodyEnd...])
        return RTSPResponse(status: code, headers: headers, body: body)
    }
}

/// What we need from the phone's SDP: the video payload type and its parameter sets.
public struct H264SDP: Equatable, Sendable {
    public let payloadType: UInt8
    public let control: String?
    public let parameterSets: [Data]
    public let secure: Bool

    public init?(_ sdp: String) {
        var inVideo = false
        var payload: UInt8?
        var control: String?
        var sets: [Data] = []
        var secure = false
        // Split on newline characters: on Linux "\r\n" is one Character, so splitting on "\n" misses it.
        for raw in sdp.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\r "))
            if line.hasPrefix("m=") {
                inVideo = line.hasPrefix("m=video")
                if inVideo {
                    let fields = line.split(separator: " ")
                    payload = fields.count > 3 ? UInt8(fields[3]) : nil
                    secure = fields.count > 2 && fields[2] == "RTP/SAVP"
                }
            } else if inVideo, line.hasPrefix("a=control:") {
                control = String(line.dropFirst("a=control:".count))
            } else if inVideo, line.hasPrefix("a=fmtp:"), let range = line.range(of: "sprop-parameter-sets=") {
                let value = line[range.upperBound...].prefix { $0 != ";" }
                sets = value.split(separator: ",").compactMap { Data(base64Encoded: String($0)) }
            }
        }
        guard let payload else { return nil }
        payloadType = payload
        self.control = control
        parameterSets = sets
        self.secure = secure
    }
}

// MARK: - RTP / H.264

/// Rebuilds H.264 access units from RFC 6184 packets (single NAL, STAP-A,
/// FU-A). The phone also sends SPS and PPS joined by a start code inside one
/// single-NAL packet, so single NALs are split on Annex B start codes.
public struct H264Depacketizer: Sendable {
    public struct AccessUnit: Equatable, Sendable {
        public let timestamp: UInt32
        /// NAL units without start codes.
        public let nalUnits: [Data]
        /// False when packets of this unit were lost.
        public let complete: Bool
        /// Packets were lost between the previous unit and this one: a whole
        /// frame may be missing, so later frames may reference what we never got.
        public let afterLoss: Bool

        public init(timestamp: UInt32, nalUnits: [Data], complete: Bool, afterLoss: Bool = false) {
            self.timestamp = timestamp
            self.nalUnits = nalUnits
            self.complete = complete
            self.afterLoss = afterLoss
        }

        public var hasSlice: Bool { nalUnits.contains(where: H264Depacketizer.isSlice) }

        public var isKeyframe: Bool { nalUnits.contains { $0.first.map { $0 & 0x1F == 5 } ?? false } }
        /// Whether later frames may predict from this one (a slice with nal_ref_idc != 0).
        public var isReference: Bool {
            nalUnits.contains { nal in nal.first.map { [1, 5].contains($0 & 0x1F) && $0 & 0x60 != 0 } ?? false }
        }
    }

    /// Most bytes one access unit may hold, open fragment included: far above
    /// any real frame, low enough that a stream without end bits or markers can't exhaust memory.
    public let maxUnitBytes: Int
    /// Most NAL units one access unit may hold. Phones send a handful of slices per frame.
    public let maxNALUnits: Int

    public private(set) var sps: Data?
    public private(set) var pps: Data?
    private var nalUnits: [Data] = []
    private var nalBytes = 0
    private var fragment: Data?
    private var timestamp: UInt32?
    private var lastSequence: UInt16?
    private var damaged = false
    private var lossBefore = false
    /// Why the last incomplete unit was dropped (diagnostics).
    public private(set) var lastDamage: String?

    public init(maxUnitBytes: Int = 8 << 20, maxNALUnits: Int = 1024) {
        self.maxUnitBytes = maxUnitBytes
        self.maxNALUnits = maxNALUnits
    }

    /// Bytes held for the unit being rebuilt.
    public var pendingBytes: Int { nalBytes + (fragment?.count ?? 0) }

    private mutating func damage(_ reason: String) {
        damaged = true
        lastDamage = reason
    }

    public mutating func push(_ packet: RTPPacket) -> [AccessUnit] {
        var out: [AccessUnit] = []
        var gap = false
        if let last = lastSequence, packet.sequence != last &+ 1 {
            if packet.sequence == last || packet.sequence &- last > 0x8000 { return [] }  // duplicate or late
            gap = true
            lastDamage = "gap \(last)->\(packet.sequence)"
        }
        if let timestamp, timestamp != packet.timestamp {
            // A new frame starts. Lost packets may have been the tail of the
            // pending frame, whole frames, or the head of this one.
            if gap, nalUnits.contains(where: Self.isSlice) { damaged = true }
            if let unit = flush() {
                out.append(unit)
            } else if damaged {
                // The pending frame was lost before any of its slices arrived whole.
                lossBefore = true
            }
            damaged = false
            fragment = nil
            if gap { lossBefore = true }
            if gap || lastSequence == nil, !Self.beginsAccessUnit(packet.payload) { damage("frame head lost") }
        } else if gap {
            damaged = true
            fragment = nil
        } else if lastSequence == nil, !Self.beginsAccessUnit(packet.payload) {
            damage("joined mid-frame")
        }
        lastSequence = packet.sequence
        timestamp = packet.timestamp
        depacketize(packet.payload)
        if packet.marker, let unit = flush() { out.append(unit) }
        return out
    }

    static func isSlice(_ nal: Data) -> Bool { nal.first.map { [1, 5].contains($0 & 0x1F) } ?? false }

    /// Whether an RTP payload can open a frame: parameter sets, SEI or AUD,
    /// or the frame's first slice (first_mb_in_slice == 0, i.e. ue(v) bit '1').
    public static func beginsAccessUnit(_ payload: Data) -> Bool {
        let b = [UInt8](payload)
        guard let header = b.first else { return false }
        func opens(type: UInt8, firstSliceByte: UInt8?) -> Bool {
            switch type {
            case 6...9: return true
            case 1, 5: return firstSliceByte.map { $0 & 0x80 != 0 } ?? false
            default: return false
            }
        }
        switch header & 0x1F {
        case 1...23:
            // SPS and PPS may share one packet, joined by a start code.
            guard let first = splitAnnexB(payload).first, let type = first.first.map({ $0 & 0x1F }) else { return false }
            return opens(type: type, firstSliceByte: first.count > 1 ? first[first.startIndex + 1] : nil)
        case 24:
            guard b.count > 3 else { return false }
            return opens(type: b[3] & 0x1F, firstSliceByte: b.count > 4 ? b[4] : nil)
        case 28:
            guard b.count > 2, b[1] & 0x80 != 0 else { return false }
            return opens(type: b[1] & 0x1F, firstSliceByte: b[2])
        default:
            return false
        }
    }

    private mutating func depacketize(_ payload: Data) {
        let b = [UInt8](payload)
        guard let header = b.first else { return }
        switch header & 0x1F {
        case 1...23:
            for nal in Self.splitAnnexB(payload) { add(nal) }
        case 24:  // STAP-A
            var i = 1
            while i + 2 <= b.count {
                let size = Int(b[i]) << 8 | Int(b[i + 1])
                i += 2
                guard size > 0, i + size <= b.count else { damage("STAP-A size \(size) at \(i) of \(b.count)"); return }
                add(Data(b[i..<i + size]))
                i += size
            }
        case 28:  // FU-A
            guard b.count > 2 else { return }
            let start = b[1] & 0x80 != 0, end = b[1] & 0x40 != 0
            // A sender that never sets the end bit (or the marker) must not grow the unit forever.
            // The start replaces any open fragment; a continuation extends it.
            if start || fragment != nil, (start ? nalBytes + b.count - 1 : pendingBytes + b.count - 2) > maxUnitBytes {
                return discardOversize()
            }
            if start {
                fragment = Data([header & 0xE0 | b[1] & 0x1F]) + Data(b[2...])
            } else if fragment != nil {
                fragment! += Data(b[2...])
            } else {
                damage("FU-A continuation without start")
                return
            }
            if end, let nal = fragment {
                fragment = nil
                add(nal)
            }
        default:
            break
        }
    }

    private mutating func add(_ nal: Data) {
        guard let type = nal.first.map({ $0 & 0x1F }) else { return }
        if type == 7 { sps = nal } else if type == 8 { pps = nal }
        guard nalUnits.count < maxNALUnits, pendingBytes + nal.count <= maxUnitBytes else { return discardOversize() }
        nalUnits.append(nal)
        nalBytes += nal.count
    }

    /// Drops the unit being rebuilt: it can't be decoded whole anyway. What
    /// follows is marked as coming after a loss, so the decoder waits for a keyframe.
    private mutating func discardOversize() {
        damage("unit over \(maxUnitBytes) bytes or \(maxNALUnits) NAL units")
        nalUnits = []
        nalBytes = 0
        fragment = nil
        lossBefore = true
    }

    /// Emits the pending unit. Parameter sets alone (sent just before an IDR,
    /// marker set) stay pending and lead the next unit.
    private mutating func flush() -> AccessUnit? {
        guard nalUnits.contains(where: { ![7, 8].contains($0.first.map { $0 & 0x1F } ?? 0) }) else { return nil }
        if fragment != nil { lastDamage = "FU-A without end at unit end" }
        let unit = AccessUnit(timestamp: timestamp ?? 0, nalUnits: nalUnits, complete: !damaged && fragment == nil, afterLoss: lossBefore)
        nalUnits = []
        nalBytes = 0
        fragment = nil
        damaged = false
        lossBefore = false
        return unit
    }

    static func splitAnnexB(_ data: Data) -> [Data] {
        let b = [UInt8](data)
        var units: [Data] = []
        var start = 0, i = 0
        while i + 2 < b.count {
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                var end = i
                if end > start, b[end - 1] == 0 { end -= 1 }
                if end > start { units.append(Data(b[start..<end])) }
                i += 3
                start = i
            } else {
                i += 1
            }
        }
        if start < b.count { units.append(Data(b[start...])) }
        return units
    }

    /// AVCC sample data (4-byte big-endian lengths) for VideoToolbox, without parameter sets.
    public static func avcc(_ nalUnits: [Data]) -> Data {
        var out = Data()
        for nal in nalUnits where ![7, 8, 9].contains(nal.first.map { $0 & 0x1F } ?? 0) {
            let n = UInt32(nal.count)
            out += Data([UInt8(n >> 24), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)]) + nal
        }
        return out
    }
}

// MARK: - Decode gate

/// Decides which access units reach the decoder. A P frame decoded after a
/// lost reference frame smears the picture until the next keyframe, so after
/// a loss we hold the last good picture and wait (asking the phone for a
/// keyframe) instead. A lost frame that nothing references costs nothing.
public struct H264DecodeGate: Sendable {
    public enum Decision: Equatable, Sendable {
        case decode
        /// Damaged, but no other frame depends on it.
        case drop
        /// A reference was just lost: hold the picture, ask for a keyframe.
        case freeze
        /// Still waiting for a keyframe.
        case wait
    }

    public private(set) var waitingForKeyframe = true

    public init() {}

    public mutating func admit(_ unit: H264Depacketizer.AccessUnit) -> Decision {
        let intact = unit.complete && !unit.afterLoss
        if waitingForKeyframe {
            guard unit.isKeyframe, unit.complete else { return .wait }
            waitingForKeyframe = false
            return .decode
        }
        if intact || (unit.isKeyframe && unit.complete) { return .decode }
        if !unit.afterLoss, unit.hasSlice, !unit.isReference { return .drop }
        waitingForKeyframe = true
        return .freeze
    }

    /// The decoder itself failed: its references can no longer be trusted.
    public mutating func referenceLost() { waitingForKeyframe = true }
}

// MARK: - Reordering

/// Hands RTP packets on in sequence order. Wi-Fi sometimes delivers a packet
/// after its successor; without this the depacketizer would count that as a
/// loss and throw a good frame away. A missing packet is waited for at most
/// `maxDelay` (or until `maxHeld` packets pile up), then skipped.
public struct RTPReorderBuffer: Sendable {
    public let maxDelay: TimeInterval
    public let maxHeld: Int
    private var next: UInt16?
    private var ssrc: UInt32?
    private var held: [UInt16: (packet: RTPPacket, arrival: TimeInterval)] = [:]
    /// Packets that arrived out of order and were put back in place.
    public private(set) var reordered = 0
    /// Packets that arrived after we had given up on them.
    public private(set) var tooLate = 0

    public init(maxDelay: TimeInterval = 0.03, maxHeld: Int = 256) {
        self.maxDelay = maxDelay
        self.maxHeld = maxHeld
    }

    public var heldCount: Int { held.count }

    public mutating func push(_ packet: RTPPacket, now: TimeInterval) -> [RTPPacket] {
        let newSource = ssrc != packet.ssrc
        ssrc = packet.ssrc
        guard let expected = next else {
            next = packet.sequence &+ 1
            return [packet]
        }
        let distance = Int16(bitPattern: packet.sequence &- expected)
        var out: [RTPPacket] = []
        if newSource || distance > 3000 || distance < -3000 {
            // The stream jumped either way or changed source (sender restart,
            // new random sequence): start over from here.
            out = held.values.sorted { Int16(bitPattern: $0.packet.sequence &- expected) < Int16(bitPattern: $1.packet.sequence &- expected) }.map(\.packet)
            held = [:]
            out.append(packet)
            next = packet.sequence &+ 1
            return out
        } else if distance < 0 {
            if packet.sequence != expected &- 1 { tooLate += 1 }
            return []
        } else if distance == 0 {
            if !held.isEmpty { reordered += 1 }
            out.append(packet)
            next = expected &+ 1
            releaseInOrder(into: &out)
        } else {
            held[packet.sequence] = (packet, now)
        }
        return out + expire(now: now)
    }

    /// Gives up on missing packets once the oldest held one waited too long.
    public mutating func expire(now: TimeInterval) -> [RTPPacket] {
        var out: [RTPPacket] = []
        while let expected = next, let oldest = held.values.map(\.arrival).min(),
              held.count > maxHeld || now - oldest >= maxDelay {
            guard let skipTo = held.keys.min(by: { Int16(bitPattern: $0 &- expected) < Int16(bitPattern: $1 &- expected) }) else { break }
            next = skipTo
            releaseInOrder(into: &out)
        }
        return out
    }

    private mutating func releaseInOrder(into out: inout [RTPPacket]) {
        while let expected = next, let entry = held.removeValue(forKey: expected) {
            out.append(entry.packet)
            next = expected &+ 1
        }
    }
}

// MARK: - RTCP receiver reports

/// The phone lowers its encoder bitrate from the "fraction lost" of our RTCP
/// receiver reports (Samsung's guest sends one per sender report). Without
/// them it keeps the full bitrate however many packets Wi-Fi drops.
public struct RTPLossCounter: Sendable {
    public private(set) var sourceSSRC: UInt32?
    private var base: UInt32?
    private var highest: UInt32 = 0
    private var received: UInt32 = 0
    private var expectedPrior: UInt32 = 0
    private var receivedPrior: UInt32 = 0

    public init() {}

    public mutating func record(sequence: UInt16, ssrc: UInt32) {
        if sourceSSRC != ssrc {
            self = RTPLossCounter()
            sourceSSRC = ssrc
        }
        received &+= 1
        guard base != nil else {
            base = UInt32(sequence)
            highest = UInt32(sequence)
            return
        }
        // Extend the 16-bit sequence with wrap-around cycles.
        let cycles = highest & 0xFFFF_0000
        var extended = cycles | UInt32(sequence)
        let delta = Int32(bitPattern: extended &- highest)
        if delta < -0x8000 { extended &+= 0x1_0000 } else if delta > 0x8000 { extended &-= 0x1_0000 }
        if Int32(bitPattern: extended &- highest) > 0 { highest = extended }
    }

    /// Fraction lost since the last report (0...255) and cumulative loss, per RFC 3550 A.3.
    public mutating func interval() -> (fraction: UInt8, cumulative: Int32, highest: UInt32) {
        guard let base else { return (0, 0, 0) }
        let expected = highest &- base &+ 1
        let cumulative = Int32(bitPattern: expected) &- Int32(bitPattern: received)
        let expectedInterval = expected &- expectedPrior
        let receivedInterval = received &- receivedPrior
        expectedPrior = expected
        receivedPrior = received
        let lost = Int64(expectedInterval) - Int64(receivedInterval)
        let fraction: UInt8 = expectedInterval == 0 || lost <= 0 ? 0 : UInt8(min(255, (lost << 8) / Int64(expectedInterval)))
        return (fraction, max(min(cumulative, 0x7F_FFFF), -0x80_0000), highest)
    }
}

public enum RTCPReport {
    /// A receiver report (PT 201) with one report block about `source`.
    public static func receiver(ssrc: UInt32, source: UInt32, fraction: UInt8, cumulative: Int32, highest: UInt32) -> Data {
        var b: [UInt8] = [0x81, 201, 0, 7]
        func put(_ v: UInt32) { b += [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
        put(ssrc)
        put(source)
        let lost = UInt32(bitPattern: cumulative) & 0x00FF_FFFF
        put(UInt32(fraction) << 24 | lost)
        put(highest)
        put(0)  // jitter
        put(0)  // last SR
        put(0)  // delay since last SR
        return Data(b)
    }

    /// Picture Loss Indication (RFC 4585, PT 206 FMT 1): asks the sender for a keyframe.
    public static func pictureLossIndication(ssrc: UInt32, source: UInt32) -> Data {
        var b: [UInt8] = [0x81, 206, 0, 2]
        for v in [ssrc, source] { b += [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
        return Data(b)
    }

    /// Full Intra Request (RFC 5104, PT 206 FMT 4), for senders that ignore PLI.
    public static func fullIntraRequest(ssrc: UInt32, source: UInt32, sequence: UInt8) -> Data {
        var b: [UInt8] = [0x84, 206, 0, 4]
        for v in [ssrc, 0, source] { b += [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
        b += [sequence, 0, 0, 0]
        return Data(b)
    }
}

extension RTSPResponse {
    /// `server_port=a-b` from a SETUP answer; b is where the phone reads receiver reports.
    public var serverPorts: (rtp: UInt16, rtcp: UInt16)? {
        guard let transport = headers["transport"], let range = transport.range(of: "server_port=") else { return nil }
        let parts = transport[range.upperBound...].prefix { $0 != ";" }.split(separator: "-")
        guard parts.count == 2, let rtp = UInt16(parts[0]), let rtcp = UInt16(parts[1]) else { return nil }
        return (rtp, rtcp)
    }
}
