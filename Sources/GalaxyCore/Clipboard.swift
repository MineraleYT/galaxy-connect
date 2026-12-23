import Foundation

/// Clipboard metadata as Samsung sends it (gzip-compressed JSON).
public struct ClipText: Codable, Equatable, Sendable {
    public var id: String
    public var timestamp: String
    public var type: String
    public var source: String
    public var text: String
    public var html: String?
    public var files: [ClipFile]?

    /// A file announced by a FILE clip (images from the Mac).
    public struct ClipFile: Codable, Equatable, Sendable {
        public var originalUri: String
        public var fileName: String
        public var fileLength: Int
        public var needUriList: Bool
    }

    public init(text: String, html: String? = nil, source: BluetoothAddress, millis: Int64) {
        id = String(millis)
        timestamp = id
        type = html == nil ? "TEXT" : "HTML"
        self.source = source.description
        self.text = text
        self.html = html
    }

    public init(file: ClipFile, source: BluetoothAddress, millis: Int64) {
        id = String(millis)
        timestamp = id
        type = "FILE"
        self.source = source.description
        text = ""
        files = [file]
    }

    enum CodingKeys: String, CodingKey { case id, timestamp, type, source, text, html, files }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        timestamp = try c.decodeIfPresent(String.self, forKey: .timestamp) ?? id
        type = try c.decode(String.self, forKey: .type)
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        html = try c.decodeIfPresent(String.self, forKey: .html)
        files = try c.decodeIfPresent([ClipFile].self, forKey: .files)
    }

    public var isText: Bool { type == "TEXT" || type == "HTML" }
}

/// The extended context (CommandPacket field 4). Same envelope as a decoded
/// advertisement: bytes 14/15 locate a list of LTV items.
public enum ClipContext {
    public struct Event: Equatable, Sendable {
        public let sequence: UInt8
        /// 1 text, 2 html, 3 uri, 4 image, 5 other.
        public let kind: UInt8
        public let flags: UInt8
    }

    /// Builds the context sent with every outgoing command.
    /// `extras` are further LTV items, e.g. `DeviceResources.contextItems`.
    public static func make(local: BluetoothAddress, event: Event?, contextSequence: UInt8, extras: [UInt8] = []) -> Data {
        var ltv: [UInt8] = [0x51, 0, 0, 10, 7, 5]
        if let event { ltv += [0x42, 2, event.sequence, event.kind, event.flags] }
        ltv += [0x44, contextSequence & 63] + local.bytes[3...]
        ltv += extras
        let header: [UInt8] = [2, 24, 0, 0, 0x65] + [UInt8](repeating: 0, count: 8) + [0x21, 16, UInt8(ltv.count)]
        return Data(header + ltv)
    }

    /// Extracts the copy event, if any.
    public static func event(in data: Data) throws -> Event? {
        let raw = [UInt8](data)
        guard raw.count >= 16, raw[13] & 0x0F == 1 else { return nil }
        let start = Int(raw[14]), length = Int(raw[15])
        guard start <= raw.count, length <= raw.count - start else { throw GalaxyError.malformed("Invalid clipboard context.") }
        var i = start
        while i < start + length {
            let count = Int(raw[i] >> 4), tag = raw[i] & 0x0F
            i += 1
            guard count <= start + length - i else { throw GalaxyError.malformed("Truncated clipboard context.") }
            if tag == 2, count == 4, raw[i] == 2, (1...5).contains(raw[i + 2]) {
                return Event(sequence: raw[i + 1], kind: raw[i + 2], flags: raw[i + 3])
            }
            i += count
        }
        return nil
    }
}

/// Command ids on handler 2 (clipboard) and 100 (communication).
enum ClipCommand {
    static let getClip: UInt64 = 1
    static let metadata: UInt64 = 4
    static let openChannel: UInt64 = 6
    static let metadataPush: UInt64 = 7
    static let announce: UInt64 = 255

    enum Result {
        static let inline: UInt8 = 8
        static let viaDataChannel: UInt8 = 7
        static let unavailable: UInt8 = 9
        static let noClip: UInt8 = 4
    }
}

enum Communication {
    static let tcpOffer: UInt64 = 1
    static let dataChannel: UInt64 = 2
    static let keepAlive: UInt64 = 3
    static let ping6: UInt64 = 6
    static let ping9: UInt64 = 9
}

/// Text clipboard exchange as a pure state machine: feed it incoming
/// commands and local copies, send the commands it returns.
/// Images and large metadata (> 20 KiB, Wi-Fi data channel) come later.
public struct ClipboardEngine: Sendable {
    public enum Output: Equatable, Sendable {
        case send(CommandPacket.Handler, Command)
        case received(ClipText)
        /// The phone copied something this engine cannot fetch yet (file, large text).
        case unsupported(kind: UInt8)
        /// The phone agreed to send an image: open a data channel for `sequence`.
        case openImageChannel(sequence: UInt8)
        /// The phone refused the data channel (3 = no shared network).
        case channelRefused(code: Int)
        /// The phone offers to move commands to Wi-Fi (handler 100 / command 1). Reply with `WifiOffer.reply`.
        case handoverOffer(channel: String?, endpoints: [WifiOffer.Endpoint])
        /// The phone wants our image: set up the clipboard core session, then call `imageSession(ready:)`.
        case prepareImageSession(sequence: UInt8)
        /// The phone opened a data channel request for our image: connect to it and upload `data`.
        /// Reply to the request with `WifiOffer.reply` (handler 100, command 2, response).
        case uploadChannel(channel: String, endpoints: [WifiOffer.Endpoint], sequence: UInt8, data: Data)

        /// Whether this is part of clipboard sharing, or keeps the link working without it.
        public var isClipboard: Bool {
            switch self {
            case .send(.communication, _), .handoverOffer: false
            default: true
            }
        }
    }

    public static let inlineLimit = 20_480
    /// A remote event arriving this soon after a local copy is our own echo.
    static let echoWindow: TimeInterval = 2
    /// Advertisements were seen up to 8 s behind the commands.
    static let advertisementLag: TimeInterval = 10
    /// The phone shows its latest copy for about 3 minutes, then none. Kept shorter, to be sure.
    static let eventLifetime: TimeInterval = 150

    public let local: BluetoothAddress
    public private(set) var localSequence: UInt8
    public private(set) var contextSequence: UInt8
    /// Extra LTV items sent in every context (see `DeviceResources.contextItems`).
    public var contextExtras: [UInt8] = []
    private var localClip: (sequence: UInt8, kind: UInt8, compressed: Data)?
    /// Copy events already handled. The phone repeats older events (BLE
    /// advertisements lag behind commands), so one "last" value is not enough.
    private var handled: [UInt8] = []
    /// Metadata requests still waiting for an answer.
    private var pendingRemote: Set<UInt8> = []
    private var suppressed: UInt8?
    private var publishedAt = Date.distantPast
    private var lastRemoteID: String?
    private var lastRemoteText: String?
    private var waitingImage: UInt8?
    private var localImage: (sequence: UInt8, data: Data, name: String)?
    private var pendingUpload: (sequence: UInt8, data: Data)?

    public init(local: BluetoothAddress, localSequence: UInt8 = 1, contextSequence: UInt8 = 31) {
        self.local = local
        self.localSequence = localSequence
        self.contextSequence = contextSequence
    }

    /// Commands to send right after authentication.
    public static let opening: [Output] = [
        .send(.communication, Command(id: Communication.keepAlive, kind: .request, payload: Data([1]))),
        .send(.communication, Command(id: Communication.ping9, kind: .request)),
    ]

    /// Context to attach to the next outgoing packet. Advances the context counter.
    public mutating func nextContext() -> Data {
        contextSequence = contextSequence >= 62 ? 1 : contextSequence + 1
        let event = localClip.map {
            ClipContext.Event(sequence: $0.sequence, kind: $0.kind, flags: $0.compressed.count >= Self.inlineLimit ? 6 : 2)
        }
        return ClipContext.make(local: local, event: event, contextSequence: contextSequence, extras: contextExtras)
    }

    /// The Mac copied text. Returns the announcement, or nothing if this is
    /// the text we just received from the phone (pasteboard echo).
    public mutating func copied(text: String, html: String? = nil, now: Date = Date()) throws -> [Output] {
        if let remote = lastRemoteText, remote == text {
            lastRemoteText = nil
            return []
        }
        lastRemoteText = nil
        let (kind, compressed) = try Self.metadata(text: text, html: html, source: local, millis: Int64(now.timeIntervalSince1970 * 1000))
        localSequence = localSequence >= 254 ? 1 : localSequence + 1
        localClip = (localSequence, kind, compressed)
        // Up to 32 MB that nothing will ask for again.
        localImage = nil
        publishedAt = now
        pendingRemote = []
        return [.send(.clipboard, Command(id: ClipCommand.announce, kind: .event))]
    }

    /// The clip to serve. Browsers copy far more HTML than text: when the two together are over
    /// `inlineLimit` the phone would get nothing, so the text goes alone if that fits.
    private static func metadata(text: String, html: String?, source: BluetoothAddress, millis: Int64) throws -> (kind: UInt8, compressed: Data) {
        func compress(_ html: String?) throws -> Data {
            try Gzip.compress(JSONEncoder().encode(ClipText(text: text, html: html, source: source, millis: millis)))
        }
        guard let html else { return (1, try compress(nil)) }
        let full = Result { try compress(html) }
        if let data = try? full.get(), data.count < inlineLimit { return (2, data) }
        if let plain = try? compress(nil), plain.count < inlineLimit { return (1, plain) }
        return (2, try full.get())
    }

    /// The Mac copied an image (PNG, JPEG or HEIC bytes, `image.png|jpg|heic`).
    public mutating func copied(image: Data, fileName: String, now: Date = Date()) throws -> [Output] {
        guard KeyboardClip.allowedNames.contains(fileName), !image.isEmpty, image.count <= ClipboardData.imageLimit else {
            throw GalaxyError.rejected("Immagine non supportata.")
        }
        lastRemoteText = nil
        localSequence = localSequence >= 254 ? 1 : localSequence + 1
        let uri = "galaxy-clipboard://" + UUID().uuidString + "/" + fileName
        let clip = ClipText(file: .init(originalUri: uri, fileName: fileName, fileLength: image.count, needUriList: false),
                            source: local, millis: Int64(now.timeIntervalSince1970 * 1000))
        // Kind 4 (image), like phone-to-phone: the phone fetches it eagerly with GET_CLIP.
        localClip = (localSequence, 4, try Gzip.compress(JSONEncoder().encode(clip)))
        localImage = (localSequence, image, fileName)
        pendingUpload = nil
        publishedAt = now
        pendingRemote = []
        return [.send(.clipboard, Command(id: ClipCommand.announce, kind: .event))]
    }

    /// What to do with a copy made on the Mac while the link was down.
    public enum OfflineCopy: Equatable, Sendable {
        case send
        /// The phone copied something too: its copy stays.
        case phoneCopied
        /// The phone may have copied something later and no longer say so.
        case tooOld
    }

    /// Decides from the first contexts the phone sends once linked again; nil when this one does not tell.
    /// `age` is how long ago the Mac's copy was made. Ask before handing the context to `handle` or `observed`.
    public func offlineCopy(madeAgo age: TimeInterval, context: Data, fromAdvertisement: Bool, linkedFor: TimeInterval) -> OfflineCopy? {
        guard !context.isEmpty else { return nil }
        let event = try? ClipContext.event(in: context)
        if let event, event.sequence != 0, !handled.contains(event.sequence) { return .phoneCopied }
        // An advertisement can still be the one from before the latest copy for a few seconds.
        guard !fromAdvertisement || linkedFor >= Self.advertisementLag else { return nil }
        if let event, event.sequence != 0 { return .send }
        return age < Self.eventLifetime ? .send : .tooOld
    }

    /// Answer to `prepareImageSession`.
    public func imageSession(sequence: UInt8, ready: Bool) -> [Output] {
        [.send(.clipboard, Command(id: ClipCommand.openChannel, kind: .response, payload: Data([ready ? 10 : 11])))]
    }

    /// A context seen in a BLE advertisement while connected.
    public mutating func observed(advertisement context: Data, now: Date = Date()) throws -> [Output] {
        try observe(context, fromAdvertisement: true, now: now)
    }

    public mutating func handle(handler: UInt64, command: Command, context: Data, now: Date = Date()) throws -> [Output] {
        var out = try observe(context, fromAdvertisement: false, now: now)

        switch (handler, command.id, command.kind) {
        case (CommandPacket.Handler.communication.rawValue, Communication.ping6, Command.Kind.request.rawValue),
             (CommandPacket.Handler.communication.rawValue, Communication.ping9, Command.Kind.request.rawValue):
            out.append(.send(.communication, Command(id: command.id, kind: .response)))

        case (CommandPacket.Handler.communication.rawValue, Communication.tcpOffer, Command.Kind.request.rawValue):
            if let offer = WifiOffer.parse(command.payload) {
                out.append(.handoverOffer(channel: offer.channel, endpoints: offer.endpoints))
            } else {
                out.append(.send(.communication, Command(id: command.id, kind: .response, payload: WifiOffer.reply(channel: nil, accepted: false))))
            }

        case (CommandPacket.Handler.communication.rawValue, Communication.dataChannel, Command.Kind.request.rawValue):
            // The phone asks us to connect to it for a transfer it wants (our image upload).
            let object = (try? JSONSerialization.jsonObject(with: command.payload)) as? [String: Any]
            let offer = WifiOffer.parse(command.payload)
            if object?["HI"] as? Int == 2, let upload = pendingUpload, let offer, let channel = offer.channel {
                pendingUpload = nil
                out.append(.uploadChannel(channel: channel, endpoints: offer.endpoints, sequence: upload.sequence, data: upload.data))
            } else {
                out.append(.send(.communication, Command(id: command.id, kind: .response,
                                                         payload: WifiOffer.reply(channel: offer?.channel, accepted: false))))
            }

        case (CommandPacket.Handler.clipboard.rawValue, ClipCommand.openChannel, Command.Kind.request.rawValue):
            guard let sequence = command.payload.first else { break }
            if localImage?.sequence == sequence {
                out.append(.prepareImageSession(sequence: sequence))
            } else {
                out += imageSession(sequence: sequence, ready: false)
            }

        case (CommandPacket.Handler.clipboard.rawValue, ClipCommand.metadata, Command.Kind.request.rawValue):
            guard let sequence = command.payload.first else { break }
            if let clip = localClip, clip.sequence == sequence, clip.compressed.count < Self.inlineLimit {
                out.append(.send(.clipboard, Command(id: ClipCommand.metadata, kind: .response,
                                                     payload: Data([sequence, ClipCommand.Result.inline]) + clip.compressed)))
            } else {
                out.append(.send(.clipboard, Command(id: ClipCommand.metadata, kind: .response,
                                                     payload: Data([sequence, ClipCommand.Result.unavailable]))))
            }

        case (CommandPacket.Handler.clipboard.rawValue, ClipCommand.metadata, Command.Kind.response.rawValue):
            let payload = [UInt8](command.payload)
            guard payload.count >= 2, pendingRemote.contains(payload[0]) else { break }
            pendingRemote.remove(payload[0])
            // An answer for an older copy than the latest one seen is outdated.
            guard payload[0] == handled.last else { break }
            switch payload[1] {
            case ClipCommand.Result.inline: out += try receive(Data(payload.dropFirst(2)))
            case ClipCommand.Result.viaDataChannel: out.append(.unsupported(kind: 1))
            default: break
            }

        case (CommandPacket.Handler.clipboard.rawValue, ClipCommand.metadataPush, Command.Kind.event.rawValue):
            out += try receive(command.payload)

        case (CommandPacket.Handler.clipboard.rawValue, ClipCommand.openChannel, Command.Kind.response.rawValue):
            // 10 = the phone prepared its clipboard session; anything else is a refusal.
            guard let sequence = waitingImage else { break }
            waitingImage = nil
            if command.payload.first == 10 {
                out.append(.openImageChannel(sequence: sequence))
            } else {
                out.append(.unsupported(kind: 4))
            }

        case (CommandPacket.Handler.communication.rawValue, Communication.dataChannel, Command.Kind.response.rawValue):
            let object = (try? JSONSerialization.jsonObject(with: command.payload)) as? [String: Any]
            let code = object?["RC"] as? Int ?? -1
            if code != 1 { out.append(.channelRefused(code: code)) }

        case (CommandPacket.Handler.clipboard.rawValue, ClipCommand.getClip, Command.Kind.request.rawValue):
            // GET_CLIP: the keyboard archive inline below 20 KiB, otherwise its
            // length now and the bytes over a data channel the phone opens.
            guard let sequence = command.payload.first else { break }
            guard let image = localImage, image.sequence == sequence else {
                out.append(.send(.clipboard, Command(id: ClipCommand.getClip, kind: .response,
                                                     payload: Data([sequence, ClipCommand.Result.noClip, localSequence]))))
                break
            }
            let archive = KeyboardClip.archive(image: image.data, fileName: image.name, date: now)
            if archive.count < Self.inlineLimit {
                out.append(.send(.clipboard, Command(id: ClipCommand.getClip, kind: .response, payload: Data([sequence, 1]) + archive)))
            } else {
                pendingUpload = (sequence, archive)
                out.append(.send(.clipboard, Command(id: ClipCommand.getClip, kind: .response,
                                                     payload: Data([sequence, ClipCommand.Result.viaDataChannel]) + ClipboardData.length(archive.count))))
            }

        default:
            break
        }
        return out
    }

    private mutating func observe(_ context: Data, fromAdvertisement: Bool, now: Date) throws -> [Output] {
        guard !context.isEmpty, let event = try ClipContext.event(in: context), event.sequence != 0 else { return [] }
        guard !handled.contains(event.sequence) || (fromAdvertisement && suppressed == event.sequence) else { return [] }
        if !handled.contains(event.sequence) { handled = Array((handled + [event.sequence]).suffix(16)) }
        // A command answering our own announcement still carries the phone's
        // older copy event. Ignore it briefly; a real new copy has a new sequence.
        guard fromAdvertisement || now.timeIntervalSince(publishedAt) >= Self.echoWindow else {
            suppressed = event.sequence
            return []
        }
        suppressed = nil
        // The phone has moved on: text it sent earlier is news to it if the Mac copies it again.
        lastRemoteText = nil
        if event.kind == 4 {
            // Image: ask the phone to prepare its clipboard data session.
            waitingImage = event.sequence
            return [.send(.clipboard, Command(id: ClipCommand.openChannel, kind: .request, payload: Data([event.sequence])))]
        }
        guard event.kind <= 2 else { return [.unsupported(kind: event.kind)] }
        pendingRemote.insert(event.sequence)
        return [.send(.clipboard, Command(id: ClipCommand.metadata, kind: .request, payload: Data([event.sequence])))]
    }

    private mutating func receive(_ compressed: Data) throws -> [Output] {
        let clip = try JSONDecoder().decode(ClipText.self, from: Gzip.decompress(compressed))
        guard clip.isText else { return [.unsupported(kind: 3)] }
        guard clip.id != lastRemoteID else { return [] }
        lastRemoteID = clip.id
        lastRemoteText = clip.text
        return [.received(clip)]
    }
}
