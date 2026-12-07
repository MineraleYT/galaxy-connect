import Foundation

/// Bounded PCM ring (16 kHz mono Int16). Storage is preallocated so audio callbacks never allocate.
/// Overflow drops the oldest samples; underflow returns fewer samples than requested.
public final class PCMRing: @unchecked Sendable {
    private var storage: [Int16]
    private var head = 0
    private var count = 0
    private var overflowedTotal = 0
    private var underflowedTotal = 0
    private let lock = NSLock()
    public let capacity: Int

    public init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
        storage = [Int16](repeating: 0, count: capacity)
    }

    public var available: Int { lock.lock(); defer { lock.unlock() }; return count }
    public var overflowed: Int { lock.lock(); defer { lock.unlock() }; return overflowedTotal }
    public var underflowed: Int { lock.lock(); defer { lock.unlock() }; return underflowedTotal }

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

    /// Reads up to `output.count` samples and returns how many were delivered.
    @discardableResult
    public func read(into output: UnsafeMutableBufferPointer<Int16>) -> Int {
        lock.lock(); defer { lock.unlock() }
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
}

/// Receive-side reordering buffer: one frame per packet, bounded, 16-bit sequence wrap aware.
public struct JitterBuffer {
    public let capacity: Int
    public let prefill: Int
    private var frames: [UInt16: [Int16]] = [:]
    private var next: UInt16?
    private var started = false
    private var consecutiveUnderruns = 0
    public private(set) var late = 0
    public private(set) var duplicates = 0
    public private(set) var lost = 0
    public private(set) var dropped = 0

    public init(capacity: Int = 10, prefill: Int = 3) {
        self.capacity = capacity
        self.prefill = min(prefill, capacity)
    }

    public var depth: Int { frames.count }

    public mutating func push(sequence: UInt16, frame: [Int16]) {
        guard let expected = next else { next = sequence; frames[sequence] = frame; return }
        let delta = Int(Int16(bitPattern: sequence &- expected))
        if delta < 0 { late += 1; return }
        if delta > capacity * 4 { // sender restarted or a long gap: resynchronize
            frames = [:]
            next = sequence
            started = false
            dropped += 1
        }
        if frames[sequence] != nil { duplicates += 1; return }
        frames[sequence] = frame
        while frames.count > capacity, var cursor = next { // bound the buffer: discard the oldest slot
            if frames.removeValue(forKey: cursor) == nil { lost += 1 } else { dropped += 1 }
            cursor &+= 1
            next = cursor
        }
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
            return (frame, false)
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
