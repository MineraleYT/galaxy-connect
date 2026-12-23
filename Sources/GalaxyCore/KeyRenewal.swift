import Foundation

/// When to download the account key again.
///
/// The key has an expiry and every new link needs a valid one, so an app left open would stop linking.
/// Samsung's answer can hold the next key too, but the one in use is the first to expire: asking
/// before that brings the same key back. So ask right after it.
public enum KeyRenewal {
    /// Leaves room for a clock slightly ahead of Samsung's.
    static let margin: TimeInterval = 5
    /// Waits after the 1st, 2nd, ... failure in a row (often no network just after waking); the last one repeats.
    static let retries: [TimeInterval] = [5, 15, 30, 60, 300, 900]

    /// Seconds to wait before asking. `expiresAt` is in milliseconds since 1970.
    public static func wait(expiresAt: Int64, now: Date = Date(), failures: Int) -> TimeInterval {
        let left = TimeInterval(expiresAt) / 1000 + margin - now.timeIntervalSince1970
        guard failures > 0 else { return max(0, left) }
        return max(left, retries[min(failures, retries.count) - 1])
    }
}

extension AccountProfile {
    /// Whether `other` differs only in the key, its expiry or the revision: links that are up can stay.
    public func sameDevices(as other: AccountProfile) -> Bool {
        accountFingerprint == other.accountFingerprint && localAddress == other.localAddress && peers == other.peers
    }
}
