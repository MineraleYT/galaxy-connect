import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Everything Samsung issued to this Mac. Stored only in the Keychain.
public struct SamsungCredentials: Codable, Equatable, Sendable {
    public var authServer: String
    public var masterToken: String
    public var userID: String
    public var loginID: String
    public var deviceID: String
    public var accessToken = ""
    public var refreshToken = ""
    public var accessExpires = Date.distantPast
    public var registrationID = ""
    public var cloudToken = ""
    public var cloudExpires = Date.distantPast
    public var csr = ""
    public var privateKey = Data()
    public var bluetoothAddress = ""
}

public protocol CredentialStore: Sendable {
    func load() throws -> SamsungCredentials?
    func save(_ credentials: SamsungCredentials) throws
    func delete() throws
    /// The device ID this Mac last signed in with, kept after signing out. Signing in under a new
    /// ID would leave the old entry in the account and in Samsung Find, where nothing answers it.
    var lastDeviceID: String? { get }
}

extension CredentialStore {
    public var lastDeviceID: String? { nil }
}

public protocol HTTPClient: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct SamsungHTTPError: Error, Equatable, CustomStringConvertible {
    public let status: Int
    public let path: String
    public let code: Int64?
    public var description: String {
        "Samsung non ha accettato la richiesta (HTTP \(status)\(code.map { ", codice \($0)" } ?? ""))."
    }
}

/// Native Samsung account sign-in and continuity enrollment.
///
/// 1. Account SDK web login (PKCE + encrypted envelope) -> account token
/// 2. OAuth for Samsung's continuity client -> access/refresh token
/// 3. Samsung Cloud installation registration -> cloud token
/// 4. Certificate request (CSR + this Mac's Bluetooth address) -> account key, fingerprint, devices
///
/// Flow documented by galaxy-continuity-mac (MIT), see NOTICE.md.
public actor SamsungAccount {
    static let accountClient = "yfrtglt53o"
    static let continuityClient = "boz0m1awhe"
    static let redirect = URL(string: "ms-app://s-1-15-2-4027708247-2189610-1983755848-2937435718-1578786913-2158692839-1974417358")!
    static let appVersion = "4.6.1217.0"
    static let entryPoint = URL(string: "https://account.samsung.com/accounts/ANDROIDSDK/getEntryPoint")!
    static let certificates = URL(string: "https://play.samsungcloud.com/certificate/v2/certificates?kcid=KC01")!
    static let register = URL(string: "https://play.samsungcloud.com/identity/v2/user/register")!
    static let renew = URL(string: "https://play.samsungcloud.com/identity/v2/user/token/renew")!
    /// Samsung's "this device has no certificate yet" code.
    static let noCertificate: Int64 = 40002001

    public typealias Browser = @Sendable (URL) async throws -> URL
    public typealias Status = @Sendable (String) -> Void

    let http: HTTPClient
    let store: CredentialStore
    /// The name this Mac registers under; read when it is needed, so a rename applies to the next registration.
    let deviceNameProvider: @Sendable () -> String
    var deviceName: String { deviceNameProvider() }
    let region: String
    let osVersion: String
    let now: @Sendable () -> Date
    /// Samsung Phone's access token for calls. Memory only: it is cheap to mint again from the master token.
    var phoneToken: (access: String, expires: Date, user: String, device: String)?
    /// Samsung Find's access token. Memory only, minted the same way.
    var findToken: (access: String, expires: Date, user: String, device: String)?
    /// Receives the shape of each Samsung Find answer (no personal data), for the log.
    var findTrace: (@Sendable (String) -> Void)?
    public func setFindTrace(_ trace: @escaping @Sendable (String) -> Void) { findTrace = trace }

    public init(http: HTTPClient, store: CredentialStore, deviceName: @escaping @Sendable () -> String = { "Galaxy Connect for Mac" },
                region: String = Locale.current.region?.identifier ?? "US",
                osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.http = http
        self.store = store
        self.deviceNameProvider = deviceName
        self.region = region.count == 2 ? region.uppercased() : "US"
        self.osVersion = osVersion
        self.now = now
    }

    /// The signed-in account's login, or nil when none is saved. Throws when the store can't be
    /// read (a locked Keychain, a cancelled password prompt): that is not the same as signed out.
    public func signedInLogin() throws -> String? { try store.load()?.loginID }

    /// Saves credentials renewed from the ones in the store. Each renewal waits for Samsung's
    /// servers, and the actor lets other calls run meanwhile: the user may sign out, or sign in
    /// again (which always brings a new master token). The renewed copy then belongs to a session
    /// that is gone, and saving it would bring that account back: it is dropped instead.
    func saveRefreshed(_ value: SamsungCredentials) throws {
        guard let current = try store.load(), current.masterToken == value.masterToken, current.userID == value.userID else {
            throw GalaxyError.rejected("L'account Samsung è cambiato mentre lo aggiornavo.")
        }
        try store.save(value)
    }

    public func signOut() throws { try store.delete() }

    /// Full sign-in: opens Samsung's login page through `browser`, then enrolls this Mac.
    public func signIn(bluetoothAddress: BluetoothAddress, browser: Browser, status: Status = { _ in }) async throws -> AccountProfile {
        let credentials = try await accountSignIn(browser: browser, status: status)
        return try await enroll(credentials, bluetoothAddress: bluetoothAddress, rename: true, status: status)
    }

    /// Refreshes tokens if needed and downloads the current key and device list.
    public func refresh(bluetoothAddress: BluetoothAddress, status: Status = { _ in }) async throws -> AccountProfile {
        guard let saved = try store.load() else { throw GalaxyError.rejected("Accedi con Samsung.") }
        return try await enroll(saved, bluetoothAddress: bluetoothAddress, status: status)
    }

    // MARK: 1. Account login

    func accountSignIn(browser: Browser, status: Status) async throws -> SamsungCredentials {
        status("Preparo l'accesso Samsung…")
        let entry = try await json(Self.entryPoint)
        guard let signIn = entry["signInURI"] as? String, let signInURL = URL(string: signIn),
              signInURL.scheme == "https", signInURL.host == "account.samsung.com", signInURL.path.hasPrefix("/accounts/"),
              signInURL.query == nil, signInURL.fragment == nil,
              let publicKey = entry["pkiPublicKey"] as? String,
              let rounds = Int(String(describing: entry["chkDoNum"] ?? "")) else {
            throw GalaxyError.malformed("Samsung ha restituito una configurazione di accesso incompleta.")
        }

        let state = String(SignInCrypto.randomURLSafe(bytes: 15).prefix(20))
        let verifier = SignInCrypto.randomURLSafe(bytes: 32)
        let previous = try store.load()
        let deviceID = previous?.deviceID ?? store.lastDeviceID ?? UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()

        // The SDK entry point only accepts Android browser identifiers; this value
        // selects its standard web flow. Name and OS are this Mac's.
        let payload: [String: String] = [
            "clientId": Self.accountClient,
            "code_challenge": SignInCrypto.pkceChallenge(verifier),
            "code_challenge_method": "S256",
            "competitorDeviceYNFlag": "Y",
            "countryCode": region.lowercased(),
            "deviceInfo": "Google|com.android.chrome",
            "deviceModelID": "Mac",
            "deviceName": deviceName,
            "deviceOSVersion": osVersion,
            "devicePhysicalAddressText": "MAC:" + deviceID,
            "deviceType": "APP",
            "deviceUniqueID": deviceID,
            "redirect_uri": Self.redirect.absoluteString,
            "replaceableClientConnectYN": "N",
            "replaceableClientId": "",
            "replaceableDevicePhysicalAddressText": "",
            "responseEncryptionType": "1",
            "responseEncryptionYNFlag": "Y",
            "scope": "",
            "state": state,
            "svcIptLgnID": "",
            "iosYNFlag": "Y",
        ]
        var target = URLComponents(url: signInURL, resolvingAgainstBaseURL: false)!
        target.queryItems = [
            URLQueryItem(name: "locale", value: Locale.current.identifier.replacingOccurrences(of: "_", with: "-")),
            URLQueryItem(name: "svcParam", value: try SignInCrypto.envelope(payload, iterations: rounds, publicKeyBase64: publicKey)),
            URLQueryItem(name: "mode", value: "C"),
        ]

        let started = now()
        status("Completa l'accesso nella finestra di Samsung…")
        let callback = try await browser(target.url!)
        guard callback.scheme == Self.redirect.scheme, callback.host == Self.redirect.host, callback.path == Self.redirect.path,
              callback.user == nil, callback.password == nil, now().timeIntervalSince(started) < 900,
              let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false) else {
            throw GalaxyError.rejected("L'accesso Samsung è scaduto o non è valido. Riprova.")
        }
        var items = parts.queryItems ?? []
        if let fragment = parts.percentEncodedFragment {
            var extra = URLComponents()
            extra.percentEncodedQuery = fragment
            items += extra.queryItems ?? []
        }
        func field(_ name: String) throws -> String {
            let values = items.filter { $0.name == name }.compactMap(\.value)
            guard values.count == 1, !values[0].isEmpty else { throw GalaxyError.malformed("Samsung sign-in omitted \(name).") }
            return values[0]
        }
        let responseKey = try SignInCrypto.decryptCallback(field("state"), key: state)
        let server = try Self.trustedAccountServer(SignInCrypto.decryptCallback(field("auth_server_url"), key: responseKey))
        let code = try SignInCrypto.decryptCallback(field("code"), key: responseKey)
        let login = try SignInCrypto.decryptCallback(field("retValue"), key: responseKey)

        status("Autorizzo questo Mac…")
        let result = try await json(server.appendingPathComponent("auth/oauth2/authenticate"), form: [
            "grant_type": "authorization_code", "serviceType": "M", "client_id": Self.accountClient,
            "code": code, "code_verifier": verifier, "username": login, "physical_address_text": deviceID,
        ])
        guard let token = (result["userauth_token"] ?? result["userAuthToken"]) as? String, !token.isEmpty,
              let user = (result["userId"] ?? result["user_id"]) as? String, !user.isEmpty else {
            throw GalaxyError.rejected("Samsung non ha autorizzato questo Mac.")
        }
        var credentials = SamsungCredentials(authServer: server.absoluteString, masterToken: token, userID: user, loginID: login, deviceID: deviceID)
        if let previous, previous.userID == user {
            // Same account: keep this Mac's existing registration and certificate request.
            credentials.registrationID = previous.registrationID
            credentials.cloudToken = previous.cloudToken
            credentials.cloudExpires = previous.cloudExpires
            credentials.csr = previous.csr
            credentials.privateKey = previous.privateKey
            credentials.bluetoothAddress = previous.bluetoothAddress
        }
        try store.save(credentials)
        return credentials
    }

    static func trustedAccountServer(_ value: String) throws -> URL {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text.contains("://") ? text : "https://" + text),
              url.scheme?.lowercased() == "https", url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/", url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              let host = url.host?.lowercased(),
              host == "account.samsung.com" || host == "samsungosp.com" || host.hasSuffix(".samsungosp.com") else {
            throw GalaxyError.rejected("Samsung ha indicato un server di accesso non attendibile.")
        }
        return URL(string: "https://" + host)!
    }

    // MARK: 2. Continuity service token

    func serviceCredentials(_ original: SamsungCredentials) async throws -> SamsungCredentials {
        guard !original.accessToken.isEmpty else { return try await authorizeService(original) }
        guard original.accessExpires < now().addingTimeInterval(120) else { return original }
        guard !original.refreshToken.isEmpty else { return try await authorizeService(original) }
        do {
            let token = try await json(URL(string: original.authServer + "/auth/oauth2/token")!, form: [
                "grant_type": "refresh_token", "refresh_token": original.refreshToken,
                "client_id": Self.continuityClient, "client_secret": "", "physical_address_text": original.deviceID,
            ])
            let value = try updating(original, token: token)
            try saveRefreshed(value)
            return value
        } catch let error as SamsungHTTPError where [400, 401, 403].contains(error.status) {
            return try await authorizeService(original)
        }
    }

    func authorizeService(_ original: SamsungCredentials) async throws -> SamsungCredentials {
        let token = try await authorize(client: Self.continuityClient, account: original,
                                        refusal: "Samsung non ha autorizzato Galaxy Connect.") { authorization in
            if let data = authorization["auth_data"] as? [String: Any], let user = data["userId"] as? String, user != original.userID {
                throw GalaxyError.rejected("Samsung ha restituito un account diverso.")
            }
        }
        let value = try updating(original, token: token)
        try saveRefreshed(value)
        return value
    }

    /// Turns the account's sign-in into a token for one of Samsung's OAuth clients (PKCE code exchange).
    /// `refusal` is the error when Samsung gives no code; `check` sees the authorization before the code is spent.
    func authorize(client: String, scope: String? = "offline.access", account: SamsungCredentials, refusal: String,
                   check: ([String: Any]) throws -> Void = { _ in }) async throws -> [String: Any] {
        let verifier = SignInCrypto.randomURLSafe(bytes: 32)
        var query = [
            "response_type": "code", "serviceType": "M", "client_id": client,
            "code_challenge": SignInCrypto.pkceChallenge(verifier), "code_challenge_method": "S256", "childAccountSupported": "Y",
            "userauth_token": account.masterToken, "physical_address_text": account.deviceID, "login_id": account.loginID,
        ]
        query["scope"] = scope
        var target = URLComponents(string: account.authServer + "/auth/oauth2/v2/authorize")!
        target.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        let authorization: [String: Any]
        do {
            authorization = try await json(target.url!)
        } catch let error as SamsungHTTPError where [400, 401, 403].contains(error.status) {
            throw GalaxyError.rejected("L'accesso Samsung è scaduto. Accedi di nuovo.")
        }
        guard let code = authorization["code"] as? String, !code.isEmpty else { throw GalaxyError.rejected(refusal) }
        try check(authorization)
        return try await json(URL(string: account.authServer + "/auth/oauth2/token")!, form: [
            "grant_type": "authorization_code", "code": code, "client_id": client, "client_secret": "",
            "physical_address_text": account.deviceID, "code_verifier": verifier,
        ])
    }

    /// When a token just received expires; an hour when Samsung does not say.
    func tokenExpiry(_ token: [String: Any]) -> Date {
        let seconds = (token["expires_in"] as? NSNumber)?.doubleValue ?? Double(token["expires_in"] as? String ?? "") ?? 3600
        return now().addingTimeInterval(seconds)
    }

    func updating(_ original: SamsungCredentials, token: [String: Any]) throws -> SamsungCredentials {
        guard let access = token["access_token"] as? String, !access.isEmpty else { throw GalaxyError.rejected("Samsung non ha rilasciato il token.") }
        var value = original
        value.accessToken = access
        if let refresh = token["refresh_token"] as? String, !refresh.isEmpty { value.refreshToken = refresh }
        value.accessExpires = tokenExpiry(token)
        return value
    }

    // MARK: 3. Samsung Cloud registration

    func identityHeaders(_ value: SamsungCredentials) throws -> [String: String] {
        [
            "x-sc-app-id": Self.continuityClient,
            "x-sc-app-version": Self.appVersion,
            "x-sc-uid": value.userID,
            "x-sc-access-token": value.accessToken,
            "x-sc-cdid": try SignInCrypto.installationIdentifier(value.deviceID + Self.continuityClient),
            "x-sc-pdid": try SignInCrypto.installationIdentifier(value.deviceID),
        ]
    }

    func registerInstallation(_ value: inout SamsungCredentials) async throws {
        // Samsung Cloud only knows its Windows client; the PC device type is what enrolls a computer.
        let body: [String: Any] = [
            "app": ["version": Self.appVersion, "sdkVersion": "26100.0"],
            "device": ["osType": "win", "osVersion": "11", "platformVersion": "10.0.26100.0", "type": "pc",
                       "countryCode": Self.alpha3(region), "modelName": "Mac", "modelCode": "Mac", "alias": deviceName, "osUserId": "0"],
        ]
        let result = try await json(Self.register, body: body, headers: try identityHeaders(value))
        guard let device = result["dvcId"] as? String, !device.isEmpty,
              let tokens = result["tokens"] as? [[String: Any]], let token = tokens.first(where: { $0["type"] as? String == "user" }),
              let access = token["accessToken"] as? String, !access.isEmpty else {
            throw GalaxyError.rejected("Samsung Cloud non ha registrato questo Mac.")
        }
        value.registrationID = device
        value.cloudToken = access
        value.cloudExpires = expiry(token)
        try saveRefreshed(value)
    }

    func cloudCredentials(_ original: SamsungCredentials) async throws -> SamsungCredentials {
        var value = try await serviceCredentials(original)
        if value.registrationID.isEmpty || value.cloudToken.isEmpty {
            try await registerInstallation(&value)
        } else if value.cloudExpires < now().addingTimeInterval(120) {
            var headers = try identityHeaders(value)
            headers["x-sc-cdid"] = nil
            headers["x-sc-pdid"] = nil
            headers["x-sc-dvc-id"] = value.registrationID
            do {
                let token = try await json(Self.renew, body: ["previousToken": value.cloudToken], headers: headers)
                guard let access = token["accessToken"] as? String, !access.isEmpty else { throw GalaxyError.rejected("Samsung Cloud non ha rinnovato il token.") }
                value.cloudToken = access
                value.cloudExpires = expiry(token)
                try saveRefreshed(value)
            } catch let error as SamsungHTTPError where [400, 401, 403].contains(error.status) {
                value.registrationID = ""
                value.cloudToken = ""
                try await registerInstallation(&value)
            }
        }
        return value
    }

    func expiry(_ object: [String: Any]) -> Date {
        if let epoch = (object["expiresAt"] as? NSNumber)?.doubleValue ?? Double(object["expiresAt"] as? String ?? ""), epoch > 0 {
            return Date(timeIntervalSince1970: epoch > 100_000_000_000 ? epoch / 1000 : epoch)
        }
        return now().addingTimeInterval((object["expiresIn"] as? NSNumber)?.doubleValue ?? 3600)
    }

    static func alpha3(_ alpha2: String) -> String {
        let table = ["IT": "ITA", "FR": "FRA", "DE": "DEU", "ES": "ESP", "GB": "GBR", "US": "USA", "CH": "CHE", "AT": "AUT",
                     "NL": "NLD", "BE": "BEL", "PT": "PRT", "PL": "POL", "SE": "SWE", "KR": "KOR", "JP": "JPN", "CA": "CAN"]
        return table[alpha2.uppercased()] ?? "USA"
    }

    // MARK: 4. Certificate and device list

    /// Downloads this Mac's certificate, or enrolls it. With `rename` (a fresh sign-in),
    /// a Mac already enrolled under another name is enrolled again with the current
    /// one, which is how the name shown on the account's devices changes.
    func enroll(_ original: SamsungCredentials, bluetoothAddress: BluetoothAddress, rename: Bool = false,
                status: Status) async throws -> AccountProfile {
        status("Scarico chiavi e dispositivi del tuo account…")
        var value = try await cloudCredentials(original)
        do {
            return try await enroll(cloud: value, bluetoothAddress: bluetoothAddress, rename: rename, status: status)
        } catch let error as SamsungHTTPError where error.status == 401 {
            // Removing this Mac from the account's devices revokes its cloud token before it expires:
            // register the installation again, once.
            value = try store.load() ?? value
            value.registrationID = ""
            value.cloudToken = ""
            value = try await cloudCredentials(value)
            return try await enroll(cloud: value, bluetoothAddress: bluetoothAddress, rename: rename, status: status)
        }
    }

    private func enroll(cloud: SamsungCredentials, bluetoothAddress: BluetoothAddress, rename: Bool, status: Status) async throws -> AccountProfile {
        var value = cloud
        if !value.bluetoothAddress.isEmpty, value.bluetoothAddress != bluetoothAddress.description {
            throw GalaxyError.rejected("L'indirizzo Bluetooth di questo Mac è cambiato. Esci e accedi di nuovo.")
        }
        let headers = ["Authorization": "Bearer " + value.cloudToken]
        var existing: AccountProfile?
        do {
            let bundle = try CertificateBundle.decode(try await json(Self.certificates, headers: headers))
            if let this = bundle.thisDevice?.btAddress, (try? BluetoothAddress(this)) == bluetoothAddress {
                value.bluetoothAddress = bluetoothAddress.description
                try saveRefreshed(value)
                let profile = try bundle.profile(local: bluetoothAddress, now: now())
                guard rename, bundle.registeredName(local: bluetoothAddress) != deviceName else { return profile }
                existing = profile
            }
        } catch let error as SamsungHTTPError where error.code == Self.noCertificate {
            // First enrollment of this Mac: continue below.
        }

        status(existing == nil ? "Registro questo Mac sul tuo account Samsung…" : "Aggiorno il nome di questo Mac sull'account Samsung…")
        if value.csr.isEmpty {
            let request = try CertificateRequest.make(commonName: value.registrationID)
            value.csr = request.csr.base64EncodedString()
            value.privateKey = request.privateKey
            try saveRefreshed(value)
        }
        let body: [String: Any] = [
            "csr": value.csr,
            "device": ["deviceName": deviceName, "deviceModel": "Mac", "modelCode": "Mac", "deviceType": "pc",
                       "btAddress": bluetoothAddress.description, "wifiAddress": "",
                       "irk": Data(repeating: 0, count: 16).base64EncodedString()],
        ]
        let bundle: CertificateBundle
        do {
            bundle = try CertificateBundle.decode(try await json(Self.certificates, body: body, headers: headers))
        } catch {
            // Renaming is best effort: keep the certificate this Mac already has.
            if let existing { return existing }
            throw error
        }
        let profile = try bundle.profile(local: bluetoothAddress, now: now())
        value.bluetoothAddress = bluetoothAddress.description
        try saveRefreshed(value)
        return profile
    }

    // MARK: HTTP

    static func isTrusted(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil || url.port == 443, let host = url.host else { return false }
        return host == "account.samsung.com" || host.hasSuffix(".samsungosp.com") || host == "samsungosp.com"
            || host == "play.samsungcloud.com" || host == "api.samsungcloud.com"
            || host == "samsungmdec.com" || host.hasSuffix(".samsungmdec.com")
            || host == "up.samsungdive.com" || host == "dm.samsungdive.com" || host == "mg.samsungdive.com"
    }

    func json(_ url: URL, form: [String: String]? = nil, body: [String: Any]? = nil, headers: [String: String] = [:],
              method: String? = nil) async throws -> [String: Any] {
        guard Self.isTrusted(url) else { throw GalaxyError.rejected("Destinazione Samsung non attendibile.") }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.httpMethod = method ?? (form == nil && body == nil ? "GET" : "POST")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let form {
            var parts = URLComponents()
            parts.queryItems = form.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            request.httpBody = Data(parts.percentEncodedQuery!.replacingOccurrences(of: "+", with: "%2B").utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        try Task.checkCancellation()
        let (data, response) = try await http.send(request)
        guard (200..<300).contains(response.statusCode) else {
            let failure = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            throw SamsungHTTPError(status: response.statusCode, path: url.path, code: (failure?["rcode"] as? NSNumber)?.int64Value)
        }
        if data.isEmpty { return [:] }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GalaxyError.malformed("Samsung ha restituito una risposta non valida.")
        }
        return object
    }
}

/// Response of the certificate endpoint.
struct CertificateBundle: Decodable {
    struct AccountKey: Decodable { var aes256Key: Data; var expireTime: Int64 }
    struct Device: Decodable {
        var btAddress: String?
        var deviceName: String?
        var deviceType: String?
        var deviceModel: String?
        var createTime: Int64?
    }
    var userFingerprint: String
    var userAesKeys: [AccountKey]
    var revision: UInt64
    var thisDevice: Device?
    var devices: [Device]

    static func decode(_ object: [String: Any]) throws -> CertificateBundle {
        do {
            return try JSONDecoder().decode(Self.self, from: JSONSerialization.data(withJSONObject: object))
        } catch {
            throw GalaxyError.malformed("Samsung ha restituito un certificato incompleto.")
        }
    }

    /// The name the account lists this Mac under, if Samsung says.
    func registeredName(local: BluetoothAddress) -> String? {
        if let name = thisDevice?.deviceName { return name }
        return devices.first { $0.btAddress.flatMap { try? BluetoothAddress($0) } == local }?.deviceName
    }

    func profile(local: BluetoothAddress, now: Date) throws -> AccountProfile {
        guard let this = thisDevice?.btAddress, (try? BluetoothAddress(this)) == local else {
            throw GalaxyError.rejected("Il certificato Samsung non corrisponde a questo Mac.")
        }
        let nowMillis = Int64(now.timeIntervalSince1970 * 1000)
        guard userFingerprint.count == 64, let fingerprint = try? SignInCrypto.hexBytes(userFingerprint),
              let key = userAesKeys.filter({ $0.expireTime > nowMillis && $0.aes256Key.count == 32 }).min(by: { $0.expireTime < $1.expireTime }) else {
            throw GalaxyError.rejected("Samsung non ha fornito una chiave valida per l'account.")
        }
        var peers: [BluetoothAddress: AccountProfile.Peer] = [:]
        for device in devices.sorted(by: { ($0.createTime ?? 0) < ($1.createTime ?? 0) }) {
            guard let text = device.btAddress, let address = try? BluetoothAddress(text), address != local else { continue }
            peers[address] = .init(address: address, name: device.deviceName ?? "Dispositivo Samsung", deviceType: device.deviceType, model: device.deviceModel)
        }
        let profile = AccountProfile(accountKey: key.aes256Key, accountFingerprint: Data(fingerprint), localAddress: local,
                                     peers: peers.values.sorted { $0.address.description < $1.address.description },
                                     revision: revision, expiresAt: key.expireTime)
        try profile.validate(now: now)
        return profile
    }
}

/// URLSession client that refuses redirects (every Samsung URL is checked up front).
public final class URLSessionHTTPClient: NSObject, HTTPClient, URLSessionTaskDelegate, @unchecked Sendable {
    /// Set once in `init`, before the client can be shared: a `lazy var` would race on the first
    /// concurrent `send`.
    private var session: URLSession!

    public override init() {
        super.init()
        session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw GalaxyError.malformed("Risposta HTTP non valida.") }
        return (data, http)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
