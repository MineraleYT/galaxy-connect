import Foundation
import Crypto

// Texts on other devices (CMC message sync). Texts don't go over SIP: a secondary device posts
// an outgoing text to Samsung's Network Message Store (NMS) and the phone sends the real SMS; the
// phone posts incoming texts there too. Formats observed on a Galaxy Tab: see
// Research/README.md, "Texts on other devices".

/// One text in Samsung's message store.
public struct TextMessage: Sendable, Equatable {
    public enum Direction: String, Sendable { case incoming = "IN", outgoing = "OUT" }

    public let resourceURL: URL?
    public let correlationTag: String
    public let direction: Direction?
    /// `pager-message` for SMS, `multimedia-message` for MMS.
    public let context: String
    public let from: [String]
    public let to: [String]
    public let text: String
    public let date: Date?
    public let flags: [String]
}

/// Requests and answers of the message store, without any network.
public enum TextStore {
    /// The store's base URL from `nms_address` (a host, or `https://host` with no path).
    public static func serverURL(_ address: String) -> URL? {
        let trimmed = address.trimmingCharacters(in: .whitespaces)
        let full = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: full), url.scheme == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.path.isEmpty || url.path == "/",
              url.port == nil || url.port == 443 else { return nil }
        return URL(string: "https://" + host)
    }

    /// `box:<line id>`: the line's mailbox. Line ids are hex, `_` and letters.
    static func box(_ lineID: String) -> String? {
        guard !lineID.isEmpty, lineID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else {
            return nil
        }
        return "box:" + lineID
    }

    public static func objectsURL(server: URL, lineID: String) -> URL? {
        box(lineID).flatMap { URL(string: server.absoluteString + "/nms/v1/msgstore/" + $0 + "/objects") }
    }

    public static func searchURL(server: URL, lineID: String) -> URL? {
        box(lineID).flatMap { URL(string: server.absoluteString + "/nms/v2/msgstore/" + $0 + "/objects/operations/search") }
    }

    /// A random 16-hex-digit tag, as Samsung Messages makes them.
    public static func newCorrelationTag() -> String {
        (0..<8).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    /// `2026-12-12T10:24:11.760Z`, as the store writes dates.
    static let dateFormat = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    /// Milliseconds rounded: the format style truncates them (.760 printed .759).
    static func string(_ date: Date) -> String {
        let millis = Int64((date.timeIntervalSince1970 * 1000).rounded())
        let (seconds, rest) = millis.quotientAndRemainder(dividingBy: 1000)
        let whole = Date.ISO8601FormatStyle().format(Date(timeIntervalSince1970: Double(seconds)))
        return String(whole.dropLast()) + String(format: ".%03dZ", Int(rest))
    }

    static func date(_ string: String) -> Date? {
        (try? dateFormat.parse(string)) ?? (try? Date.ISO8601FormatStyle().parse(string))
    }

    /// Body that asks the phone to send `text` to `recipient` as an SMS.
    public static func outgoing(text: String, to recipient: String, from line: String?, deviceID: String,
                                date: Date, correlationTag: String) -> [String: Any] {
        let stamp = string(date)
        var attributes: [[String: Any]] = [
            ["name": "Date", "value": [stamp]],
            ["name": "DeviceId", "value": [deviceID]],
            ["name": "Direction", "value": ["OUT"]],
            ["name": "Message-Context", "value": ["pager-message"]],
            ["name": "NotificationStatus", "value": ["3"]],
            ["name": "SdSimIndex", "value": ["0"]],
            ["name": "SimIndex", "value": ["-1"]],
            ["name": "TextContent", "value": [text]],
            ["name": "To", "value": [recipient]],
            ["name": "date", "value": [stamp]],
            ["name": "recipientslist", "value": [recipient]],
            ["name": "txtcontent", "value": [text]],
        ]
        if let line { attributes.append(["name": "From", "value": [line]]) }
        return ["object": [
            "correlationTag": correlationTag,
            "flags": ["flag": ["\\Pending"]],
            "attributes": ["attribute": attributes],
        ] as [String: Any]]
    }

    /// Body of a search for messages since `date`, one page of up to 100. Whether a changed flag moves
    /// that date is not known: see `TextSync`.
    public static func search(since date: Date, cursor: String? = nil) -> [String: Any] {
        var selection: [String: Any] = [
            "maxEntries": 100,
            "searchCriteria": [
                "criterion": [
                    ["type": "Date", "value": "minDate=" + string(date)],
                    ["type": "PresetSearch", "name": "ObjectType", "value": "message"],
                ],
                "operator": "And",
            ] as [String: Any],
        ]
        if let cursor, !cursor.isEmpty { selection["fromCursor"] = cursor }
        return ["selectionCriteria": selection]
    }

    /// The messages of a search answer and the cursor of the next page, if any.
    public static func searchResult(_ answer: [String: Any]) -> (messages: [TextMessage], cursor: String?) {
        guard let list = answer["objectList"] as? [String: Any] else { return ([], nil) }
        let objects = list["object"] as? [[String: Any]] ?? []
        let cursor = (list["cursor"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return (objects.compactMap(message), cursor)
    }

    /// A message object, bare or wrapped in `{"object": …}`.
    public static func message(_ object: [String: Any]) -> TextMessage? {
        let body = object["object"] as? [String: Any] ?? object
        guard let list = (body["attributes"] as? [String: Any])?["attribute"] as? [[String: Any]] else { return nil }
        var values: [String: [String]] = [:]
        for entry in list {
            guard let name = entry["name"] as? String else { continue }
            switch entry["value"] {
            case let array as [Any]: values[name] = array.compactMap { $0 as? String }
            case let single as String: values[name] = [single]
            default: break
            }
        }
        func first(_ name: String) -> String? { values[name]?.first(where: { !$0.isEmpty }) }
        return TextMessage(
            resourceURL: (body["resourceURL"] as? String).flatMap(URL.init(string:)),
            correlationTag: body["correlationTag"] as? String ?? "",
            direction: first("Direction").flatMap(TextMessage.Direction.init(rawValue:)),
            context: first("Message-Context") ?? "",
            from: (values["From"] ?? []).filter { !$0.isEmpty },
            to: (values["To"] ?? []).filter { !$0.isEmpty },
            text: first("TextContent") ?? "",
            date: first("Date").flatMap(date),
            flags: ((body["flags"] as? [String: Any])?["flag"] as? [String]) ?? [])
    }
}

/// The device of this Mac that texts go through, and the line's message store.
public struct TextDeviceContext: Sendable {
    public let calling: CallingAccountContext
    public let deviceID: String
    public let server: URL

    /// This Mac's own device. Nil when the line has no message store.
    public init?(calling: CallingAccountContext) {
        guard let server = calling.nmsServer else { return nil }
        self.init(calling: calling, deviceID: calling.deviceID, server: server)
    }

    init(calling: CallingAccountContext, deviceID: String, server: URL) {
        self.calling = calling
        self.deviceID = deviceID
        self.server = server
    }

    /// The calling headers, with this device as `X-Device-ID` (as the tablet sends them).
    var headers: [String: String] {
        var headers = calling.headers
        headers["Auth-Device-Id"] = nil
        headers["X-Device-ID"] = deviceID
        return headers
    }
}

#if DEBUG
// Research only (tools/textprobe): a device of its own, never this Mac's, for trying the protocol
// without touching the app's enrollment.
extension CallingAccountContext {
    /// A device id for research, separate from this Mac's own: `pc_` and 32 hex digits.
    public func probeDeviceID(suffix: String) -> String {
        "pc_" + Self.uuid5(installationID + userID + suffix).replacingOccurrences(of: "-", with: "")
    }
}

extension SamsungAccount {
    /// Research tool only: enrolls (POST) or updates (PUT) a device of its own, `suffix`'s, for `services`.
    /// Never this Mac's own device, which the app's lease manages.
    public func enrollProbeDevice(suffix: String, deviceName: String, services: Set<CMCService>,
                                  status: Status = { _ in }) async throws -> TextDeviceContext {
        let calling = try await callingContext(status: status)
        guard let server = calling.nmsServer else {
            throw GalaxyError.rejected("Samsung non ha indicato un archivio messaggi per questa linea.")
        }
        let id = calling.probeDeviceID(suffix: suffix)
        precondition(id != calling.deviceID)
        let body = calling.enrollment(deviceID: id, serial: CallingAccountContext.uuid5(calling.installationID + id),
                                      deviceName: deviceName, services: services)
        var headers = calling.headers
        headers["Auth-Device-Id"] = id
        let answer: [String: Any]
        if calling.deviceIDs.contains(id) {
            status("Aggiorno il dispositivo di prova (PUT)…")
            answer = try await json(calling.devicesURL.appendingPathComponent(id), body: body, headers: headers, method: "PUT")
        } else {
            status("Registro il dispositivo di prova…")
            answer = try await json(calling.devicesURL, body: body, headers: calling.headers)
        }
        guard answer.isEmpty || (answer["response"] as? [String: Any])?["result"] as? Bool == true else {
            throw GalaxyError.rejected("Samsung non ha accettato il dispositivo di prova.")
        }
        return TextDeviceContext(calling: calling, deviceID: id, server: server)
    }

    /// Research tool only: the services Samsung lists for `suffix`'s device, nil if it isn't enrolled.
    /// With a nil `suffix`, this Mac's own device (read only).
    public func probeDeviceServices(suffix: String?) async throws -> [String]? {
        let calling = try await callingContext()
        let id = suffix.map(calling.probeDeviceID) ?? calling.deviceID
        let info = try await json(calling.entitlement.appendingPathComponent("1.0/users/\(calling.userID)"), headers: calling.headers)
        let devices = (info["line"] as? [[String: Any]])?.first?["device"] as? [[String: Any]] ?? []
        guard let device = devices.first(where: { $0["device_id"] as? String == id }) else { return nil }
        return device["active_services"] as? [String] ?? []
    }

    /// Research tool only: removes `suffix`'s device. Only that id is ever removed.
    public func removeProbeDevice(suffix: String) async throws {
        let calling = try await callingContext()
        let id = calling.probeDeviceID(suffix: suffix)
        precondition(id != calling.deviceID)
        var headers = calling.headers
        headers["Auth-Device-Id"] = id
        do {
            _ = try await json(calling.devicesURL.appendingPathComponent(id), headers: headers, method: "DELETE")
        } catch let error as SamsungHTTPError where error.status == 404 {}
    }
}
#endif

/// A text handed to the store for the phone to send.
public struct SentText: Sendable {
    /// The stored object's URL, when the answer gives it.
    public let resourceURL: URL?
    public let correlationTag: String
    /// The device to use from now on: the one given, or the same with a new token.
    public let device: TextDeviceContext
}

extension SamsungAccount {
    /// Asks the phone to send `text` to `recipient`.
    public func sendText(_ text: String, to recipient: String, from line: String? = nil,
                         in device: TextDeviceContext) async throws -> SentText {
        // One tag for both tries: a refused token means the first was not stored.
        let tag = TextStore.newCorrelationTag(), date = now()
        let (answer, device) = try await withToken(device) { device in
            guard let url = TextStore.objectsURL(server: device.server, lineID: device.calling.lineID) else {
                throw GalaxyError.malformed("Linea non valida per i messaggi.")
            }
            return try await json(url, body: TextStore.outgoing(text: text, to: recipient, from: line, deviceID: device.deviceID,
                                                                date: date, correlationTag: tag), headers: device.headers)
        }
        let url = ((answer["reference"] as? [String: Any])?["resourceURL"] as? String).flatMap(URL.init(string:))
        return SentText(resourceURL: url, correlationTag: tag, device: device)
    }

    /// Messages since `date`, every page, and the device to use from now on.
    public func texts(since date: Date, in device: TextDeviceContext) async throws -> (messages: [TextMessage], device: TextDeviceContext) {
        try await withToken(device) { device in
            guard let url = TextStore.searchURL(server: device.server, lineID: device.calling.lineID) else {
                throw GalaxyError.malformed("Linea non valida per i messaggi.")
            }
            var messages: [TextMessage] = []
            var cursor: String?
            for _ in 0..<20 {
                let answer = try await json(url, body: TextStore.search(since: date, cursor: cursor), headers: device.headers)
                let page = TextStore.searchResult(answer)
                messages += page.messages
                guard let next = page.cursor, next != cursor else { break }
                cursor = next
            }
            return messages
        }
    }

    /// Runs `request` with a valid token: a new one if the current is about to expire, or once if Samsung
    /// refuses it (it can be revoked early).
    private func withToken<T>(_ device: TextDeviceContext, _ request: (TextDeviceContext) async throws -> T)
        async throws -> (T, TextDeviceContext) {
        var device = device
        if let cached = phoneToken, cached.access == device.calling.headers["Access-Token"], cached.expires <= now().addingTimeInterval(120) {
            device = try await renewed(device)
        }
        do {
            return (try await request(device), device)
        } catch let error as SamsungHTTPError where CallingTokenPolicy.shouldRetryWithNewToken(status: error.status) {
            forgetCallingToken(of: device.calling)
            device = try await renewed(device)
            return (try await request(device), device)
        }
    }

    private func renewed(_ device: TextDeviceContext) async throws -> TextDeviceContext {
        let calling = try await callingContext()
        guard calling.userID == device.calling.userID else { throw GalaxyError.rejected("L'account Samsung è cambiato.") }
        guard let server = calling.nmsServer else { throw GalaxyError.rejected("Samsung non ha indicato un archivio messaggi per questa linea.") }
        return TextDeviceContext(calling: calling, deviceID: device.deviceID, server: server)
    }
}
