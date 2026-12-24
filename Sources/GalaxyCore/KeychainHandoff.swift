import Foundation

/// What KeychainHandoff needs of the Keychain. Neither call may make macOS ask the user.
public protocol HandoffStore {
    /// The accounts of this app's items, without their data (listing never asks). Nil on failure.
    func keys() -> [String]?
    /// The item's data only if macOS gives it without asking (an item this build wrote, or one the
    /// user allowed with "Consenti sempre"); nil otherwise and on any failure.
    func readWithoutAsking(_ key: String) -> Data?
    /// Stores the data as this build's own item; nil deletes the item.
    func write(_ key: String, _ data: Data?) -> Bool
}

/// Carries the Keychain items of an ad-hoc signed build over to the build that updates it.
///
/// A Keychain item trusts the code hash of the build that wrote it: an update (another hash) can
/// list it but not read it without macOS asking for the login password, after every update. Only a
/// paid Developer ID (a Team ID) would let the builds share their items. So the build that installed
/// an update, when it quits to restart into it, reads its own items (it may, without asking), writes them to a file
/// only the user can read and deletes them; the next build to start stores them again as its own
/// and removes the file. Until then the file is the only copy: it is never dropped for its age,
/// only once its items are back in the Keychain.
///
/// Only updates Galaxy Connect installs itself, and only when the user restarts into them, carry the
/// items over: after a plain quit or a manual install macOS asks as before. The file is kept out of
/// backups. Neither function ever makes macOS ask.
public enum KeychainHandoff {
    private static let format = 1

    private struct File: Codable {
        var format: Int
        var items: [String: Data]
    }

    /// Before an update takes this build's place: moves its items to `file`. Returns how many.
    @discardableResult
    public static func handOver(_ store: HandoffStore, file: URL) -> Int {
        guard let keys = store.keys() else { return 0 }
        // Items still waiting (a start that could not store them all) wait on with the new ones. A
        // file that cannot be read may be the only copy of those: never replaced, nothing moved.
        guard var items = read(file) else { return 0 }
        var moved: [String] = []
        for key in keys {
            // Not readable without asking: left in the Keychain, the next build asks as before.
            if let data = store.readWithoutAsking(key), !data.isEmpty {
                items[key] = data
                moved.append(key)
            }
        }
        guard !moved.isEmpty, write(items, to: file) else { return 0 }
        // An item that cannot be deleted cannot be replaced by the next build either: takeBack then
        // leaves it where it is.
        for key in moved { _ = store.write(key, nil) }
        return moved.count
    }

    /// At launch, before the first Keychain read: stores what the previous build left in `file`
    /// as this build's own items. Returns how many.
    @discardableResult
    public static func takeBack(_ store: HandoffStore, file: URL) -> Int {
        guard let waiting = read(file) else { return 0 }
        guard !waiting.isEmpty else {
            if FileManager.default.fileExists(atPath: file.path) { remove(file) }
            return 0
        }
        var remaining: [String: Data] = [:]
        var stored: [String]? // listed once, at the first failed write
        var listed = false
        var written = 0
        for (key, data) in waiting.sorted(by: { $0.key < $1.key }) {
            // An item this build already owns (stored again by the user since) is newer: it wins.
            if let current = store.readWithoutAsking(key), !current.isEmpty { continue }
            if store.write(key, data) {
                written += 1
                continue
            }
            if !listed { stored = store.keys(); listed = true }
            // The previous build could not delete its item, so this one cannot replace it: the data
            // is still in the Keychain and macOS asks for it as before.
            if stored?.contains(key) == true { continue }
            remaining[key] = data // the only copy: tried again at the next start
        }
        if remaining.isEmpty {
            remove(file)
        } else if remaining.count != waiting.count {
            _ = write(remaining, to: file)
        }
        return written
    }

    // MARK: File

    /// The items waiting in `file`: empty when there is none, nil when it cannot be read.
    static func read(_ file: URL) -> [String: Data]? {
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        guard let data = try? Data(contentsOf: file),
              let decoded = try? JSONDecoder().decode(File.self, from: data), decoded.format == format else { return nil }
        return decoded.items.filter { !$0.key.isEmpty && !$0.value.isEmpty }
    }

    /// Replaces `file` atomically with a copy readable only by the user from its first byte.
    static func write(_ items: [String: Data], to file: URL) -> Bool {
        let manager = FileManager.default
        let folder = file.deletingLastPathComponent()
        guard (try? manager.createDirectory(at: folder, withIntermediateDirectories: true)) != nil,
              let data = try? JSONEncoder().encode(File(format: format, items: items)) else { return false }
        let temporary = folder.appendingPathComponent(".\(file.lastPathComponent).\(UUID().uuidString)")
        guard manager.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return false }
        do {
            let handle = try FileHandle(forWritingTo: temporary)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            try handle.synchronize()
            excludeFromBackup(temporary)
            guard rename(temporary.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            return true
        } catch {
            try? manager.removeItem(at: temporary)
            return false
        }
    }

    /// Keeps the file out of Time Machine and other backups: it holds the account's tokens, and a
    /// backup would keep them long after the file is gone. The flag is an extended attribute, so it
    /// survives the rename into place.
    static func excludeFromBackup(_ file: URL) {
        #if canImport(Darwin)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = file
        try? url.setResourceValues(values)
        #endif
    }

    /// Overwrites the file with zeros before removing it, so the data does not stay in freed blocks
    /// (as far as the file system rewrites in place).
    static func remove(_ file: URL) {
        if let handle = try? FileHandle(forUpdating: file) {
            let size = (try? handle.seekToEnd()) ?? 0
            try? handle.seek(toOffset: 0)
            try? handle.write(contentsOf: Data(count: Int(size)))
            try? handle.synchronize()
            try? handle.close()
        }
        try? FileManager.default.removeItem(at: file)
    }
}
