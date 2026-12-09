import Foundation

/// What plays on the phone, read with AVRCP (the standard Bluetooth remote
/// control profile) over AVCTP on Bluetooth classic L2CAP PSM `0x17`.
///
/// The Mac acts as an AVRCP controller towards the phone's AVRCP target, the
/// same role a car stereo or headphones have. The phone accepts the channel
/// from any device paired with it, without an audio (A2DP) connection, and
/// answers the metadata commands. One UI drops play, pause, next and previous
/// from devices that are not its audio output ("ignore passthrough key to
/// disconnected device"): those go over Multi Control instead
/// (`MultiControlWire.MediaKey`). Volume up and down passthrough keys work.
///
/// Right after connecting the phone registers for VOLUME_CHANGED on the Mac; the
/// "not implemented" answer makes it log `VolumeEventTimeout`/`DisableAVC`, which
/// only turns off absolute volume towards the Mac (it is no audio output anyway).
///
/// Every frame: AVCTP header (`label << 4 | C/R << 1`, profile `0x110E`), then
/// an AV/C frame (ctype, subunit `0x48` panel, opcode). Vendor dependent
/// commands (opcode 0) carry the Bluetooth SIG company id, a PDU id, a packet
/// type and a big-endian parameter length.
public enum AVRCP {
    public static let psm: UInt16 = 0x17
    static let profileID: UInt16 = 0x110E
    static let panel: UInt8 = 0x48
    static let company: [UInt8] = [0x00, 0x19, 0x58]

    enum CType: UInt8 {
        case control = 0x00, status = 0x01, notify = 0x03
        case notImplemented = 0x08, accepted = 0x09, rejected = 0x0A, stable = 0x0C, changed = 0x0D, interim = 0x0F
    }

    enum Opcode: UInt8 {
        case vendor = 0x00
        case passthrough = 0x7C
    }

    enum PDU: UInt8 {
        case getElementAttributes = 0x20
        case getPlayStatus = 0x30
        case registerNotification = 0x31
        case requestContinuingResponse = 0x40
    }

    /// Vendor dependent packet types (AVRCP fragmentation of long responses).
    enum PacketType: UInt8 { case single = 0, start = 1, `continue` = 2, end = 3 }

    enum Event: UInt8 {
        case playbackStatusChanged = 0x01
        case trackChanged = 0x02
    }

    enum Attribute: UInt32 {
        case title = 1, artist = 2, album = 3, duration = 7
    }

    /// Passthrough operation ids the phone honours from this Mac.
    public enum Key: UInt8, Sendable {
        case volumeUp = 0x41
        case volumeDown = 0x42
    }

    public enum Status: UInt8, Sendable {
        case stopped = 0, playing = 1, paused = 2, seekingForward = 3, seekingBackward = 4
        case error = 0xFF
    }

    /// One AVCTP message (single packet: control frames fit the 672-byte MTU).
    struct Frame: Equatable {
        var label: UInt8
        var isResponse: Bool
        var body: [UInt8]

        var bytes: Data {
            Data([label << 4 | (isResponse ? 0x02 : 0), UInt8(AVRCP.profileID >> 8), UInt8(AVRCP.profileID & 0xFF)] + body)
        }

        init(label: UInt8, isResponse: Bool, body: [UInt8]) {
            self.label = label & 0x0F
            self.isResponse = isResponse
            self.body = body
        }

        /// Nil for fragmented AVCTP packets, an invalid profile flag or another profile.
        init?(_ data: Data) {
            let b = [UInt8](data)
            guard b.count >= 6, (b[0] >> 2) & 0x03 == 0, b[0] & 0x01 == 0,
                  UInt16(b[1]) << 8 | UInt16(b[2]) == AVRCP.profileID else { return nil }
            label = b[0] >> 4
            isResponse = b[0] & 0x02 != 0
            body = Array(b[3...])
        }

        var ctype: UInt8 { body[0] & 0x0F }
        var opcode: UInt8 { body.count > 2 ? body[2] : 0xFF }
    }

    /// Body of a vendor dependent frame.
    struct Vendor: Equatable {
        var pdu: UInt8
        var packetType: UInt8
        var parameters: [UInt8]

        init(pdu: UInt8, packetType: UInt8 = 0, parameters: [UInt8]) {
            self.pdu = pdu
            self.packetType = packetType
            self.parameters = parameters
        }

        init?(_ frame: Frame) {
            let b = frame.body
            guard frame.opcode == Opcode.vendor.rawValue, b.count >= 10, Array(b[3..<6]) == AVRCP.company else { return nil }
            let length = Int(b[8]) << 8 | Int(b[9])
            guard b.count >= 10 + length else { return nil }
            pdu = b[6]
            packetType = b[7] & 0x03
            parameters = Array(b[10..<(10 + length)])
        }

        func body(_ ctype: CType) -> [UInt8] {
            let length = UInt16(parameters.count)
            return [ctype.rawValue, AVRCP.panel, Opcode.vendor.rawValue] + AVRCP.company
                + [pdu, packetType, UInt8(length >> 8), UInt8(length & 0xFF)] + parameters
        }
    }

    /// Length of the AVCTP frame at the start of `b`, from the AV/C header; nil until
    /// enough bytes are there to tell. Frames this Mac does not know run to the end.
    static func frameLength(_ b: ArraySlice<UInt8>) -> Int? {
        let s = b.startIndex
        guard b.count >= 6 else { return nil }
        // A fragmented AVCTP packet (never seen from Android) or a foreign profile: take it all.
        guard (b[s] >> 2) & 0x03 == 0, UInt16(b[s + 1]) << 8 | UInt16(b[s + 2]) == profileID else { return b.count }
        switch b[s + 5] {
        case Opcode.vendor.rawValue:
            guard b.count >= 13 else { return nil }
            return 13 + (Int(b[s + 11]) << 8 | Int(b[s + 12]))
        case Opcode.passthrough.rawValue:
            guard b.count >= 8 else { return nil }
            return 8 + Int(b[s + 7])
        case 0x30, 0x31:   // UNIT INFO, SUBUNIT INFO: five operand bytes
            return 11
        default:
            return b.count
        }
    }

    static func uint32(_ b: ArraySlice<UInt8>) -> UInt32 {
        b.prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// `GetElementAttributes` answer: count, then id (4), charset (2), length (2), value.
    static func attributes(_ p: [UInt8]) -> [UInt32: String] {
        guard let count = p.first else { return [:] }
        var out: [UInt32: String] = [:]
        var i = 1
        for _ in 0..<count {
            guard i + 8 <= p.count else { break }
            let id = uint32(p[i..<(i + 4)])
            let charset = Int(p[i + 4]) << 8 | Int(p[i + 5])
            let length = Int(p[i + 6]) << 8 | Int(p[i + 7])
            let end = min(p.count, i + 8 + length)
            let bytes = Data(p[(i + 8)..<end])
            // 0x6A is UTF-8, the only charset Android sends.
            out[id] = charset == 0x6A ? String(decoding: bytes, as: UTF8.self) : String(data: bytes, encoding: .isoLatin1)
            i = end
        }
        return out
    }
}

/// The track the phone plays, as far as AVRCP tells.
public struct NowPlaying: Equatable, Sendable {
    public var title = ""
    public var artist = ""
    public var album = ""
    /// Seconds; nil when the phone does not know it.
    public var duration: TimeInterval?
    /// Seconds at `positionDate`; nil when unknown.
    public var position: TimeInterval?
    public var positionDate = Date.distantPast
    public var status: AVRCP.Status = .stopped

    public init() {}

    public var isPlaying: Bool { status == .playing }
    /// Nothing to show: no track title at all.
    public var isEmpty: Bool { title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Position now, moving on while the track plays.
    public func position(at now: Date) -> TimeInterval? {
        guard let position else { return nil }
        let moved = isPlaying ? max(0, now.timeIntervalSince(positionDate)) : 0
        return duration.map { min($0, position + moved) } ?? position + moved
    }
}

/// AVRCP controller state, no I/O: feed it the bytes of the L2CAP channel and
/// send what it returns. Asks for the track and the play status, registers for
/// their change notifications (one-shot in AVRCP: registered again after each
/// change), and answers the phone's own commands so it does not time out.
public struct PhoneMediaSession: Sendable {
    public enum Output: Equatable, Sendable {
        case send(Data)
        case changed(NowPlaying)
    }

    public private(set) var nowPlaying = NowPlaying()
    private var label: UInt8 = 0
    /// Parameters of a `GetElementAttributes` answer split over several packets.
    private var pendingAttributes: [UInt8] = []
    /// Bytes of the channel not yet split into frames: macOS delivers the L2CAP
    /// channel as a byte stream, so one read may hold several frames or part of one.
    private var inbound: [UInt8] = []
    /// Longest answer accepted before giving up on a fragmented one.
    private static let attributeLimit = 64 * 1024

    public init() {}

    /// The first messages once the channel is open.
    public mutating func start() -> [Output] {
        [register(.playbackStatusChanged), register(.trackChanged), requestTrack(), requestStatus()]
    }

    /// Asks for the track and the play status again (position drifts while seeking or
    /// buffering, and a missed notification heals here).
    public mutating func refresh() -> [Output] { [requestTrack(), requestStatus()] }

    /// One volume step. Only the press is sent: One UI changes the volume on the
    /// press and again on the release, so a release would make every click two steps.
    public mutating func press(_ key: AVRCP.Key) -> [Output] {
        [.send(frame(AVRCP.CType.control, [AVRCP.panel, AVRCP.Opcode.passthrough.rawValue, key.rawValue, 0]))]
    }

    public mutating func receive(_ data: Data, now: Date = Date()) -> [Output] {
        inbound += data
        var out: [Output] = []
        while let length = AVRCP.frameLength(inbound[...]), length <= inbound.count {
            out += handle(Data(inbound[..<length]), now: now)
            inbound.removeFirst(length)
        }
        // A frame never grows this big: drop garbage instead of waiting forever.
        if inbound.count > Self.attributeLimit { inbound = [] }
        return out
    }

    private mutating func handle(_ data: Data, now: Date) -> [Output] {
        guard let frame = AVRCP.Frame(data), !frame.body.isEmpty else { return [] }
        guard frame.isResponse else { return [answer(frame)] }
        guard let vendor = AVRCP.Vendor(frame), let ctype = AVRCP.CType(rawValue: frame.ctype) else { return [] }
        switch (AVRCP.PDU(rawValue: vendor.pdu), ctype) {
        case (.getElementAttributes, .stable):
            return attributes(vendor)
        case (.getPlayStatus, .stable):
            return playStatus(vendor.parameters, now: now)
        case (.registerNotification, .interim), (.registerNotification, .changed):
            return notification(vendor.parameters, changed: ctype == .changed, now: now)
        case (.registerNotification, .rejected):
            // The phone cancels pending notifications when its addressed player changes
            // (error 0x16): register again and read everything anew.
            guard vendor.parameters.first == 0x16 else { return [] }
            return [register(.playbackStatusChanged), register(.trackChanged), requestTrack(), requestStatus()]
        default:
            return []
        }
    }

    // MARK: Responses

    private mutating func attributes(_ vendor: AVRCP.Vendor) -> [Output] {
        let type = AVRCP.PacketType(rawValue: vendor.packetType) ?? .single
        switch type {
        case .start, .continue:
            pendingAttributes = (type == .start ? [] : pendingAttributes) + vendor.parameters
            guard pendingAttributes.count <= Self.attributeLimit else { pendingAttributes = []; return [] }
            return [.send(vendorFrame(.control, .requestContinuingResponse, [AVRCP.PDU.getElementAttributes.rawValue]))]
        case .end, .single:
            let parameters = type == .end ? pendingAttributes + vendor.parameters : vendor.parameters
            pendingAttributes = []
            let values = AVRCP.attributes(parameters)
            var next = nowPlaying
            next.title = values[AVRCP.Attribute.title.rawValue] ?? ""
            next.artist = values[AVRCP.Attribute.artist.rawValue] ?? ""
            next.album = values[AVRCP.Attribute.album.rawValue] ?? ""
            let ms = values[AVRCP.Attribute.duration.rawValue].flatMap(Double.init) ?? 0
            next.duration = ms > 0 ? ms / 1000 : nil
            return update(next)
        }
    }

    private mutating func playStatus(_ p: [UInt8], now: Date) -> [Output] {
        guard p.count >= 9 else { return [] }
        let length = AVRCP.uint32(p[0..<4]), position = AVRCP.uint32(p[4..<8])
        var next = nowPlaying
        if length != 0, length != .max { next.duration = Double(length) / 1000 }
        next.position = position == .max ? nil : Double(position) / 1000
        next.positionDate = now
        next.status = AVRCP.Status(rawValue: p[8]) ?? .error
        return update(next)
    }

    private mutating func notification(_ p: [UInt8], changed: Bool, now: Date) -> [Output] {
        guard let id = p.first, let event = AVRCP.Event(rawValue: id) else { return [] }
        var out: [Output] = []
        switch event {
        case .playbackStatusChanged:
            if p.count >= 2, let status = AVRCP.Status(rawValue: p[1]), status != nowPlaying.status {
                var next = nowPlaying
                // Keep the position where it got to before the change.
                next.position = nowPlaying.position(at: now)
                next.positionDate = now
                next.status = status
                out += update(next)
            }
            if changed { out += [register(.playbackStatusChanged), requestStatus()] }
        case .trackChanged:
            if changed { out += [register(.trackChanged), requestTrack(), requestStatus()] }
        }
        return out
    }

    private mutating func update(_ next: NowPlaying) -> [Output] {
        guard next != nowPlaying else { return [] }
        nowPlaying = next
        return [.changed(next)]
    }

    /// The phone asks this Mac too (for instance to follow its volume): this is
    /// not a target, so every command is answered "not implemented".
    private func answer(_ command: AVRCP.Frame) -> Output {
        var body = command.body
        body[0] = AVRCP.CType.notImplemented.rawValue
        return .send(AVRCP.Frame(label: command.label, isResponse: true, body: body).bytes)
    }

    // MARK: Commands

    private mutating func register(_ event: AVRCP.Event) -> Output {
        .send(vendorFrame(.notify, .registerNotification, [event.rawValue, 0, 0, 0, 0]))
    }

    private mutating func requestTrack() -> Output {
        // Element 0 (now playing), then the attributes wanted.
        let wanted: [AVRCP.Attribute] = [.title, .artist, .album, .duration]
        var p = [UInt8](repeating: 0, count: 8) + [UInt8(wanted.count)]
        for attribute in wanted { p += withUnsafeBytes(of: attribute.rawValue.bigEndian, Array.init) }
        return .send(vendorFrame(.status, .getElementAttributes, p))
    }

    private mutating func requestStatus() -> Output {
        .send(vendorFrame(.status, .getPlayStatus, []))
    }

    private mutating func vendorFrame(_ ctype: AVRCP.CType, _ pdu: AVRCP.PDU, _ parameters: [UInt8]) -> Data {
        frame(ctype, Array(AVRCP.Vendor(pdu: pdu.rawValue, parameters: parameters).body(ctype).dropFirst()))
    }

    private mutating func frame(_ ctype: AVRCP.CType, _ rest: [UInt8]) -> Data {
        label = (label + 1) & 0x0F
        return AVRCP.Frame(label: label, isResponse: false, body: [ctype.rawValue] + rest).bytes
    }
}
