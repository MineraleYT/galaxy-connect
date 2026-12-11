import Foundation

/// The Keychain calls `KeychainReplace` needs. Statuses are Security's OSStatus values; GalaxyCore
/// also builds on Linux, so it only passes them on.
public protocol ReplaceableStore {
    /// The item's data only if macOS gives it without asking; nil otherwise and when there is none.
    func readWithoutAsking(_ key: String) -> Data?
    /// Removes the item. Nil when it is gone (removed, or there was none); otherwise the failure status.
    func remove(_ key: String) -> Int32?
    /// Adds a new item, as this build's own. Nil when added; otherwise the failure status.
    func add(_ key: String, _ data: Data) -> Int32?
}

/// Replaces a Keychain item with new data without losing the old data when the add fails.
///
/// An ad-hoc build can't update another build's item in place (see `Keychain.store`), so the item
/// is removed and added again. Between the two the data exists only in memory: it is read first
/// and, if the new data can't be added, added back. Otherwise a failed save after a token refresh
/// would leave no tokens at all, and the next launch would be signed out.
public enum KeychainReplace {
    public enum Outcome: Equatable, Sendable {
        case stored
        /// The old item couldn't be removed: it is still there, unchanged.
        case notRemoved(Int32)
        /// The new data couldn't be added. `restored` says whether the old item is back; it is
        /// false also when there was no old item, or it couldn't be read without asking.
        case notAdded(Int32, restored: Bool)
    }

    public static func replace(_ key: String, with data: Data, in store: some ReplaceableStore) -> Outcome {
        let old = store.readWithoutAsking(key)
        if let status = store.remove(key) { return .notRemoved(status) }
        guard let status = store.add(key, data) else { return .stored }
        guard let old else { return .notAdded(status, restored: false) }
        return .notAdded(status, restored: store.add(key, old) == nil)
    }
}
