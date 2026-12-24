import Foundation
import Security
import GalaxyCore

// Texts on other devices, tried from the command line. Uses the app's Samsung sign-in (read only,
// macOS asks once to allow it) and a text device of its own, separate from the app's calling one.
//
//   textprobe enroll [calls,texts]   register the probe device for those services (default texts), or update it
//   textprobe services               the services Samsung lists for the probe device
//   textprobe send <number> <text>   ask the phone to send an SMS
//   textprobe poll [minutes]         list texts of the last minutes (default 10), then every 5 s
//   textprobe remove                 unregister the text device

let suffix = "texts-probe"
let deviceName = "Galaxy Connect (prova messaggi)"

/// The app's sign-in, read from its Keychain item. Never written: the app owns it.
struct ReadOnlyKeychain: CredentialStore {
    func load() throws -> SamsungCredentials? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "io.github.mineraleyt.galaxyconnect",
            kSecAttrAccount as String: "samsung-account",
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw NSError(domain: "keychain", code: Int(status))
        }
        return try JSONDecoder().decode(SamsungCredentials.self, from: data)
    }
    func save(_ credentials: SamsungCredentials) throws { print("(sign-in not saved: read-only)") }
    func delete() throws {}
}

struct SessionHTTP: HTTPClient {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if !(200..<300).contains(http.statusCode) {
            let path = request.url?.path.replacingOccurrences(of: #"box:[^/]+"#, with: "box:<line>", options: .regularExpression) ?? ""
            let body = String(decoding: data.prefix(400), as: UTF8.self)
            print("HTTP \(http.statusCode) \(request.httpMethod ?? "") \(path): \(body)")
        }
        return (data, http)
    }
}

/// `+39…1234` → `+39*****234`.
func mask(_ number: String) -> String {
    guard number.count > 6 else { return "***" }
    return String(number.prefix(3)) + String(repeating: "*", count: number.count - 6) + String(number.suffix(3))
}

func show(_ message: TextMessage) {
    let time = message.date.map { $0.formatted(date: .omitted, time: .standard) } ?? "?"
    let arrow = message.direction == .incoming ? "←" : message.direction == .outgoing ? "→" : "?"
    let party = (message.direction == .incoming ? message.from : message.to).map(mask).joined(separator: ",")
    print("\(time) \(arrow) \(party) [\(message.context)] flags=\(message.flags) \"\(message.text)\"")
}

setlinebuf(stdout)
let account = SamsungAccount(http: SessionHTTP(), store: ReadOnlyKeychain(), deviceName: { deviceName })
let arguments = Array(CommandLine.arguments.dropFirst())
let status: SamsungAccount.Status = { print("· " + $0) }

do {
    switch arguments.first {
    case "enroll":
        let names = arguments.count > 1 ? arguments[1].split(separator: ",").map(String.init) : ["texts"]
        let services = Set(names.compactMap(CMCService.init(rawValue:)))
        let device = try await account.enrollProbeDevice(suffix: suffix, deviceName: deviceName, services: services, status: status)
        print("Probe device \(device.deviceID.prefix(9))…, store \(device.server.host ?? "?")")
    case "services":
        let own = arguments.count > 1 && arguments[1] == "mac"
        print("Services: \(try await account.probeDeviceServices(suffix: own ? nil : suffix).map { "\($0)" } ?? "not enrolled")")
    case "send" where arguments.count >= 3:
        let device = try await account.enrollProbeDevice(suffix: suffix, deviceName: deviceName, services: [.texts], status: status)
        let sent = try await account.sendText(arguments[2...].joined(separator: " "), to: arguments[1], in: device)
        print("Stored: \(sent.resourceURL?.lastPathComponent ?? "no reference")")
    case "send-self" where arguments.count >= 2:
        // The line's own number: the recipient of the latest incoming text.
        let device = try await account.enrollProbeDevice(suffix: suffix, deviceName: deviceName, services: [.texts], status: status)
        let recent = try await account.texts(since: Date().addingTimeInterval(-7 * 86400), in: device).messages
        guard let own = recent.filter({ $0.direction == .incoming }).max(by: { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) })?.to.first else {
            print("No incoming text to learn the line's number from.")
            exit(1)
        }
        print("Sending to the line's own number \(mask(own))")
        let sent = try await account.sendText(arguments[1...].joined(separator: " "), to: own, from: own, in: device)
        print("Stored: \(sent.resourceURL?.lastPathComponent ?? "no reference")")
    case "poll":
        let device = try await account.enrollProbeDevice(suffix: suffix, deviceName: deviceName, services: [.texts], status: status)
        let minutes = arguments.count > 1 ? Double(arguments[1]) ?? 10 : 10
        var since = Date().addingTimeInterval(-minutes * 60)
        var seen = Set<String>()
        while true {
            let started = Date()
            for message in try await account.texts(since: since, in: device).messages {
                let key = (message.resourceURL?.absoluteString ?? message.correlationTag) + message.flags.joined()
                if seen.insert(key).inserted { show(message) }
            }
            since = started.addingTimeInterval(-30)
            try await Task.sleep(for: .seconds(5))
        }
    case "remove":
        try await account.removeProbeDevice(suffix: suffix)
        print("Text device removed.")
    default:
        print("textprobe enroll [calls,texts] | services | send <number> <text> | poll [minutes] | remove")
    }
} catch {
    print("Error: \(error)")
    exit(1)
}
