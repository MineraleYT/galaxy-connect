import Foundation
import Security
import GalaxyCore

/// Generic-password Keychain item holding one JSON value. Only this Mac, after first unlock.
struct KeychainItem<Value: Codable> {
    let account: String
    static var service: String { "io.github.mineraleyt.galaxyconnect" }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Self.service,
         kSecAttrAccount as String: account]
    }

    func load() throws -> Value? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw GalaxyError.rejected("Sblocca il Portachiavi per usare Galaxy Connect (errore \(status)).")
        }
        return try JSONDecoder().decode(Value.self, from: data)
    }

    func save(_ value: Value) throws {
        let data = try JSONEncoder().encode(value)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw GalaxyError.rejected("Non riesco a salvare nel Portachiavi (errore \(status)).") }
    }

    func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw GalaxyError.rejected("Non riesco a rimuovere i dati dal Portachiavi (errore \(status)).")
        }
    }
}

/// Samsung tokens and enrollment state.
struct KeychainCredentialStore: CredentialStore {
    private let item = KeychainItem<SamsungCredentials>(account: "samsung-account")
    func load() throws -> SamsungCredentials? { try item.load() }
    func save(_ credentials: SamsungCredentials) throws { try item.save(credentials) }
    func delete() throws { try item.delete() }
}

/// The last enrolled account profile (key, fingerprint, devices).
enum ProfileStore {
    private static let item = KeychainItem<AccountProfile>(account: "account-profile")
    static func load() -> AccountProfile? { try? item.load() }
    static func save(_ profile: AccountProfile) throws { try item.save(profile) }
    static func delete() throws { try item.delete() }
}
