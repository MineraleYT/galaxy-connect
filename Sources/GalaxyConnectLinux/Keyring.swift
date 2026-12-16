import Foundation
import CGtk
import GalaxyCore

/// The Samsung credentials in the desktop keyring (the Secret Service: GNOME Keyring, KWallet), or
/// in the private file when no keyring answers (headless, minimal window managers). A file left by
/// an older version, or by a session without a keyring, moves into the keyring on the next load.
struct KeyringCredentialStore: CredentialStore {
    func load() throws -> SamsungCredentials? {
        if let data = try? Data(contentsOf: Files.credentials) {
            let credentials = try JSONDecoder().decode(SamsungCredentials.self, from: data)
            do {
                try Keyring.store(String(decoding: data, as: UTF8.self))
                try Files.remove(Files.credentials)
                log("Credenziali spostate nel portachiavi.")
            } catch Keyring.Failure.unavailable {
                // No keyring in this session: the file stays, as save() logs.
            } catch {
                log("Credenziali lasciate nel file privato: \(error)")
            }
            return credentials
        }
        do {
            return try Keyring.lookup().map { try JSONDecoder().decode(SamsungCredentials.self, from: Data($0.utf8)) }
        } catch Keyring.Failure.unavailable {
            return nil
        }
    }

    func save(_ credentials: SamsungCredentials) throws {
        let data = try JSONEncoder().encode(credentials)
        do {
            try Keyring.store(String(decoding: data, as: UTF8.self))
            try Files.remove(Files.credentials)
        } catch Keyring.Failure.unavailable(let reason) {
            log("Portachiavi non disponibile (\(reason)): credenziali nel file privato.")
            try Files.write(data, to: Files.credentials)
        }
    }

    func delete() throws {
        try Files.remove(Files.credentials)
        do { try Keyring.clear() } catch Keyring.Failure.unavailable {}
    }
}

/// libsecret, loaded at run time: a system without it still starts, with the file instead.
enum Keyring {
    enum Failure: Error, CustomStringConvertible {
        /// No libsecret, no session bus or no Secret Service on it.
        case unavailable(String)
        /// The keyring answered but refused (a dismissed unlock prompt, for one).
        case failed(String)
        var description: String { switch self { case .unavailable(let text), .failed(let text): text } }
    }

    private typealias Errors = UnsafeMutablePointer<UnsafeMutablePointer<GError>?>
    private typealias Store = @convention(c) (OpaquePointer?, OpaquePointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?,
                                              UnsafePointer<CChar>?, OpaquePointer?, Errors?) -> gboolean
    private typealias Lookup = @convention(c) (OpaquePointer?, OpaquePointer?, OpaquePointer?, Errors?) -> UnsafeMutablePointer<CChar>?
    private typealias Search = @convention(c) (OpaquePointer?, OpaquePointer?, OpaquePointer?, Int32, OpaquePointer?, Errors?) -> UnsafeMutablePointer<GList>?
    private typealias Clear = @convention(c) (OpaquePointer?, OpaquePointer?, OpaquePointer?, Errors?) -> gboolean
    private typealias Free = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void
    private typealias NewSchema = @convention(c) (UnsafePointer<CChar>?, Int32, OpaquePointer?) -> OpaquePointer?

    private struct Library: @unchecked Sendable {
        let store: Store, lookup: Lookup, search: Search, clear: Clear, free: Free, schema: OpaquePointer, attributes: OpaquePointer
    }

    private static let library: Library? = {
        guard let handle = dlopen("libsecret-1.so.0", RTLD_NOW) else { return nil }
        func symbol<T>(_ name: String, _: T.Type) -> T? { dlsym(handle, name).map { unsafeBitCast($0, to: T.self) } }
        guard let store = symbol("secret_password_storev_sync", Store.self),
              let lookup = symbol("secret_password_lookupv_sync", Lookup.self),
              let search = symbol("secret_service_search_sync", Search.self),
              let clear = symbol("secret_password_clearv_sync", Clear.self),
              let free = symbol("secret_password_free", Free.self),
              let newSchema = symbol("secret_schema_newv", NewSchema.self) else { return nil }
        let names = g_hash_table_new(g_str_hash, g_str_equal)
        g_hash_table_insert(names, strdup("application"), nil) // nil: SECRET_SCHEMA_ATTRIBUTE_STRING
        // Flags 0: items are found by the schema name and the attributes together.
        guard let schema = newSchema("io.github.mineraleyt.galaxyconnect.Credentials", 0, names) else { return nil }
        // The one item's attributes, read-only and kept for the process's life like the schema.
        let attributes = g_hash_table_new(g_str_hash, g_str_equal)
        g_hash_table_insert(attributes, strdup("application"), strdup("galaxy-connect"))
        return Library(store: store, lookup: lookup, search: search, clear: clear, free: free, schema: schema, attributes: attributes!)
    }()

    static func store(_ secret: String) throws {
        let library = try loaded()
        _ = try call { library.store(library.schema, library.attributes, nil, "Galaxy Connect: account Samsung", secret, nil, $0) }
    }

    static func lookup() throws -> String? {
        let library = try loaded()
        guard let secret = try call({ library.lookup(library.schema, library.attributes, nil, $0) }) else {
            // A dismissed unlock prompt also gives NULL without an error: if a search that does not unlock
            // (flags 0, no prompt) still finds the item, it is there but locked, a refusal and not "signed out".
            guard let items = try call({ library.search(nil, library.schema, library.attributes, 0, nil, $0) }) else { return nil }
            g_list_free_full(items) { g_object_unref($0) }
            throw Failure.failed("Il portachiavi è bloccato: sbloccalo e riapri Galaxy Connect.")
        }
        defer { library.free(secret) }
        return String(cString: secret)
    }

    static func clear() throws {
        let library = try loaded()
        _ = try call { library.clear(library.schema, library.attributes, nil, $0) }
    }

    private static func loaded() throws -> Library {
        guard let library else { throw Failure.unavailable("libsecret non installata") }
        return library
    }


    /// Runs a libsecret call and turns its GError into a Failure. The message never holds the secret.
    private static func call<T>(_ body: (Errors) -> T) throws -> T {
        var error: UnsafeMutablePointer<GError>?
        let result = body(&error)
        guard let error else { return result }
        defer { g_error_free(error) }
        let message = String(cString: error.pointee.message)
        // D-Bus and I/O errors mean nobody answers (no session bus, no org.freedesktop.secrets); a
        // dismissed prompt (cancelled) or a locked keyring is a refusal, not a missing keyring.
        let domain = error.pointee.domain
        let missing = domain == g_dbus_error_quark() || (domain == g_io_error_quark() && error.pointee.code != G_IO_ERROR_CANCELLED.rawValue)
        throw missing ? Failure.unavailable(message) : Failure.failed(message)
    }
}
