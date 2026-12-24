import Foundation
import Security
import GalaxyCore

/// Generic-password Keychain item holding one JSON value. Only this Mac, after first unlock.
struct KeychainItem<Value: Codable> {
    let account: String

    func load() throws -> Value? {
        KeychainHandoffSupport.takeBackOnce()
        var request = Keychain.query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw GalaxyError.rejected(String(localized: "Sblocca il Portachiavi per usare Galaxy Connect (errore \(status))."))
        }
        do {
            return try JSONDecoder().decode(Value.self, from: data)
        } catch {
            Log.account.error("Keychain item \(account, privacy: .public) is unreadable: \(LoggableError.describe(error), privacy: .public)")
            throw GalaxyError.rejected(String(localized: "I dati salvati nel Portachiavi non sono leggibili."))
        }
    }

    func save(_ value: Value) throws {
        KeychainHandoffSupport.takeBackOnce()
        let status = Keychain.store(try JSONEncoder().encode(value), account: account)
        guard status == errSecSuccess else { throw GalaxyError.rejected(String(localized: "Non riesco a salvare nel Portachiavi (errore \(status)).")) }
    }

    func delete() throws {
        KeychainHandoffSupport.takeBackOnce()
        let status = Keychain.delete(account)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw GalaxyError.rejected(String(localized: "Non riesco a rimuovere i dati dal Portachiavi (errore \(status))."))
        }
    }
}

/// The app's generic-password items, by account.
enum Keychain {
    static let service = "io.github.mineraleyt.galaxyconnect"

    static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    /// Stores `data` as an item of this build. Replaced, not updated: an item's access list trusts
    /// the build that created it, and SecItemUpdate on another build's item succeeds but leaves one
    /// that no build reads without asking (tried on macOS 27). Deleting another build's item fails
    /// (errSecInvalidOwnerEdit) unless the user let this build use it ("Consenti sempre"): then
    /// the save fails and the old item stays as it was, still readable after asking. If the new
    /// data can't be added, the old data is added back (KeychainReplace).
    static func store(_ data: Data, account: String) -> OSStatus {
        switch KeychainReplace.replace(account, with: data, in: SecItemStore()) {
        case .stored:
            return errSecSuccess
        case .notRemoved(let status):
            return status
        case .notAdded(let status, let restored):
            Log.account.error("Saving Keychain item \(account, privacy: .public) failed (\(status, privacy: .public)), old data put back: \(restored, privacy: .public)")
            return status
        }
    }

    static func add(_ data: Data, account: String) -> OSStatus {
        var add = query(account)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil)
    }

    static func delete(_ account: String) -> OSStatus {
        SecItemDelete(query(account) as CFDictionary)
    }
}

/// The Keychain as KeychainReplace sees it.
private struct SecItemStore: ReplaceableStore {
    func readWithoutAsking(_ key: String) -> Data? { KeychainHandoffStore().readWithoutAsking(key) }

    func remove(_ key: String) -> Int32? {
        let status = Keychain.delete(key)
        return status == errSecSuccess || status == errSecItemNotFound ? nil : status
    }

    func add(_ key: String, _ data: Data) -> Int32? {
        let status = Keychain.add(data, account: key)
        return status == errSecSuccess ? nil : status
    }
}

/// The Keychain as KeychainHandoff sees it: calls that never make macOS ask the user.
struct KeychainHandoffStore: HandoffStore {
    func keys() -> [String]? {
        // Attributes only: listing another build's items never asks.
        let request: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                      kSecAttrService as String: Keychain.service,
                                      kSecReturnAttributes as String: true,
                                      kSecMatchLimit as String: kSecMatchLimitAll]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { return nil }
        return Array(Set(items.compactMap { $0[kSecAttrAccount as String] as? String }.filter { !$0.isEmpty }))
    }

    func readWithoutAsking(_ key: String) -> Data? {
        var request = Keychain.query(key)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        // Process-wide, so put back at once: an item that would make macOS ask fails instead.
        let status = LegacyKeychain.withoutUserInteraction { SecItemCopyMatching(request as CFDictionary, &result) }
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    func write(_ key: String, _ data: Data?) -> Bool {
        let status = LegacyKeychain.withoutUserInteraction {
            data.map { Keychain.store($0, account: key) } ?? Keychain.delete(key)
        }
        return status == errSecSuccess || (data == nil && status == errSecItemNotFound)
    }
}

/// The update handoff, wired to the app's Keychain and Application Support folder.
enum KeychainHandoffSupport {
    static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Galaxy Connect/keychain-handoff.json")
    }

    /// Lazily, once per process (Swift runs a static initializer once, thread-safely), before the
    /// first Keychain access: wherever that happens first.
    private static let takenBack: Void = {
        let count = KeychainHandoff.takeBack(KeychainHandoffStore(), file: file)
        if count > 0 { Log.account.notice("Took back \(count) Keychain item(s) from the previous version") }
    }()

    static func takeBackOnce() { _ = takenBack }

    /// Before an update replaces this build.
    static func handOver() {
        takeBackOnce() // anything still waiting is this build's first
        let count = KeychainHandoff.handOver(KeychainHandoffStore(), file: file)
        if count > 0 { Log.account.notice("Kept \(count) Keychain item(s) for the updated version") }
    }
}

/// SecKeychainSetUserInteractionAllowed is deprecated but still the only switch that makes the
/// file-based login Keychain fail instead of asking for an item another build wrote. Called through
/// a protocol so the deprecation does not warn at every build.
private protocol LegacyKeychainInteraction {
    func interactionAllowed() -> Bool
    func setInteractionAllowed(_ allowed: Bool)
}

private struct LegacyKeychain: LegacyKeychainInteraction {
    @available(macOS, deprecated: 10.10)
    func interactionAllowed() -> Bool {
        var allowed: DarwinBoolean = true
        SecKeychainGetUserInteractionAllowed(&allowed)
        return allowed.boolValue
    }

    @available(macOS, deprecated: 10.10)
    func setInteractionAllowed(_ allowed: Bool) {
        SecKeychainSetUserInteractionAllowed(allowed)
    }

    /// Recursive: KeychainHandoffStore.write stores through Keychain.store, which reads first.
    private static let lock = NSRecursiveLock()

    static func withoutUserInteraction<T>(_ body: () -> T) -> T {
        let legacy: LegacyKeychainInteraction = LegacyKeychain()
        lock.lock()
        defer { lock.unlock() }
        let allowed = legacy.interactionAllowed()
        legacy.setInteractionAllowed(false)
        defer { legacy.setInteractionAllowed(allowed) }
        return body()
    }
}

/// Samsung tokens and enrollment state.
struct KeychainCredentialStore: CredentialStore {
    private let item = KeychainItem<SamsungCredentials>(account: "samsung-account")
    /// Not a secret, and it must outlive the Keychain item that signing out deletes.
    private static let deviceIDKey = "account.deviceID"

    func load() throws -> SamsungCredentials? {
        let credentials = try item.load()
        remember(credentials)
        return credentials
    }
    func save(_ credentials: SamsungCredentials) throws {
        try item.save(credentials)
        remember(credentials)
    }
    var lastDeviceID: String? { UserDefaults.standard.string(forKey: Self.deviceIDKey).flatMap { $0.isEmpty ? nil : $0 } }

    private func remember(_ credentials: SamsungCredentials?) {
        guard let id = credentials?.deviceID, !id.isEmpty, id != lastDeviceID else { return }
        UserDefaults.standard.set(id, forKey: Self.deviceIDKey)
    }
    func delete() throws { try item.delete() }
}

/// The last enrolled account profile (key, fingerprint, devices).
enum ProfileStore {
    private static let item = KeychainItem<AccountProfile>(account: "account-profile")
    static func load() -> AccountProfile? { try? item.load() }
    static func save(_ profile: AccountProfile) throws { try item.save(profile) }
    static func delete() throws { try item.delete() }
}
