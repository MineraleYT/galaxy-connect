import Foundation

/// Decides when a phone heard over Bluetooth may be connected to again.
///
/// The Mac keeps listening all the time; only connecting is held back. A link that worked
/// and dropped is taken up again almost at once. Attempts that fail are spaced further and further
/// apart, so a phone that keeps refusing is not asked in a loop.
///
/// A phone changes the L2CAP channel (PSM) it advertises now and then, and its old
/// advertisement can still be around: a refused PSM is held back longer, while one
/// different from the last means the phone has moved on, and is not held back for what
/// happened on the old one.
public struct ConnectBackoff: Sendable {
    /// Waits after the 1st, 2nd, ... failure in a row; the last one repeats.
    static let afterFailure: [Duration] = [.seconds(1), .seconds(2), .seconds(5), .seconds(10), .seconds(30)]
    static let afterRefusal: [Duration] = [.seconds(5), .seconds(10), .seconds(30)]
    /// After a link that worked. When the phone itself closes it (Bluetooth turned off), its last
    /// advertisement is still heard, and connecting to that one takes seconds to fail.
    static let afterLink: Duration = .seconds(1)
    /// After a failure even a different PSM waits this long: advertisements are not authenticated, and one
    /// that changes all the time must not make the Mac connect without a pause.
    static let otherPSM: Duration = .seconds(1)
    /// An authenticated link that lasted this long worked: its end is not a failure.
    static let stable: Duration = .seconds(30)

    /// How long an attempt may take to connect; normally it takes 1 to 2 s.
    static let connect: Duration = .seconds(4)

    private var failures = 0
    /// The latest attempt ended without an answer.
    private var unanswered = false
    private var endedAt: ContinuousClock.Instant?
    private var wait: Duration = .zero
    /// The PSM of the latest attempt.
    private var lastPSM: UInt16?
    // The attempt under way.
    private var authenticatedAt: ContinuousClock.Instant?
    private var wasRefused = false

    public init() {}

    public func allows(psm: UInt16, now: ContinuousClock.Instant = .now) -> Bool {
        guard let endedAt else { return true }
        let elapsed = endedAt.duration(to: now)
        if psm != lastPSM { return failures == 0 || elapsed >= min(wait, Self.otherPSM) }
        return elapsed >= wait
    }

    /// How long to wait for the device to answer; nil: as long as the whole link may take.
    ///
    /// A device just back changes its Bluetooth address within seconds, and macOS keeps trying the old one. Giving up
    /// early once lets it be heard again. After that be patient: it may just be far away.
    public var connectTimeout: Duration? { unanswered ? nil : Self.connect }

    /// Connecting to `psm`. Call it again if the phone changes it before the channel opens.
    public mutating func started(psm: UInt16) { lastPSM = psm }

    /// The phone did not open the channel. `ended` follows.
    public mutating func refused() { wasRefused = true }

    public mutating func authenticated(now: ContinuousClock.Instant = .now) { authenticatedAt = now }

    /// The attempt, or the link it became, is over.
    public mutating func ended(now: ContinuousClock.Instant = .now) {
        let worked = authenticatedAt.map { $0.duration(to: now) >= Self.stable } ?? false
        unanswered = authenticatedAt == nil && !wasRefused
        let waits = wasRefused ? Self.afterRefusal : Self.afterFailure
        authenticatedAt = nil
        wasRefused = false
        endedAt = now
        guard !worked else {
            failures = 0
            wait = Self.afterLink
            return
        }
        wait = waits[min(failures, waits.count - 1)]
        failures += 1
    }
}
