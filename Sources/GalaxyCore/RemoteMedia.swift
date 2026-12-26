import Foundation

/// Remote media: this Mac asks a Galaxy device to take a photo or scan a
/// document with its camera and send the result back (Samsung's "insert from
/// phone"). Handler 10 on the command channel; the device advertises what it
/// supports in resource attribute `0105000B` (bit 1 photo, bit 4 document scan).
///
/// 1. we send command 1 request `{requestId, requestMediaType, returnType}`;
///    the device answers `resultCode` 100 and opens its camera;
/// 2. we open a data channel for handler 10 (handler 100 / command 2, `HI` 10);
/// 3. once the user takes the picture and the channel is up, the device sends
///    command 2 request with `resultCode` 250 and `fileInfo`; we answer 260;
/// 4. on the data channel, per file: command 3 request `{fileName, fileSize}`,
///    then the bytes as chunks; we answer command 3 with 270. After the last
///    file the device closes the channel.
///
/// Command 4 request `{requestId}` cancels (answer 120).
public enum RemoteMedia {
    public static let handler: UInt64 = 10

    public enum Kind: Int, Sendable, CaseIterable {
        case photo = 1
        case documentScan = 4
    }

    enum CommandID {
        static let share: UInt64 = 1
        static let take: UInt64 = 2
        static let file: UInt64 = 3
        static let cancel: UInt64 = 4
    }

    public enum Code {
        public static let accepted = 100
        public static let mediaReady = 250
        public static let ready = 260
        public static let fileReceived = 270
    }

    public struct FileInfo: Codable, Equatable, Sendable {
        public var fileName: String
        public var fileSize: Int
        public var returnType: Int?
    }

    /// A handler 10 message, any command.
    public struct Message: Decodable, Equatable, Sendable {
        public var requestId: Int?
        public var requestMediaType: Int?
        public var returnType: Int?
        public var resultCode: Int?
        public var fileInfo: [FileInfo]?
    }

    public static func request(id: Int, kind: Kind) -> Command {
        command(CommandID.share, .request, ["requestId": id, "requestMediaType": kind.rawValue, "returnType": 1])
    }

    public static func cancel(id: Int) -> Command {
        command(CommandID.cancel, .request, ["requestId": id])
    }

    /// Our answer to the device's "media ready" (command 2 request).
    public static func ready(id: Int, kind: Kind) -> Command {
        command(CommandID.take, .response, ["requestId": id, "requestMediaType": kind.rawValue, "returnType": 1, "resultCode": Code.ready])
    }

    /// Our answer on the data channel once a whole file arrived.
    public static func fileReceived() -> Command {
        command(CommandID.file, .response, ["resultCode": Code.fileReceived])
    }

    public enum Event: Equatable, Sendable {
        /// Command 1 response: 100 means the device opened its camera.
        case answer(code: Int)
        /// Command 2 request: the picture is ready (250) or the device gave up.
        case media(code: Int, files: [FileInfo])
        /// Command 4 response.
        case cancelled(code: Int)
    }

    public static func parse(handler: UInt64, command: Command) -> Event? {
        guard handler == Self.handler,
              let message = try? JSONDecoder().decode(Message.self, from: command.payload) else { return nil }
        let code = message.resultCode ?? 0
        switch (command.id, command.kind) {
        case (CommandID.share, Command.Kind.response.rawValue): return .answer(code: code)
        case (CommandID.take, Command.Kind.request.rawValue): return .media(code: code, files: message.fileInfo ?? [])
        case (CommandID.cancel, Command.Kind.response.rawValue): return .cancelled(code: code)
        default: return nil
        }
    }

    /// The latest requests we cancelled. The device may still answer one of them, and that
    /// answer must not be taken for an answer to the request made since.
    public struct CancelledRequests: Sendable {
        private static let limit = 8
        /// Oldest first.
        private var ids: [Int] = []

        public init() {}

        public mutating func add(_ id: Int) {
            ids = (ids + [id]).suffix(Self.limit)
        }

        /// Whether `command` names one of these requests. It isn't known whether devices repeat
        /// our id, so a command without one, or with any other, must keep working: it never matches.
        public func contains(requestOf command: Command) -> Bool {
            guard let id = (try? JSONDecoder().decode(Message.self, from: command.payload))?.requestId else { return false }
            return ids.contains(id)
        }

        /// A random id for a new request, never one of these.
        public func newID(in range: ClosedRange<Int> = 1...30_000) -> Int {
            var id = Int.random(in: range)
            while ids.contains(id) { id = Int.random(in: range) }
            return id
        }
    }

    /// Why the device refused or stopped.
    public static func reason(_ code: Int) -> String {
        switch code {
        case 102: "Il dispositivo sta già scattando per un'altra richiesta."
        case 103: "Il dispositivo non è riuscito ad aprire la fotocamera."
        case 104: "Sul dispositivo manca un permesso: concedilo nell'avviso che è comparso e riprova."
        case 105: "Il dispositivo non supporta questa richiesta."
        case 110: "Il dispositivo non ha risposto in tempo."
        case 112: "La fotocamera del dispositivo non è disponibile."
        case 120, 201, 202: "Annullato."
        default: "Il dispositivo ha interrotto la richiesta (codice \(code))."
        }
    }

    /// The text of a document scan the user chose to return as text (`remoteMediaScan.txt`).
    public static func text(_ data: Data, name: String) -> String? {
        guard (name as NSString).pathExtension.lowercased() == "txt", fileExtension(of: data) == nil,
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    /// The file type from its first bytes: the device names files like `TEMP1796767968344`.
    public static func fileExtension(of data: Data) -> String? {
        let head = [UInt8](data.prefix(12))
        if head.starts(with: [0xFF, 0xD8, 0xFF]) { return "jpg" }
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if head.starts(with: Array("%PDF".utf8)) { return "pdf" }
        if head.count == 12, Array(head[4..<8]) == Array("ftyp".utf8) {
            let brand = String(decoding: head[8..<12], as: UTF8.self)
            if ["heic", "heix", "mif1", "msf1", "hevc"].contains(brand) { return "heic" }
        }
        return nil
    }

    /// A readable name for a received file: "Foto 2026-12-08 23.12.48.jpg".
    public static func fileName(for data: Data, original: String, kind: Kind, date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        // The device chooses `original`: never let it pick a type that runs when opened.
        let announced = (original as NSString).pathExtension.lowercased()
        let ext = fileExtension(of: data) ?? (["jpg", "png", "heic", "pdf", "txt"].contains(announced) ? announced : "")
        let base = "\(kind == .photo ? "Foto" : "Scansione") \(formatter.string(from: date))"
        // Without an extension the dots of the time would pass for one.
        return ext.isEmpty ? base.replacingOccurrences(of: ".", with: "-") : "\(base).\(ext)"
    }

    static func command(_ id: UInt64, _ kind: Command.Kind, _ object: [String: Int]) -> Command {
        let json = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return Command(id: id, kind: kind, payload: json)
    }
}

/// Receives remote media files on a handler 10 data channel.
public struct RemoteMediaDownload: Sendable {
    public enum Output: Equatable, Sendable {
        case send(Command)
        case file(Data, name: String)
    }

    private var name: String?
    private var expected = 0
    private var buffer = Data()

    public init() {}

    public mutating func receive(_ item: ClipboardData.Item) throws -> [Output] {
        switch item {
        case .command(let command):
            guard command.id == RemoteMedia.CommandID.file, command.kind == Command.Kind.request.rawValue else { return [] }
            let info = try JSONDecoder().decode(RemoteMedia.FileInfo.self, from: command.payload)
            guard info.fileSize > 0, info.fileSize <= ClipboardData.imageLimit else {
                throw GalaxyError.rejected("Il file in arrivo è vuoto o più grande di 32 MB.")
            }
            name = Self.safeName(info.fileName)
            expected = info.fileSize
            buffer = Data()
            return []
        case .chunk(let data):
            guard let name else { throw GalaxyError.malformed("Dati prima dell'intestazione del file.") }
            guard data.count <= expected - buffer.count else { throw GalaxyError.malformed("Il dispositivo ha inviato più dati del previsto.") }
            buffer += data
            guard buffer.count == expected else { return [] }
            let file = buffer
            self.name = nil
            buffer = Data()
            return [.send(RemoteMedia.fileReceived()), .file(file, name: name)]
        }
    }

    /// The last path component, without anything that could leave the folder or hide the file;
    /// `fallback` when nothing usable is left.
    static func safeName(_ raw: String, fallback: String = "foto.jpg") -> String {
        let last = raw.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        let cleaned = last.filter { !$0.isNewline && $0 != ":" }.trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty || cleaned.hasPrefix(".") ? fallback : String(cleaned.prefix(128))
    }
}
