import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A request Samsung Find queued for this Mac (someone opened it in the Find app).
public struct FindOperation: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// "Where is it": answer with the Mac's position.
        case location
        /// The device page asks whether the Mac is online and its battery.
        case connectionCheck
        /// "Search nearby": the Mac should broadcast `findingId` over BLE. macOS cannot (see
        /// Research/README.md), so the Mac plays a sound instead.
        case searchNearby
        case stopSearchNearby
        case other(String)
    }

    public let sessionID: String
    public let requestID: String
    public let name: String

    public var kind: Kind {
        switch name {
        case "GetMyLocation": .location
        case "ConnectionCheck": .connectionCheck
        case "OnlineBeaconing": .searchNearby
        case "OnlineBeaconingStop": .stopSearchNearby
        default: .other(name)
        }
    }

    public init(sessionID: String, requestID: String, name: String) {
        self.sessionID = sessionID
        self.requestID = requestID
        self.name = name
    }
}

/// Where the Mac is, as Core Location reported it.
public struct FindLocation: Sendable, Equatable {
    public var latitude: Double
    public var longitude: Double
    /// Metres.
    public var accuracy: Double
    public var timestamp: Date

    public init(latitude: Double, longitude: Double, accuracy: Double, timestamp: Date) {
        self.latitude = latitude
        self.longitude = longitude
        self.accuracy = accuracy
        self.timestamp = timestamp
    }
}

/// What the Mac answers to one operation.
public enum FindReply: Sendable, Equatable {
    case location(FindLocation)
    /// `battery` in percent, nil when the Mac has none.
    case online(battery: Int?)
    /// Done, nothing to report.
    case done
    /// The Mac cannot do it (no location, no BLE beacon, unknown operation).
    case failed
}

/// Samsung Find ("FMM") for this Mac, through the endpoints Samsung's Windows client uses.
///
/// The Windows client authenticates with a plain Samsung account token issued to its own OAuth
/// client; there is no device attestation. Samsung Find accepts only Galaxy Book model codes, so the
/// Mac registers under one. Details and the tests behind them: Research/README.md.
extension SamsungAccount {
    static let findClient = "2a6tmruo33"
    /// Galaxy Book6 Pro. `model/support` answers "N" for "Mac".
    static let findModel = "NP960XJG"
    static let findRegistry = URL(string: "https://up.samsungdive.com/v1/sup/fmx/device")!
    static let findPush = URL(string: "https://mg.samsungdive.com/v2/smg/device/push/register")!
    static let findOperations = URL(string: "https://dm.samsungdive.com/v2/sdm/device/operation")!
    static let findResults = URL(string: "https://dm.samsungdive.com/v2/sdm/device/result")!

    /// Registers a push channel for this Mac, as the Windows client does. The Mac polls and never
    /// reads the channel, but without it Samsung accepted requests for this Mac and never queued
    /// them (Research/README.md). Idempotent.
    public func registerFindPush(channel: String) async throws {
        let account = try findAccount()
        _ = try await findRequest(Self.findPush, body: [
            "registrationId": channel, "deviceId": account.deviceID, "pushType": "WNS", "clientType": "DMW",
            "deviceType": "notepc", "modelName": Self.findModel,
            "dvcNickName": Data(deviceName.utf8).base64EncodedString(),
        ], account: account)
    }

    /// Adds this Mac to the account's devices in Samsung Find, or updates its name. Idempotent.
    public func registerForFind(appVersion: String) async throws {
        let account = try findAccount()
        let body: [String: Any] = [
            "type": "PC", "deviceId": account.deviceID, "modelNumber": Self.findModel,
            "operationList": ["LOCATION"], "nickName": Data(deviceName.utf8).base64EncodedString(),
            "swVersion": appVersion, "btAddress": account.bluetoothAddress,
        ]
        let answer = try await findRequest(Self.findRegistry, body: body, account: account)
        guard answer["message"] as? String == "OK" else { throw GalaxyError.rejected("Samsung Find non ha registrato questo Mac.") }
    }

    /// Removes this Mac from Samsung Find. At sign-out the Keychain is cleared right away, so the
    /// caller reads `credentials` first and passes them.
    public func unregisterFromFind(credentials: SamsungCredentials? = nil) async throws {
        let account = try credentials ?? findAccount()
        let answer = try await findRequest(Self.findRegistry, account: account, method: "DELETE", extraHeaders: ["deviceId": account.deviceID])
        guard answer["message"] as? String == "OK" else { throw GalaxyError.rejected("Samsung Find non ha rimosso questo Mac.") }
    }

    /// The operations waiting for this Mac. Samsung would push them over WNS; the Mac polls instead.
    public func pendingFindOperations() async throws -> [FindOperation] {
        let account = try findAccount()
        let answer = try await findRequest(Self.findOperations, body: [
            "userId": account.userID, "deviceId": account.deviceID, "deviceType": "notepc",
        ], account: account)
        return Self.parseFindOperations(answer)
    }

    /// Reports the result of one operation.
    public func answerFind(_ operation: FindOperation, with reply: FindReply) async throws {
        let account = try findAccount()
        let item = Self.findResult(operation, reply: reply)
        guard let path = operation.name.addingPercentEncoding(withAllowedCharacters: .alphanumerics), !path.isEmpty else {
            throw GalaxyError.malformed("Operazione Samsung Find non valida.")
        }
        _ = try await findRequest(Self.findResults.appendingPathComponent(path), body: [
            "userId": account.userID, "deviceId": account.deviceID, "operations": [item],
        ], account: account)
    }

    static func parseFindOperations(_ answer: [String: Any]) -> [FindOperation] {
        (answer["operations"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let session = entry["sessionId"] as? String, let request = entry["requestId"] as? String,
                  let name = entry["operation"] as? String, !request.isEmpty, !name.isEmpty else { return nil }
            return FindOperation(sessionID: session, requestID: request, name: name)
        }
    }

    /// One entry of a result report. Codes from the Windows client's `ReportOperationResult`.
    static func findResult(_ operation: FindOperation, reply: FindReply) -> [String: Any] {
        var item: [String: Any] = ["sessionId": operation.sessionID, "requestId": operation.requestID, "operation": operation.name]
        switch reply {
        case .failed:
            item["oprnStatusCode"] = "2900"
            item["oprnResultCode"] = "1505"
            return item
        case .done:
            break
        case .location(let location):
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "UTC")
            formatter.dateFormat = "yyyyMMddHHmmss"
            item["data"] = [
                "latitude": location.latitude, "longitude": location.longitude,
                "horizontalUncertainty": location.accuracy, "verticalUncertainty": location.accuracy,
                "gpsUtcDt": formatter.string(from: location.timestamp), "locationType": "basic",
            ] as [String: Any]
        case .online(let battery):
            // Same shape as the Android client's answer (h9/b); the battery row reads it.
            item["data"] = ["status": 0, "isConnected": true, "type": "mobile",
                            "battery": battery.map(String.init) ?? "-1", "remoteControl": "N"] as [String: Any]
        }
        item["oprnStatusCode"] = "2800"
        item["oprnResultCode"] = "1200"
        return item
    }

    // MARK: Token and transport

    private func findAccount() throws -> SamsungCredentials {
        guard let account = try store.load() else { throw GalaxyError.rejected("Accedi con Samsung.") }
        guard !account.bluetoothAddress.isEmpty else { throw GalaxyError.rejected("Completa l'accesso Samsung su questo Mac.") }
        return account
    }

    private func findAccessToken(_ account: SamsungCredentials) async throws -> String {
        if let cached = findToken, cached.user == account.userID, cached.device == account.deviceID,
           cached.expires > now().addingTimeInterval(120) {
            return cached.access
        }
        let verifier = SignInCrypto.randomURLSafe(bytes: 32)
        var target = URLComponents(string: account.authServer + "/auth/oauth2/v2/authorize")!
        target.queryItems = [
            "response_type": "code", "serviceType": "M", "client_id": Self.findClient, "scope": "offline.access",
            "code_challenge": SignInCrypto.pkceChallenge(verifier), "code_challenge_method": "S256", "childAccountSupported": "Y",
            "userauth_token": account.masterToken, "physical_address_text": account.deviceID, "login_id": account.loginID,
        ].sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        let authorization: [String: Any]
        do {
            authorization = try await json(target.url!)
        } catch let error as SamsungHTTPError where [400, 401, 403].contains(error.status) {
            throw GalaxyError.rejected("L'accesso Samsung è scaduto. Accedi di nuovo.")
        }
        guard let code = authorization["code"] as? String, !code.isEmpty else {
            throw GalaxyError.rejected("Samsung non ha autorizzato Samsung Find.")
        }
        let token = try await json(URL(string: account.authServer + "/auth/oauth2/token")!, form: [
            "grant_type": "authorization_code", "code": code, "client_id": Self.findClient, "client_secret": "",
            "physical_address_text": account.deviceID, "code_verifier": verifier,
        ])
        guard let access = token["access_token"] as? String, !access.isEmpty else {
            throw GalaxyError.rejected("Samsung non ha rilasciato l'autorizzazione per Samsung Find.")
        }
        let seconds = (token["expires_in"] as? NSNumber)?.doubleValue ?? Double(token["expires_in"] as? String ?? "") ?? 3600
        findToken = (access, now().addingTimeInterval(seconds), account.userID, account.deviceID)
        return access
    }

    /// Sends one Find request; a rejected token is minted again once.
    private func findRequest(_ url: URL, body: [String: Any]? = nil, account: SamsungCredentials, method: String? = nil,
                             extraHeaders: [String: String] = [:], retried: Bool = false) async throws -> [String: Any] {
        let token = try await findAccessToken(account)
        var headers = ["Authorization": "Bearer " + token, "appId": Self.findClient, "userId": account.userID,
                       "serverUrl": account.authServer]
        headers.merge(extraHeaders) { _, new in new }
        do {
            let answer = try await json(url, body: body, headers: headers, method: method)
            findTrace?("\(method ?? "POST") \(url.lastPathComponent): \(Self.findShape(answer))")
            return answer
        } catch let error as SamsungHTTPError where !retried && (error.status == 401 || error.status == 403) {
            findToken = nil
            return try await findRequest(url, body: body, account: account, method: method, extraHeaders: extraHeaders, retried: true)
        }
    }

    /// What an answer looks like, for the log: field names, and values only for the status fields
    /// below. IDs, positions and names never appear.
    static func findShape(_ value: Any) -> String {
        let shown: Set = ["message", "code", "resultCode", "result", "activeMode", "regionCode", "operation", "oprnStatusCode", "oprnResultCode"]
        switch value {
        case let object as [String: Any]:
            return "{" + object.keys.sorted().map { key in
                let field = object[key]!
                let plain = !(field is [String: Any]) && !(field is [Any])
                return key + ":" + (shown.contains(key) && plain ? String("\(field)".prefix(60)) : findShape(field))
            }.joined(separator: ", ") + "}"
        case let list as [Any]:
            return "[\(list.count)]" + (list.isEmpty ? "" : "(" + list.map(findShape).joined(separator: "; ") + ")")
        case let text as String: return "text(\(text.count))"
        case is NSNull: return "null"
        default: return "number"
        }
    }
}
