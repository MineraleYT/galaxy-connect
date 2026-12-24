import Foundation
import Crypto

/// What the Samsung call services told us about this account: the phone line, its P-CSCF servers and
/// the headers every call request needs. Contains a live access token: never log it.
public struct CallingAccountContext: Sendable, Equatable {
    public let userID: String
    public let installationID: String
    public let lineID: String
    public let primaryID: String
    /// P-CSCF `host:port` entries, in Samsung's order.
    public let servers: [String]
    public let headers: [String: String]
    public let entitlement: URL
    /// Device ids already enrolled on the line (this Mac's own id may be among them).
    public let deviceIDs: [String]
    /// Samsung's message store for texts on other devices (`nms_address`), when the line has one.
    public var nmsServer: URL? = nil

    /// Deterministic per Mac and account, so a leftover enrollment is always recognizable as ours.
    public var deviceID: String { "pc_" + Self.uuid5(installationID + userID).replacingOccurrences(of: "-", with: "") }

    public var devicesURL: URL { entitlement.appendingPathComponent("1.0/users/\(userID)/lines/\(lineID)/devices") }
    public var ownDeviceURL: URL { devicesURL.appendingPathComponent(deviceID) }
    public var isEnrolled: Bool { deviceIDs.contains(deviceID) }

    /// UUIDv5 (SHA-1) in the namespace Samsung's own client uses for its device ids.
    public static func uuid5(_ name: String) -> String {
        let namespace: [UInt8] = [0x7D, 0x51, 0x09, 0xB9, 0x2D, 0x79, 0x5B, 0x72, 0xBE, 0xF6, 0x33, 0xF9, 0x91, 0xE2, 0x1F, 0xCF]
        var hash = Array(Insecure.SHA1.hash(data: Data(namespace) + Data(name.utf8)).prefix(16))
        hash[6] = (hash[6] & 15) | 0x50
        hash[8] = (hash[8] & 63) | 0x80
        let hex = hash.map { String(format: "%02x", $0) }
        return [hex[0..<4], hex[4..<6], hex[6..<8], hex[8..<10], hex[10..<16]].map { $0.joined() }.joined(separator: "-")
    }

    /// Body of the enrollment (POST) or update (PUT) of this Mac as a secondary device for `services`.
    public func enrollment(deviceName: String, services: Set<CMCService> = [.calls]) -> [String: Any] {
        enrollment(deviceID: deviceID, serial: Self.uuid5(installationID), deviceName: deviceName, services: services)
    }

    /// The same body for any device id (the research tool enrolls one of its own).
    func enrollment(deviceID: String, serial: String, deviceName: String, services: Set<CMCService>) -> [String: Any] {
        [
            "account_type": "Samsung Account", "device_id": deviceID, "device_name": deviceName,
            "push_type": "wns", "push_token": "push-token-not-ready", "device_type": "PC", "model_number": "Mac",
            "cmc_version": "2", "include_device_counting": true,
            "active_services": CMCService.allCases.filter(services.contains).flatMap(\.activeServices),
            "device_data": [
                "general_info": ["version": "1.1.03"],
                "device_property": ["network_info": ["serial": serial]],
                "cmc_policy": [
                    "migrate_device": ["value": true], "activation_control": ["value": true],
                    "respective_control": ["value": true], "same_wifi_network": ["value": false],
                    "emergency_call": ["supported": false],
                ],
                "cmc_capability": [
                    "cmc_service_type": ["message_sync": ["supported": services.contains(.texts)], "call_log_sync": ["supported": true],
                                         "call_forking": ["supported": services.contains(.calls)]],
                    "dual_sim_supported": ["supported": true],
                    "contact_sync_mode": ["access_type": 0, "value": 1],
                ],
                "cmc_state": ["cmc_activation_info": [
                    "activation": 1,
                    "call_activation": services.contains(.calls) ? 1 : 0,
                    "message_activation": services.contains(.texts) ? 1 : 0,
                ]],
            ],
        ]
    }
}

/// What this Mac's own device on the line is enrolled for. One device carries both, like a Galaxy Tab:
/// the phone lists it once, with its own switches for calls and texts.
public enum CMCService: String, Sendable, Hashable, CaseIterable {
    case calls, texts

    /// Samsung's names in `active_services`.
    var activeServices: [String] {
        switch self {
        case .calls: ["callforking", "calllogv2"]
        case .texts: ["message", "msglogv2"]
        }
    }
}

/// Private record of an enrollment that still has to be removed. If the app dies mid-call, the next
/// start finds it and deletes only this Mac's own device. Holds a device id and a URL, no secrets.
public protocol CallingJournal: Sendable {
    func load() throws -> Data?
    func save(_ data: Data) throws
    func delete() throws
}

/// Journal in a single file readable by this user only.
public struct FileCallingJournal: CallingJournal {
    public let url: URL

    public init(url: URL) { self.url = url }

    public func load() throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        guard data.count <= 4096 else { throw GalaxyError.malformed("Il registro delle chiamate non è valido.") }
        return data
    }

    public func save(_ data: Data) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public func delete() throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }
}

public enum CallingTokenPolicy {
    /// A rejected call token is minted again once; anything else is a real failure.
    public static func shouldRetryWithNewToken(status: Int) -> Bool { status == 401 || status == 403 }
}

extension SamsungAccount {
    /// Samsung Phone's OAuth client. It rejects the `offline.access` scope our own client asks for.
    static let phoneClient = "8f9l37bswj"

    /// Forgets the cached Phone token so the next call mints a new one.
    public func invalidateCallingToken() { phoneToken = nil }

    /// Talks to Samsung's account, entitlement and device-configuration services (read only).
    public func callingContext(status: Status = { _ in }, forceRefresh: Bool = false) async throws -> CallingAccountContext {
        guard let account = try store.load() else { throw GalaxyError.rejected("Accedi con Samsung.") }
        guard let user = account.userID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
            throw GalaxyError.malformed("Account Samsung non valido per le chiamate.")
        }
        if forceRefresh { phoneToken = nil }
        if let cached = phoneToken,
           cached.user == account.userID, cached.device == account.deviceID, cached.expires > now().addingTimeInterval(120) {
            do {
                return try await fetchCallingContext(account: account, user: user, token: cached.access)
            } catch let error as SamsungHTTPError where CallingTokenPolicy.shouldRetryWithNewToken(status: error.status) {
                phoneToken = nil
            }
        }
        let token = try await authorizePhone(account, status: status)
        return try await fetchCallingContext(account: account, user: user, token: token)
    }

    private func authorizePhone(_ account: SamsungCredentials, status: Status) async throws -> String {
        status("Chiedo a Samsung l'autorizzazione per le chiamate…")
        // No scope: the Phone client has its own registered defaults and refuses offline.access.
        let token = try await authorize(client: Self.phoneClient, scope: nil, account: account,
                                        refusal: "Samsung Phone richiede un'autorizzazione aggiuntiva: nessun dispositivo è stato registrato.")
        guard let access = token["access_token"] as? String, !access.isEmpty else {
            throw GalaxyError.rejected("Samsung non ha rilasciato l'autorizzazione per le chiamate.")
        }
        phoneToken = (access, tokenExpiry(token), account.userID, account.deviceID)
        return access
    }

    private func fetchCallingContext(account: SamsungCredentials, user: String, token: String) async throws -> CallingAccountContext {
        guard let authHost = URL(string: account.authServer)?.host else { throw GalaxyError.malformed("Server account non valido.") }
        let appID = Self.phoneClient
        let headers = [
            "Access-Token": token, "Auth-Server-Url": authHost, "Auth-Device-Id": account.deviceID,
            "x-osp-clientosversion": "macOS", "x-osp-clientmodel": "Mac", "x-osp-appId": appID,
            "x-osp-packagename": "com.samsung.android.mdecservice", "x-osp-packageversion": "1.0.0",
        ]
        let local = try await json(URL(string: "https://acs.samsungmdec.com/1.0/users/\(user)/localacsaddress")!, headers: headers)
        guard let name = local["local_acs_address"] as? String, !name.contains("/"), let server = URL(string: "https://" + name) else {
            throw GalaxyError.malformed("Samsung ha indicato un servizio chiamate non valido.")
        }
        let entitlement = try await json(server.appendingPathComponent("1.0/defaultentitlementserveraddress"), headers: headers)
        guard let address = entitlement["entitlement_server_address"] as? String, let es = URL(string: address) else {
            throw GalaxyError.rejected("Samsung non ha indicato un servizio account per le chiamate.")
        }
        let info = try await json(es.appendingPathComponent("1.0/users/\(user)"), headers: headers)
        let lines = info["line"] as? [[String: Any]] ?? []
        guard lines.count == 1, let line = lines.first, let id = line["line_id"] as? String, !id.isEmpty, !id.contains("/") else {
            throw GalaxyError.rejected("Per le chiamate serve esattamente una linea telefonica selezionata.")
        }
        let devices = line["device"] as? [[String: Any]] ?? []
        guard let primary = devices.first(where: { $0["device_type"] as? String == "Phone" }),
              let identifier = primary["device_id"] as? String, !identifier.isEmpty else {
            throw GalaxyError.rejected("Samsung non ha indicato il telefono principale per le chiamate.")
        }
        var configHeaders = headers
        configHeaders["Auth-Device-Id"] = identifier
        let response = try await json(server.appendingPathComponent("1.0/users/\(user)/lines/\(id)/deviceconfiguration"), headers: configHeaders)
        let configurations = response["configurations"] as? [String: Any]
        let servers = (configurations?["pcscf_address_list"] as? [String]) ?? []
        guard !servers.isEmpty, servers.count <= 16 else { throw GalaxyError.rejected("Samsung non ha indicato server per le chiamate.") }
        return CallingAccountContext(userID: account.userID, installationID: account.deviceID, lineID: id, primaryID: identifier,
                                     servers: servers, headers: headers, entitlement: es,
                                     deviceIDs: devices.compactMap { $0["device_id"] as? String },
                                     nmsServer: (configurations?["nms_address"] as? String).flatMap(TextStore.serverURL))
    }

    // MARK: Own-device enrollment (reversible, journaled)

    private func journalEntry(_ context: CallingAccountContext) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["device": context.deviceID, "url": context.ownDeviceURL.absoluteString])
    }

    private func removeHeaders(_ context: CallingAccountContext) -> [String: String] {
        var headers = context.headers
        headers["Auth-Device-Id"] = context.deviceID
        return headers
    }

    /// Enrolls this Mac's own `pc_` device for calls only. See `enrollDevice`.
    public func acquireCallingLease(journal: CallingJournal, status: Status = { _ in }) async throws -> CallingAccountContext {
        try await enrollDevice(for: [.calls], journal: journal, replacingLeftover: true, status: status)
    }

    /// Enrolls this Mac's own `pc_` device for `services`, or updates the enrolled one (PUT) to exactly those.
    /// With `replacingLeftover` (the first enrollment of a run), an enrollment the journal records from an
    /// earlier run is removed first and made again. A journal lets a later run remove the device after a crash.
    /// Only this Mac's own device id is ever added, changed or removed. With `onlyFor`, nothing happens
    /// if another account signed in meanwhile.
    public func enrollDevice(for services: Set<CMCService>, journal: CallingJournal, replacingLeftover: Bool,
                             onlyFor user: String? = nil, status: Status = { _ in }) async throws -> CallingAccountContext {
        precondition(!services.isEmpty, "release the lease instead")
        return try await enroll(services, journal: journal, replacingLeftover: replacingLeftover, user: user, status: status,
                                forceRefresh: false)
    }

    private func enroll(_ services: Set<CMCService>, journal: CallingJournal, replacingLeftover: Bool, user: String?, status: Status,
                        forceRefresh: Bool) async throws -> CallingAccountContext {
        let context = try await callingContext(status: status, forceRefresh: forceRefresh)
        guard user == nil || user == context.userID else { throw GalaxyError.rejected("L'account Samsung è cambiato.") }
        do {
            var present = context.isEnrolled
            if replacingLeftover, let data = try journal.load(),
               let entry = try? JSONSerialization.jsonObject(with: data) as? [String: Any], entry["device"] as? String == context.deviceID {
                status("Rimuovo una registrazione rimasta da un'esecuzione precedente…")
                do { _ = try await json(context.ownDeviceURL, headers: removeHeaders(context), method: "DELETE") }
                catch let error as SamsungHTTPError where error.status == 404 {}
                try journal.delete()
                present = false
            }
            let body = context.enrollment(deviceName: deviceName, services: services)
            // Recorded before asking: if the app dies, or the answer is lost, the device may be there all the same.
            let recorded = try journal.load() != nil
            try journal.save(try journalEntry(context))
            if present {
                status("Aggiorno la registrazione di questo Mac…")
                do {
                    let updated = try await json(context.ownDeviceURL, body: body, headers: removeHeaders(context), method: "PUT")
                    guard updated.isEmpty || (updated["response"] as? [String: Any])?["result"] as? Bool == true else {
                        throw GalaxyError.rejected("Samsung non ha accettato l'aggiornamento della registrazione di questo Mac.")
                    }
                } catch let error as SamsungHTTPError where error.status == 404 {
                    present = false // removed meanwhile (from the phone, or by another copy of the app)
                }
            }
            if !present {
                status("Registro questo Mac su Samsung…")
                do {
                    let added = try await json(context.devicesURL, body: body, headers: context.headers)
                    guard (added["response"] as? [String: Any])?["result"] as? Bool == true else {
                        throw GalaxyError.rejected("Samsung non ha accettato la registrazione di questo Mac.")
                    }
                } catch {
                    // Samsung said no: there is nothing to remove. A 5xx or no answer leaves that open.
                    let refused = switch error {
                    case GalaxyError.rejected: true
                    case let error as SamsungHTTPError: (400..<500).contains(error.status)
                    default: false
                    }
                    if refused, !recorded { try journal.delete() }
                    throw error
                }
            }
            return context
        } catch let error as SamsungHTTPError where !forceRefresh && CallingTokenPolicy.shouldRetryWithNewToken(status: error.status) {
            phoneToken = nil
            return try await enroll(services, journal: journal, replacingLeftover: replacingLeftover, user: user, status: status,
                                    forceRefresh: true)
        }
    }

    /// Removes this Mac's own calling device. Throws, keeping the journal, if Samsung does not confirm it.
    /// The context can be days old: if its token has expired, a new one is used while the account is still signed in.
    public func releaseCallingLease(_ context: CallingAccountContext, journal: CallingJournal) async throws {
        do {
            try await removeOwnDevice(context)
        } catch let error as SamsungHTTPError where CallingTokenPolicy.shouldRetryWithNewToken(status: error.status) {
            guard (try? store.load())?.userID == context.userID else { throw error }
            forgetCallingToken(of: context)
            let fresh = try await callingContext()
            guard fresh.deviceID == context.deviceID else { throw error }
            try await removeOwnDevice(fresh)
        }
        try journal.delete()
    }

    /// Drops the cached token if it is the one `context` was refused with; a newer one is kept.
    func forgetCallingToken(of context: CallingAccountContext) {
        if phoneToken?.access == context.headers["Access-Token"] { phoneToken = nil }
    }

    private func removeOwnDevice(_ context: CallingAccountContext) async throws {
        do {
            let removed = try await json(context.ownDeviceURL, headers: removeHeaders(context), method: "DELETE")
            guard removed.isEmpty || (removed["response"] as? [String: Any])?["result"] as? Bool == true else {
                throw GalaxyError.rejected("Samsung non ha confermato la rimozione di questo Mac dalle chiamate.")
            }
        } catch let error as SamsungHTTPError where error.status == 404 {}
    }

    /// Removes an enrollment left by a run that never reached `releaseCallingLease`. Nothing happens
    /// without a journal entry. Returns whether something was removed.
    @discardableResult
    public func recoverCallingLease(journal: CallingJournal, status: Status = { _ in }) async throws -> Bool {
        guard let data = try journal.load(),
              let entry = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let device = entry["device"] as? String else { return false }
        let context = try await callingContext(status: status)
        guard device == context.deviceID else {
            try journal.delete() // another account's or Mac's record: not ours to remove
            return false
        }
        try await releaseCallingLease(context, journal: journal)
        return true
    }
}
