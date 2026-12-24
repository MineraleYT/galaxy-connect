import Foundation

/// A lock that a real-time thread can try without ever blocking: `os_unfair_lock` on Darwin (no allocation,
/// priority-donating), NSLock elsewhere.
final class RealtimeTryLock: @unchecked Sendable {
    #if canImport(Darwin)
    private let raw: UnsafeMutablePointer<os_unfair_lock>

    init() {
        raw = .allocate(capacity: 1)
        raw.initialize(to: os_unfair_lock())
    }

    deinit {
        raw.deinitialize(count: 1)
        raw.deallocate()
    }

    func lock() { os_unfair_lock_lock(raw) }
    func unlock() { os_unfair_lock_unlock(raw) }
    func tryLock() -> Bool { os_unfair_lock_trylock(raw) }
    #else
    private let raw = NSLock()
    func lock() { raw.lock() }
    func unlock() { raw.unlock() }
    func tryLock() -> Bool { raw.try() }
    #endif
}

/// Bounded PCM ring (16 kHz mono Int16). Storage is preallocated so audio callbacks never allocate.
/// Overflow drops the oldest samples; underflow returns fewer samples than requested.
///
/// The real-time audio thread reads with `tryRead`, which never waits: when another thread holds the ring
/// (a 20 ms write, `clear`, a diagnostics read) it gets nil and plays silence for that buffer instead of
/// blocking behind a lower-priority thread. Overflow moves the read position, so a lock-free
/// single-producer ring would not fit; the critical sections are a few hundred sample copies.
public final class PCMRing: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<Int16>
    private var head = 0
    private var count = 0
    private var overflowedTotal = 0
    private var underflowedTotal = 0
    private var contendedTotal = 0
    /// `tryRead` calls that found the ring busy and are not yet in `contendedTotal`. Only the reading thread
    /// touches it; it is folded into the total under the lock by that thread's next read.
    private var contendedSinceLastRead = 0
    private let lock = RealtimeTryLock()
    public let capacity: Int

    public init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
    }

    deinit {
        storage.deinitialize(count: capacity)
        storage.deallocate()
    }

    public var available: Int { lock.lock(); defer { lock.unlock() }; return count }
    public var overflowed: Int { lock.lock(); defer { lock.unlock() }; return overflowedTotal }
    public var underflowed: Int { lock.lock(); defer { lock.unlock() }; return underflowedTotal }
    /// `tryRead` calls that found the ring busy and returned nothing (counted from the reader's next read).
    public var contended: Int { lock.lock(); defer { lock.unlock() }; return contendedTotal }

    public func write(_ samples: UnsafeBufferPointer<Int16>) {
        lock.lock(); defer { lock.unlock() }
        var input = samples
        if input.count > capacity {
            overflowedTotal += input.count - capacity
            input = UnsafeBufferPointer(rebasing: input[(input.count - capacity)...])
        }
        let free = capacity - count
        if input.count > free {
            let drop = input.count - free
            head = (head + drop) % capacity
            count -= drop
            overflowedTotal += drop
        }
        var tail = (head + count) % capacity
        for sample in input {
            storage[tail] = sample
            tail += 1
            if tail == capacity { tail = 0 }
        }
        count += input.count
    }

    public func write(_ samples: [Int16]) { samples.withUnsafeBufferPointer { write($0) } }

    /// Reads up to `output.count` samples and returns how many were delivered. Blocks while another thread
    /// holds the ring: not for the real-time audio thread, which uses `tryRead`.
    @discardableResult
    public func read(into output: UnsafeMutableBufferPointer<Int16>) -> Int {
        lock.lock(); defer { lock.unlock() }
        return take(into: output)
    }

    /// For the real-time audio thread: like `read`, but returns nil at once, without waiting and without
    /// touching the ring, when another thread holds it. Call it from one reading thread only.
    public func tryRead(into output: UnsafeMutableBufferPointer<Int16>) -> Int? {
        guard lock.tryLock() else {
            contendedSinceLastRead &+= 1
            return nil
        }
        defer { lock.unlock() }
        contendedTotal += contendedSinceLastRead
        contendedSinceLastRead = 0
        return take(into: output)
    }

    /// Caller holds the lock.
    private func take(into output: UnsafeMutableBufferPointer<Int16>) -> Int {
        let n = min(output.count, count)
        var index = head
        for i in 0..<n {
            output[i] = storage[index]
            index += 1
            if index == capacity { index = 0 }
        }
        head = (head + n) % capacity
        count -= n
        if n < output.count { underflowedTotal += 1 }
        return n
    }

    public func read(_ n: Int) -> [Int16] {
        var out = [Int16](repeating: 0, count: n)
        let got = out.withUnsafeMutableBufferPointer { read(into: $0) }
        return Array(out.prefix(got))
    }

    public func clear() { lock.lock(); head = 0; count = 0; lock.unlock() }

    /// Tests hold the ring to see what the audio thread gets meanwhile.
    func holdingLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }
}

/// Receive-side reordering buffer: one frame per packet, bounded, 16-bit sequence wrap aware.
///
/// It follows one stream at a time. A new SSRC, a jump of more than `capacity * 4` either way, or more than
/// `capacity` late packets in a row (the stream went on from a point behind the one being played) mean the
/// sender restarted its numbering: the buffer starts over from that packet instead of waiting, possibly for
/// minutes, for the new numbers to catch up with the old ones.
public struct JitterBuffer {
    public let capacity: Int
    public let prefill: Int
    private var frames: [UInt16: [Int16]] = [:]
    private var next: UInt16?
    private var ssrc: UInt32?
    private var started = false
    private var consecutiveUnderruns = 0
    private var consecutiveLate = 0
    public private(set) var late = 0
    public private(set) var duplicates = 0
    public private(set) var lost = 0
    public private(set) var dropped = 0
    /// Frames skipped to win back the delay a network stall left behind (see `catchUp`).
    public private(set) var skipped = 0
    /// Smallest depth and number of pops since the last frame skipped.
    private var lowestDepth = Int.max
    private var popsSinceSkip = 0
    /// Times the buffer started over on a new stream (new SSRC or sequence jump).
    public private(set) var resyncs = 0

    public init(capacity: Int = 10, prefill: Int = 3) {
        self.capacity = capacity
        self.prefill = min(prefill, capacity)
    }

    public var depth: Int { frames.count }

    /// `ssrc` is the RTP source of the packet; nil when unknown (it is then never treated as a new stream).
    public mutating func push(sequence: UInt16, frame: [Int16], ssrc: UInt32? = nil) {
        if let ssrc {
            if let current = self.ssrc, current != ssrc, next != nil { resync(at: sequence) } // new source, new numbering
            self.ssrc = ssrc
        }
        guard let expected = next else { next = sequence; frames[sequence] = frame; return }
        let delta = Int(Int16(bitPattern: sequence &- expected))
        if delta < 0 {
            consecutiveLate += 1
            // A packet a little behind is late and dropped; a stream that keeps coming from behind restarted.
            guard delta < -capacity * 4 || consecutiveLate > capacity else { late += 1; return }
            resync(at: sequence)
        } else if delta > capacity * 4 { // sender restarted ahead, or a long gap
            resync(at: sequence)
        }
        consecutiveLate = 0
        if frames[sequence] != nil { duplicates += 1; return }
        frames[sequence] = frame
        while frames.count > capacity, var cursor = next { // bound the buffer: discard the oldest slot
            if frames.removeValue(forKey: cursor) == nil { lost += 1 } else { dropped += 1 }
            cursor &+= 1
            next = cursor
        }
    }

    /// Starts over at `sequence`: frames of the old numbering are discarded and the prefill is awaited again.
    private mutating func resync(at sequence: UInt16) {
        dropped += frames.count
        frames = [:]
        next = sequence
        started = false
        consecutiveUnderruns = 0
        consecutiveLate = 0
        lowestDepth = .max
        popsSinceSkip = 0
        resyncs += 1
    }

    /// Called every 20 ms. `(nil, true)` means a frame was lost and the caller should conceal it.
    public mutating func pop() -> (frame: [Int16]?, concealing: Bool) {
        guard var cursor = next else { return (nil, false) }
        if !started {
            guard frames.count >= prefill else { return (nil, false) }
            started = true
        }
        if let frame = frames.removeValue(forKey: cursor) {
            cursor &+= 1
            next = cursor
            consecutiveUnderruns = 0
            return (catchUp(from: frame), false)
        }
        if frames.isEmpty {
            consecutiveUnderruns += 1
            if consecutiveUnderruns > 10 { started = false } // rebuffer after a long gap
            return (nil, false)
        }
        lost += 1
        cursor &+= 1
        next = cursor
        return (nil, true)
    }
}

private extension JitterBuffer {
    /// After a stall the late frames arrive together and one is played every 20 ms, so without this the
    /// buffer would stay that much deeper, and the caller that much later, until the call ends. Once it
    /// has not gone below the prefill for half a second one frame is skipped: a quiet one if there is one within
    /// two seconds, any one after that.
    mutating func catchUp(from frame: [Int16]) -> [Int16] {
        lowestDepth = min(lowestDepth, frames.count)
        popsSinceSkip += 1
        guard popsSinceSkip >= 25 else { return frame }
        guard lowestDepth > prefill else {
            lowestDepth = .max
            popsSinceSkip = 0
            return frame
        }
        let quiet = !frame.contains { abs(Int($0)) > 500 }
        guard quiet || popsSinceSkip >= 100, let cursor = next, let following = frames.removeValue(forKey: cursor) else { return frame }
        next = cursor &+ 1
        skipped += 1
        lowestDepth = .max
        popsSinceSkip = 0
        // Fade from one into the other: a hard cut would click.
        guard following.count == frame.count else { return following }
        let n = frame.count
        return (0..<n).map { Int16((Int(frame[$0]) * (n - $0) + Int(following[$0]) * $0) / n) }
    }
}

/// Microphone and speaker as seen by the media session. `capture` is read at a 20 ms cadence and
/// `playback` is fed 20 ms frames, both 16 kHz mono Int16.
public protocol CallAudioIO: AnyObject {
    var capture: PCMRing { get }
    var playback: PCMRing { get }
    func start() throws
    func stop()
    /// One-line state for diagnostics. Never audio content.
    var diagnostics: String { get }
}

public extension CallAudioIO {
    var diagnostics: String { "" }
}

/// In-memory audio for tests and loopback checks. No hardware, no permission.
public final class MemoryAudio: CallAudioIO, @unchecked Sendable {
    public let capture = PCMRing(capacity: 16_000)
    public let playback = PCMRing(capacity: 16_000)
    public private(set) var started = false
    public init() {}
    public func start() throws { started = true }
    public func stop() { started = false }
}
