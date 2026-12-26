import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import Crypto
import _CryptoExtras
@testable import GalaxyCore

/// A Keychain that is locked: every read fails.
struct UnreadableStore: CredentialStore {
    func load() throws -> SamsungCredentials? { throw GalaxyError.rejected("Portachiavi bloccato") }
    func save(_ credentials: SamsungCredentials) throws {}
    func delete() throws {}
}

final class MemoryStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: SamsungCredentials?
    func load() throws -> SamsungCredentials? { lock.withLock { value } }
    func save(_ credentials: SamsungCredentials) throws { lock.withLock { value = credentials } }
    func delete() throws { lock.withLock { value = nil } }
    /// Set by a test: the ID kept from before signing out.
    var lastDeviceID: String?
}

/// Scripted Samsung servers.
final class FakeSamsung: HTTPClient, @unchecked Sendable {
    let lock = NSLock()
    let rsa = try! _RSA.Encryption.PrivateKey(keySize: .bits2048)
    var log: [String] = []
    /// Runs before each request is answered, e.g. to sign out while a refresh waits for the network.
    var beforeResponse: ((String) -> Void)?
    var hasCertificate = false
    /// The Mac was removed from the account's devices: its cloud token fails until it registers again.
    var cloudRevoked = false
    var macName = "Mac"
    let mac: BluetoothAddress
    let phone: BluetoothAddress
    let key = Data(repeating: 0x5A, count: 32)

    init(mac: BluetoothAddress, phone: BluetoothAddress) { self.mac = mac; self.phone = phone }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        let route = (request.httpMethod ?? "GET") + " " + url.host! + url.path
        lock.withLock { log.append(route) }
        beforeResponse?(route)
        let (status, object): (Int, Any) = try respond(route, request)
        let data = try JSONSerialization.data(withJSONObject: object)
        return (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    func respond(_ route: String, _ request: URLRequest) throws -> (Int, Any) {
        switch route {
        case "GET account.samsung.com/accounts/ANDROIDSDK/getEntryPoint":
            return (200, ["signInURI": "https://account.samsung.com/accounts/v1/signin",
                          "pkiPublicKey": rsa.publicKey.derRepresentation.base64EncodedString(), "chkDoNum": "1000"])
        case "POST eu-auth2.samsungosp.com/auth/oauth2/authenticate":
            let form = String(decoding: request.httpBody!, as: UTF8.self)
            #expect(form.contains("code=AUTHCODE"))
            return (200, ["userauth_token": "MASTER", "userId": "user-1"])
        case "GET eu-auth2.samsungosp.com/auth/oauth2/v2/authorize":
            #expect(request.url!.query!.contains("userauth_token=MASTER"))
            return (200, ["code": "SVC", "auth_data": ["userId": "user-1"]])
        case "POST eu-auth2.samsungosp.com/auth/oauth2/token":
            return (200, ["access_token": "ACCESS", "refresh_token": "REFRESH", "expires_in": 3600])
        case "POST play.samsungcloud.com/identity/v2/user/register":
            #expect(request.value(forHTTPHeaderField: "x-sc-access-token") == "ACCESS")
            cloudRevoked = false
            return (200, ["dvcId": "reg-42", "tokens": [["type": "user", "accessToken": "CLOUD", "expiresIn": 3600]]])
        case "GET play.samsungcloud.com/certificate/v2/certificates":
            if cloudRevoked { return (401, ["rcode": 40100002]) }
            if !hasCertificate { return (404, ["rcode": 40002001]) }
            return (200, bundle())
        case "POST play.samsungcloud.com/certificate/v2/certificates":
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer CLOUD")
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let device = body["device"] as! [String: Any]
            #expect(device["btAddress"] as? String == mac.description)
            #expect(Data(base64Encoded: body["csr"] as! String)?.first == 0x30)
            hasCertificate = true
            macName = device["deviceName"] as? String ?? ""
            return (200, bundle())
        default:
            Issue.record("unexpected \(route)")
            return (500, [:])
        }
    }

    func bundle() -> [String: Any] {
        [
            "userFingerprint": String(repeating: "ab", count: 32),
            "userAesKeys": [["aes256Key": key.base64EncodedString(), "expireTime": 4_102_444_800_000]],
            "revision": 3,
            "thisDevice": ["btAddress": mac.description, "deviceType": "pc"],
            "devices": [
                ["btAddress": mac.description, "deviceName": macName, "deviceType": "pc", "createTime": 2],
                ["btAddress": phone.description, "deviceName": "Galaxy S25", "deviceType": "phone", "createTime": 1],
            ],
        ]
    }

    /// Plays Samsung's login page: reads `state` from the encrypted envelope
    /// and returns the encrypted callback.
    func browser(_ url: URL) throws -> URL {
        let (redirect, items) = try callback(for: url)
        var callback = URLComponents(string: redirect)!
        callback.queryItems = items
        return callback.url!
    }

    /// The redirect URI and the encrypted fields of a successful login.
    func callback(for url: URL) throws -> (redirect: String, items: [URLQueryItem]) {
        let svcParam = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "svcParam" }!.value!
        let envelope = try JSONSerialization.jsonObject(with: Data(base64Encoded: svcParam)!) as! [String: String]
        let aesKeyB64 = try rsa.decrypt(Data(base64Encoded: envelope["svcEncKY"]!)!, padding: ._WEAK_AND_INSECURE_PKCS_V1_5)
        let aesKey = Data(base64Encoded: aesKeyB64)!
        let iv = try SignInCrypto.hexBytes(envelope["svcEncIV"]!)
        let json = try AES._CBC.decrypt(Data(base64Encoded: envelope["svcEncParam"]!)!, using: SymmetricKey(data: aesKey), iv: AES._CBC.IV(ivBytes: iv))
        let payload = try JSONSerialization.jsonObject(with: json) as! [String: String]
        #expect(payload["clientId"] == "yfrtglt53o")
        let state = payload["state"]!
        let responseKey = "RESPONSEKEY12345"
        return (payload["redirect_uri"]!, [
            URLQueryItem(name: "state", value: try SignInCrypto.encryptCallback(responseKey, key: state)),
            URLQueryItem(name: "auth_server_url", value: try SignInCrypto.encryptCallback("eu-auth2.samsungosp.com", key: responseKey)),
            URLQueryItem(name: "code", value: try SignInCrypto.encryptCallback("AUTHCODE", key: responseKey)),
            URLQueryItem(name: "retValue", value: try SignInCrypto.encryptCallback("me@example.com", key: responseKey)),
        ])
    }
}

@Suite struct SamsungAccountTests {
    let mac = try! BluetoothAddress("A0:B1:C2:D3:E4:F5")
    let phone = try! BluetoothAddress("10:20:30:40:50:60")

    @Test func fullSignInEnrollsThisMac() async throws {
        let fake = FakeSamsung(mac: mac, phone: phone)
        let store = MemoryStore()
        let account = SamsungAccount(http: fake, store: store, region: "IT")
        let profile = try await account.signIn(bluetoothAddress: mac, browser: { try fake.browser($0) })

        #expect(profile.accountKey == fake.key)
        #expect(profile.localAddress == mac)
        #expect(profile.peers.map(\.address) == [phone])
        #expect(profile.peers.first?.name == "Galaxy S25")
        #expect(profile.revision == 3)
        #expect(profile.accountFingerprint?.count == 32)
        let saved = try #require(try store.load())
        #expect(saved.loginID == "me@example.com")
        #expect(saved.registrationID == "reg-42")
        #expect(saved.bluetoothAddress == mac.description)
        #expect(try await account.signedInLogin() == "me@example.com")

        // Refresh uses stored tokens and the existing certificate: no login, no new CSR.
        fake.lock.withLock { fake.log.removeAll() }
        _ = try await account.refresh(bluetoothAddress: mac)
        #expect(fake.lock.withLock { fake.log } == ["GET play.samsungcloud.com/certificate/v2/certificates"])
    }

    @Test func signingInAfterSigningOutKeepsTheDeviceID() async throws {
        let fake = FakeSamsung(mac: mac, phone: phone)
        let store = MemoryStore()
        store.lastDeviceID = "kept-1"
        let account = SamsungAccount(http: fake, store: store, region: "IT")
        _ = try await account.signIn(bluetoothAddress: mac, browser: { try fake.browser($0) })
        #expect(try store.load()?.deviceID == "kept-1")
    }

    @Test func revokedCloudTokenRegistersAgainOnce() async throws {
        let fake = FakeSamsung(mac: mac, phone: phone)
        let store = MemoryStore()
        let account = SamsungAccount(http: fake, store: store, region: "IT")
        _ = try await account.signIn(bluetoothAddress: mac, browser: { try fake.browser($0) })
        let before = try store.load()?.deviceID
        fake.lock.withLock { fake.cloudRevoked = true; fake.log = [] }
        let profile = try await account.refresh(bluetoothAddress: mac)
        #expect(profile.peers.map(\.address) == [phone])
        #expect(fake.lock.withLock { fake.log }.filter { $0.hasSuffix("/user/register") }.count == 1)
        #expect(try store.load()?.deviceID == before)
    }

    @Test func signInRenamesAnAlreadyEnrolledMac() async throws {
        let fake = FakeSamsung(mac: mac, phone: phone)
        fake.hasCertificate = true
        fake.macName = "Galaxy Connect for Mac"
        let account = SamsungAccount(http: fake, store: MemoryStore(), deviceName: { "MacBook di Prova" }, region: "IT")
        _ = try await account.signIn(bluetoothAddress: mac, browser: { try fake.browser($0) })
        #expect(fake.lock.withLock { fake.log }.contains("POST play.samsungcloud.com/certificate/v2/certificates"))
        #expect(fake.macName == "MacBook di Prova")

        // Same name again: the existing certificate is kept, nothing is posted.
        fake.lock.withLock { fake.log.removeAll() }
        _ = try await account.refresh(bluetoothAddress: mac)
        #expect(!fake.lock.withLock { fake.log }.contains("POST play.samsungcloud.com/certificate/v2/certificates"))
    }

    /// A refresh still waiting for Samsung when the user signs out must not save its tokens and
    /// bring the account back; nor overwrite the credentials of a sign-in made meanwhile.
    @Test(arguments: [false, true])
    func staleRefreshDoesNotSaveOverANewSession(signsInAgain: Bool) async throws {
        let fake = FakeSamsung(mac: mac, phone: phone)
        let store = MemoryStore()
        let account = SamsungAccount(http: fake, store: store, region: "IT")
        _ = try await account.signIn(bluetoothAddress: mac, browser: { try fake.browser($0) })
        var expired = try #require(try store.load())
        expired.accessExpires = .distantPast
        try store.save(expired)

        var newer = expired
        newer.masterToken = "MASTER-2"
        newer.accessToken = "ACCESS-2"
        fake.beforeResponse = { route in
            guard route.hasSuffix("/auth/oauth2/token") else { return }
            if signsInAgain { try? store.save(newer) } else { try? store.delete() }
        }
        await #expect(throws: GalaxyError.self) { try await account.refresh(bluetoothAddress: mac) }
        #expect(try store.load() == (signsInAgain ? newer : nil))
    }

    /// A store that can't be read (a locked Keychain, a cancelled password prompt) is not the
    /// same as no saved account: the app must not show the user as signed out.
    @Test func unreadableStoreIsNotSignedOut() async throws {
        let account = SamsungAccount(http: FakeSamsung(mac: mac, phone: phone), store: UnreadableStore(), region: "IT")
        await #expect(throws: GalaxyError.self) { try await account.signedInLogin() }

        let empty = SamsungAccount(http: FakeSamsung(mac: mac, phone: phone), store: MemoryStore(), region: "IT")
        #expect(try await empty.signedInLogin() == nil)
    }

    /// An OAuth error redirect carries escapes in its fragment: signing in
    /// must fail with an ordinary error, not crash while reading it.
    @Test(arguments: [
        "error=invalid_request&error_description=Invalid%20request",
        "error=x&error_description=100%25%20sicuro&next=%23top",
    ])
    func escapedErrorFragmentFailsSignIn(fragment: String) async throws {
        let fake = FakeSamsung(mac: mac, phone: phone)
        let account = SamsungAccount(http: fake, store: MemoryStore(), region: "IT")
        let callback = try #require(URL(string: SamsungAccount.redirect.absoluteString + "#" + fragment))
        await #expect(throws: GalaxyError.self) {
            _ = try await account.signIn(bluetoothAddress: mac, browser: { _ in callback })
        }
    }

    /// The fields may come back in the fragment, percent-encoded.
    @Test func signInReadsEncodedFieldsFromTheFragment() async throws {
        let fake = FakeSamsung(mac: mac, phone: phone)
        let store = MemoryStore()
        let account = SamsungAccount(http: fake, store: store, region: "IT")
        _ = try await account.signIn(bluetoothAddress: mac, browser: { url in
            let (redirect, items) = try fake.callback(for: url)
            let escaped = items.map { item in
                item.name + "=" + item.value!.utf8.map { String(format: "%%%02X", $0) }.joined()
            }
            return try #require(URL(string: redirect + "#" + (escaped + ["note=ciao%20mondo%2C%20100%25"]).joined(separator: "&")))
        })
        #expect(try store.load()?.loginID == "me@example.com")
    }

    @Test func rejectsUntrustedAccountServer() {
        #expect(throws: GalaxyError.self) { try SamsungAccount.trustedAccountServer("evil.example.com") }
        #expect(throws: GalaxyError.self) { try SamsungAccount.trustedAccountServer("http://eu-auth2.samsungosp.com") }
        #expect(throws: GalaxyError.self) { try SamsungAccount.trustedAccountServer("eu-auth2.samsungosp.com.evil.io") }
        #expect((try? SamsungAccount.trustedAccountServer("eu-auth2.samsungosp.com"))?.absoluteString == "https://eu-auth2.samsungosp.com")
    }

    @Test func callbackCryptoRoundTrip() throws {
        let hex = try SignInCrypto.encryptCallback("ciao mondo, più di sedici byte", key: "chiave")
        #expect(try SignInCrypto.decryptCallback(hex, key: "chiave") == "ciao mondo, più di sedici byte")
        #expect(throws: GalaxyError.self) { try SignInCrypto.decryptCallback(hex, key: "sbagliata") }
    }

    /// Made with `openssl enc -aes-128-ecb -K <key> | xxd -p`: a key shorter than 16 bytes is filled
    /// with zeros, a longer one is cut, here in the middle of the "ù". Two equal blocks give equal hex.
    @Test(arguments: [
        ("chiave", "sedici byte qui.sedici byte qui.più altro",
         "b8263acaa30c3ef73187f67ff8f4cf9eb8263acaa30c3ef73187f67ff8f4cf9e54672131401d82067e7c41627de1b8c3"),
        ("chiave-di-provaù lunga", "sedici byte qui.sedici byte qui.più altro",
         "b49de2d857cb2ff8e35a37b938b3afeeb49de2d857cb2ff8e35a37b938b3afeea438ec41f4c50d1aaf3bd0f6d48a009b"),
        ("chiave", "sedici byte qui.", "b8263acaa30c3ef73187f67ff8f4cf9e0c3f0a1f877a425ed331bc9a88ab27a8"),
        ("chiave", "", "0c3f0a1f877a425ed331bc9a88ab27a8"),
    ])
    func callbackCryptoMatchesOpenSSL(key: String, text: String, hex: String) throws {
        #expect(try SignInCrypto.decryptCallback(hex, key: key) == text)
        #expect(try SignInCrypto.encryptCallback(text, key: key) == hex)
    }

    /// The last four are openssl ciphertexts (`-nopad` for the padding ones) under the key "chiave".
    @Test(arguments: [
        ("", "Invalid sign-in callback."),
        ("b8263acaa30c3ef73187f67ff8f4cf", "Invalid sign-in callback."),
        (String(repeating: "0", count: 32_800), "Invalid sign-in callback."),
        ("zz263acaa30c3ef73187f67ff8f4cf9e", "Invalid hex."),
        ("4a4600da1dcafacf4ff16f0aba5238a8", "Invalid sign-in callback padding."), // ends in 01 00
        ("785af787471284257202763310e5636f785af787471284257202763310e5636f", "Invalid sign-in callback padding."), // 32 times 11
        ("f19fab6bffe9cc10f6d332855a857bfe", "Invalid sign-in callback padding."), // ends in 02 03 03
        ("463cd6ffe110dbe3f81b81cb186313dd", "Unreadable sign-in callback."), // "ciao " and ff fe
    ])
    func callbackCryptoRejects(hex: String, message: String) {
        #expect(throws: GalaxyError.malformed(message)) { try SignInCrypto.decryptCallback(hex, key: "chiave") }
    }

    @Test func hexBytesReadsBothCases() throws {
        #expect(try SignInCrypto.hexBytes("") == [])
        #expect(try SignInCrypto.hexBytes("000f7F80abCDeFff") == [0x00, 0x0F, 0x7F, 0x80, 0xAB, 0xCD, 0xEF, 0xFF])
    }

    /// `UInt8(_:radix:)` alone takes a sign ("+f" is 15), `isHexDigit` alone takes full-width digits.
    @Test(arguments: ["+f", "-0", "+0", "00+f", "-000", "f", "0ff", "0g", "f+", " f", "0x", "\r\n0", "\u{FF11}\u{FF26}", "0\u{FF11}"])
    func hexBytesRejectsAnythingButHexDigits(_ text: String) {
        #expect(throws: GalaxyError.self) { try SignInCrypto.hexBytes(text) }
    }

    @Test func pkceMatchesRFC7636Example() {
        #expect(SignInCrypto.pkceChallenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test func certificateRequestIsDER() throws {
        let (csr, key) = try CertificateRequest.make(commonName: "reg-42")
        #expect(csr.first == 0x30)
        #expect(csr.count > 600)
        #expect(!key.isEmpty)
    }

    /// The key block Samsung gets: rsaEncryption with a NULL parameter, then the PKCS#1 key as a bit string.
    @Test func certificateRequestCarriesThePublicKey() throws {
        let (csr, key) = try CertificateRequest.make(commonName: "reg-42")
        let publicKey = try _RSA.Signing.PrivateKey(derRepresentation: key).publicKey
        let header = try SignInCrypto.hexBytes("30820122300d06092a864886f70d01010105000382010f00")
        #expect(csr.range(of: Data(header) + publicKey.pkcs1DERRepresentation) != nil)
    }
}
