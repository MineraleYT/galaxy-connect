import Crypto
import Foundation

/// Reads the whole contact list of a phone: the client side of Bluetooth's Phone Book Access Profile
/// (PBAP), which is OBEX over an RFCOMM channel. Bytes in, bytes out: the owner runs the channel.
///
/// Requests go out one at a time, each after the answer to the previous one. Only names and numbers are asked for.
public struct PhoneBookSession {
    public enum Failure: Error, Equatable, Sendable {
        /// The person refused access to the contacts on the phone, or didn't answer in time: the phone doesn't tell which.
        case refused
        /// The phone hasn't been unlocked since it started.
        case locked
        /// An answer that makes no sense, or another error code.
        case unexpected(UInt8)
    }

    public enum Output: Equatable, Sendable {
        case send(Data)
        /// The contacts as vCards (`VCard.contacts`). The channel can be closed.
        case finished(Data)
        case failed(Failure)
    }

    private enum Step { case idle, connecting, reading, over }

    /// Identifies PBAP among the services that use OBEX.
    static let target = Data([0x79, 0x61, 0x35, 0xF0, 0xF0, 0xC5, 0x11, 0xD8, 0x09, 0x66, 0x08, 0x00, 0x20, 0x0C, 0x9A, 0x66])
    /// The largest packet this side takes. Android sends 8 KB at most.
    private static let packetSize: UInt16 = 0x2000
    /// Far more than names and numbers need: what goes over it is not a contact list.
    static let maximumSize = 32 * 1024 * 1024

    private var step = Step.idle
    private var received = Data()
    private var cards = Data()
    private var connectionID: Data?

    public init() {}

    /// The first request.
    public mutating func start() -> Data {
        step = .connecting
        return Self.packet(0x80, Data([0x10, 0x00]) + Self.bytes(Self.packetSize) + Self.header(0x46, Self.target))
    }

    /// Bytes from the phone, however they were split.
    public mutating func receive(_ data: Data) -> [Output] {
        guard step == .connecting || step == .reading else { return [] }
        received.append(data)
        var outputs: [Output] = []
        while received.count >= 3, step != .over {
            let bytes = [UInt8](received.prefix(3))
            let length = Int(bytes[1]) << 8 | Int(bytes[2])
            guard length >= 3 else { return outputs + [fail(.unexpected(bytes[0]))] }
            guard received.count >= length else { break }
            let body = Data(received.dropFirst(3).prefix(length - 3))
            received = Data(received.dropFirst(length))
            outputs += handle(code: bytes[0], body)
        }
        return outputs
    }

    private mutating func handle(code: UInt8, _ body: Data) -> [Output] {
        if step == .connecting {
            // Version, flags and the phone's packet size come before the headers.
            guard code == 0xA0, body.count >= 4, let headers = Self.headers(Data(body.dropFirst(4))) else {
                return [fail([0xC1, 0xC3, 0xD3].contains(code) ? .refused : .unexpected(code))]
            }
            connectionID = headers.first { $0.id == 0xCB }?.value
            step = .reading
            return [.send(get(Self.request))]
        }
        guard code == 0x90 || code == 0xA0, let headers = Self.headers(body) else {
            return [fail(code == 0xD3 ? .locked : .unexpected(code))]
        }
        for header in headers where header.id == 0x48 || header.id == 0x49 { cards.append(header.value) }
        guard cards.count <= Self.maximumSize else { return [fail(.unexpected(code))] }
        if code == 0x90 { return [.send(get(Data()))] }
        step = .over
        defer { cards = Data() }
        return [.finished(cards)]
    }

    private mutating func fail(_ failure: Failure) -> Output {
        step = .over
        received = Data()
        cards = Data()
        return .failed(failure)
    }

    /// A GET, whole in one packet; without headers it asks for the next part of the answer.
    private func get(_ headers: Data) -> Data {
        Self.packet(0x83, (connectionID.map { Data([0xCB]) + $0 } ?? Data()) + headers)
    }

    /// The phone's main contact list as vCard 3.0.
    private static let request: Data = {
        let name = Data("telecom/pb.vcf\0".utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] })
        // Version, FN, N, TEL and ORG (bits 0, 1, 2, 7, 16).
        let properties = Data([0x06, 8, 0, 0, 0, 0, 0, 0x01, 0x00, 0x87])
        let format = Data([0x07, 1, 1])
        let everyone = Data([0x04, 2, 0xFF, 0xFF])
        let withoutOwner = Data([0x05, 2, 0, 1]) // entry 0 is the phone's own number
        return header(0x01, name) + header(0x42, Data("x-bt/phonebook\0".utf8)) + header(0x4C, properties + format + everyone + withoutOwner)
    }()

    // MARK: OBEX packets

    private static func bytes(_ value: UInt16) -> Data { Data([UInt8(value >> 8), UInt8(value & 0xFF)]) }

    static func packet(_ code: UInt8, _ body: Data) -> Data { Data([code]) + bytes(UInt16(body.count + 3)) + body }

    /// A header with a length (text or bytes).
    static func header(_ id: UInt8, _ value: Data) -> Data { Data([id]) + bytes(UInt16(value.count + 3)) + value }

    /// The two top bits of a header's id tell its size. Nil when they don't add up.
    private static func headers(_ data: Data) -> [(id: UInt8, value: Data)]? {
        let bytes = [UInt8](data)
        var result: [(UInt8, Data)] = []
        var index = 0
        while index < bytes.count {
            let id = bytes[index]
            let start: Int, end: Int
            switch id >> 6 {
            case 0, 1:
                guard index + 3 <= bytes.count else { return nil }
                start = index + 3
                end = index + (Int(bytes[index + 1]) << 8 | Int(bytes[index + 2]))
            case 2:
                (start, end) = (index + 1, index + 2)
            default:
                (start, end) = (index + 1, index + 5)
            }
            guard start <= end, end <= bytes.count else { return nil }
            result.append((id, Data(bytes[start..<end])))
            index = end
        }
        return result
    }
}

/// Asks a phone which RFCOMM channel its contacts are on: one Bluetooth service discovery (SDP) request over
/// L2CAP. `IOBluetoothDevice.performSDPQuery` can't: it never answers while only a BLE link is up.
public struct PhoneBookSearch {
    public enum Answer: Equatable, Sendable {
        case channel(UInt8)
        /// The phone doesn't offer its contacts.
        case none
    }

    /// The L2CAP channel (PSM) of every device's service list.
    public static let psm: UInt16 = 1

    /// Protocols (attribute 4) of the services of class `0x112F`, in 512 bytes at most.
    public static let request = Data([0x06, 0, 1, 0, 13, 0x35, 3, 0x19, 0x11, 0x2F, 0x02, 0x00, 0x35, 3, 0x09, 0, 4, 0])

    private var received = Data()

    public init() {}

    /// Nil until the answer is whole.
    public mutating func receive(_ data: Data) -> Answer? {
        received.append(data)
        let bytes = [UInt8](received)
        guard bytes.count >= 5 else { return nil }
        let end = 5 + (Int(bytes[3]) << 8 | Int(bytes[4]))
        guard bytes.count >= end else { return nil }
        // RFCOMM (UUID 3) followed by its channel, a one-byte number from 1 to 30.
        let rfcomm: [UInt8] = [0x19, 0, 3, 0x08]
        guard bytes[0] == 0x07, end >= 10 else { return Answer.none }
        for start in 5..<(end - 4) where Array(bytes[start..<start + 4]) == rfcomm && (1...30).contains(bytes[start + 4]) {
            return .channel(bytes[start + 4])
        }
        return Answer.none
    }
}

/// Names and numbers out of vCard 3.0 text.
public enum VCard {
    public static func contacts(from data: Data) -> [ContactDirectory.Contact] {
        var contacts: [ContactDirectory.Contact] = []
        var formatted = "", structured = "", company = "", numbers: [String] = []
        for line in lines(data) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            // "item1.TEL;TYPE=CELL": the group and the parameters don't matter here.
            let parameters = line[..<colon].uppercased().split(separator: ";")
            guard let property = parameters.first?.split(separator: ".").last, !parameters.contains(where: { $0.contains("QUOTED-PRINTABLE") }) else { continue }
            let value = line[line.index(after: colon)...]
            switch property {
            case "BEGIN": (formatted, structured, company, numbers) = ("", "", "", [])
            case "FN": formatted = fields(value).joined(separator: ";")
            case "N":
                // Family; given; middle; prefix; suffix.
                let parts = fields(value) + ["", "", ""]
                structured = [parts[1], parts[2], parts[0]].filter { !$0.isEmpty }.joined(separator: " ")
            case "ORG": company = fields(value).first ?? ""
            case "TEL": numbers.append(fields(value).joined(separator: ";"))
            case "END":
                let name = [formatted, structured, company].first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                if let name, !numbers.isEmpty { contacts.append(.init(id: String(contacts.count), name: name, numbers: numbers)) }
            default: break
            }
        }
        return contacts
    }

    /// A line that starts with a space or a tab goes on from the one before.
    private static func lines(_ data: Data) -> [String] {
        var lines: [[UInt8]] = []
        for part in data.split(separator: 0x0A) {
            let line = part.last == 0x0D ? part.dropLast() : part
            if let first = line.first, first == 0x20 || first == 0x09, !lines.isEmpty {
                lines[lines.count - 1] += line.dropFirst()
            } else {
                lines.append([UInt8](line))
            }
        }
        return lines.map { String(decoding: $0, as: UTF8.self) }
    }

    /// The parts between semicolons, without the backslashes.
    private static func fields(_ value: Substring) -> [String] {
        var fields = [""]
        var escaped = false
        for character in value {
            if escaped {
                fields[fields.count - 1].append(character == "n" || character == "N" ? " " : character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == ";" {
                fields.append("")
            } else {
                fields[fields.count - 1].append(character)
            }
        }
        return fields
    }
}

/// The Mac's copy of a phone's names and numbers.
public struct PhoneBookCopy: Codable, Sendable {
    /// The phone it came from.
    public var device: String
    public var readAt: Date
    public var contacts: [ContactDirectory.Contact]

    public init(device: String, readAt: Date, contacts: [ContactDirectory.Contact]) {
        self.device = device
        self.readAt = readAt
        self.contacts = contacts
    }
}

/// Keeps that copy in a file encrypted with AES-GCM: only who has the key can read it or change it unnoticed.
public struct PhoneBookFile: Sendable {
    let url: URL

    public init(url: URL) { self.url = url }

    public func save(_ copy: PhoneBookCopy, key: SymmetricKey) throws {
        guard let sealed = try AES.GCM.seal(JSONEncoder().encode(copy), using: key).combined else { throw CryptoKitError.incorrectParameterSize }
        let manager = FileManager.default
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try sealed.write(to: url, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #if os(macOS)
        var file = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try file.setResourceValues(values)
        #endif
    }

    /// Nil when there is no file, or it isn't this key's.
    public func load(key: SymmetricKey) -> PhoneBookCopy? {
        guard let sealed = try? Data(contentsOf: url), let box = try? AES.GCM.SealedBox(combined: sealed),
              let data = try? AES.GCM.open(box, using: key) else { return nil }
        return try? JSONDecoder().decode(PhoneBookCopy.self, from: data)
    }

    public func delete() { try? FileManager.default.removeItem(at: url) }
}
