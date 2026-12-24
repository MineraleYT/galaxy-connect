import Foundation
import Testing
@testable import GalaxyCore

@Suite struct CallingBufferTests {
    @Test func ringKeepsOrderAndDropsOldestOnOverflow() {
        let ring = PCMRing(capacity: 4)
        ring.write([1, 2, 3])
        #expect(ring.read(2) == [1, 2])
        ring.write([4, 5, 6, 7]) // 1 left + 4 new > capacity: drops the oldest one
        #expect(ring.available == 4 && ring.overflowed == 1)
        #expect(ring.read(10) == [4, 5, 6, 7])
        #expect(ring.read(1).isEmpty && ring.underflowed >= 1)
        ring.write([9, 8, 7, 6, 5, 4]) // longer than capacity: only the tail is kept
        #expect(ring.read(4) == [7, 6, 5, 4])
    }

    @Test func tryReadNeverWaitsForABusyRing() {
        let ring = PCMRing(capacity: 8)
        ring.write([1, 2, 3, 4])
        var out = [Int16](repeating: 0, count: 3)
        // Another thread holds the ring (a write, clear, diagnostics): the audio thread gets nothing, at once.
        let busy = ring.holdingLock { out.withUnsafeMutableBufferPointer { ring.tryRead(into: $0) } }
        #expect(busy == nil && ring.available == 4)
        // The samples are still there for the next buffer, and the missed one is counted.
        #expect(out.withUnsafeMutableBufferPointer { ring.tryRead(into: $0) } == 3 && out == [1, 2, 3])
        #expect(ring.contended == 1 && ring.available == 1)
    }

    @Test func tryReadGetsWholeRunsAgainstAConcurrentWriter() async {
        let ring = PCMRing(capacity: 4_096)
        let writer = Task.detached {
            for start in stride(from: 0, to: 100_000, by: 160) {
                ring.write((start..<(start + 160)).map { Int16(truncatingIfNeeded: $0) })
            }
        }
        var scratch = [Int16](repeating: 0, count: 256)
        var reads = 0, torn = 0
        while reads < 2_000 {
            guard let got = scratch.withUnsafeMutableBufferPointer({ ring.tryRead(into: $0) }) else { continue }
            reads += 1
            // A read takes one contiguous run under the lock: each sample follows the one before it.
            for i in stride(from: 1, to: got, by: 1) where scratch[i] != scratch[i - 1] &+ 1 { torn += 1 }
        }
        await writer.value
        #expect(torn == 0)
    }

    @Test func jitterReordersAndWaitsForPrefill() {
        var jitter = JitterBuffer(capacity: 10, prefill: 3)
        func frame(_ v: Int16) -> [Int16] { [v] }
        jitter.push(sequence: 10, frame: frame(10))
        jitter.push(sequence: 12, frame: frame(12))
        #expect(jitter.pop().frame == nil) // below prefill
        jitter.push(sequence: 11, frame: frame(11))
        #expect(jitter.pop().frame == frame(10))
        #expect(jitter.pop().frame == frame(11))
        #expect(jitter.pop().frame == frame(12))
        jitter.push(sequence: 11, frame: frame(11))
        #expect(jitter.late == 1)
    }

    @Test func jitterConcealsLossAndCountsDuplicates() {
        var jitter = JitterBuffer(capacity: 10, prefill: 2)
        jitter.push(sequence: 1, frame: [1])
        jitter.push(sequence: 3, frame: [3])
        jitter.push(sequence: 3, frame: [3])
        #expect(jitter.duplicates == 1)
        #expect(jitter.pop().frame == [1])
        let lost = jitter.pop()
        #expect(lost.frame == nil && lost.concealing && jitter.lost == 1)
        #expect(jitter.pop().frame == [3])
    }

    @Test func jitterHandlesSequenceWrap() {
        var jitter = JitterBuffer(capacity: 10, prefill: 2)
        jitter.push(sequence: 65_535, frame: [1])
        jitter.push(sequence: 0, frame: [2])
        #expect(jitter.pop().frame == [1])
        #expect(jitter.pop().frame == [2])
        #expect(jitter.late == 0)
    }

    @Test func jitterIsBoundedAndResyncsAfterBigGap() {
        var jitter = JitterBuffer(capacity: 4, prefill: 1)
        for i in 0..<20 { jitter.push(sequence: UInt16(i), frame: [Int16(i)]) }
        #expect(jitter.depth <= 4)
        jitter.push(sequence: 5_000, frame: [1])
        #expect(jitter.depth == 1)
    }

    /// Eight frames late together after a stall must not leave the call 200 ms behind for good.
    @Test func delayLeftByAStallIsWonBack() {
        var jitter = JitterBuffer(capacity: 10, prefill: 3)
        var sent: UInt16 = 0
        func push(_ n: Int) { for _ in 0..<n { jitter.push(sequence: sent, frame: [Int16(sent)], ssrc: 1); sent += 1 } }
        push(3)
        for _ in 0..<50 { push(1); _ = jitter.pop() }
        let normal = jitter.depth
        #expect(jitter.skipped == 0)
        for _ in 0..<8 { _ = jitter.pop() }   // nothing arrives
        push(8)
        for _ in 0..<800 { push(1); _ = jitter.pop() }
        #expect(jitter.depth <= normal + 1)
        #expect(jitter.lost == 0)
    }

    /// The frame skipped to catch up fades into the next one instead of being cut.
    @Test func skippedFrameDoesNotClick() {
        var jitter = JitterBuffer(capacity: 10, prefill: 3)
        var sent = 0, out: [Int16] = []
        func push() {
            // A continuous ramp, too loud to be skipped as quiet.
            jitter.push(sequence: UInt16(sent), frame: (0..<320).map { Int16(1_000 + (sent * 320 + $0) / 8) }, ssrc: 1)
            sent += 1
        }
        for _ in 0..<8 { push() }
        for _ in 0..<120 { push(); out += jitter.pop().frame ?? [] }
        #expect(jitter.skipped == 1)
        #expect(zip(out, out.dropFirst()).allSatisfy { abs(Int($0) - Int($1)) <= 2 })
    }

    /// Plays `count` frames from `start` through the buffer and returns what came out.
    func play(_ jitter: inout JitterBuffer, from start: UInt16, count: Int, ssrc: UInt32) -> [[Int16]] {
        var out: [[Int16]] = []
        for i in 0..<count {
            let sequence = start &+ UInt16(i)
            jitter.push(sequence: sequence, frame: [Int16(truncatingIfNeeded: sequence)], ssrc: ssrc)
            if let frame = jitter.pop().frame { out.append(frame) }
        }
        return out
    }

    @Test func jitterFollowsANewSourceWhoseSequenceIsBehind() {
        var jitter = JitterBuffer(capacity: 10, prefill: 2)
        #expect(play(&jitter, from: 30_000, count: 50, ssrc: 1).count >= 45)
        // Same session, new SSRC and a sequence just behind (within the window a late packet would fall in).
        let after = play(&jitter, from: 29_990, count: 50, ssrc: 2)
        #expect(after.count >= 45)
        #expect(after.first == [Int16(truncatingIfNeeded: 29_990)])
        #expect(jitter.resyncs == 1 && jitter.late == 0)
    }

    @Test func jitterResyncsAfterALargeBackwardJump() {
        var jitter = JitterBuffer(capacity: 10, prefill: 2)
        _ = play(&jitter, from: 40_000, count: 30, ssrc: 1)
        let after = play(&jitter, from: 8_000, count: 30, ssrc: 1) // half the sequence space behind
        #expect(after.count >= 25 && after.first == [Int16(truncatingIfNeeded: 8_000)])
        #expect(jitter.resyncs == 1 && jitter.late == 0)
    }

    @Test func jitterResyncsWhenTheStreamKeepsComingFromBehind() {
        var jitter = JitterBuffer(capacity: 10, prefill: 2)
        _ = play(&jitter, from: 1_000, count: 30, ssrc: 1)
        // 20 behind: each packet alone looks late, but the stream goes on from there. `capacity` packets are
        // dropped as late, and the next one starts the buffer over.
        let after = play(&jitter, from: 1_010, count: 40, ssrc: 1)
        #expect(jitter.late == 10 && jitter.resyncs == 1)
        #expect(after.count >= 25)
    }

    @Test func jitterStillDropsAFewLatePacketsWithoutResyncing() {
        var jitter = JitterBuffer(capacity: 10, prefill: 2)
        _ = play(&jitter, from: 500, count: 20, ssrc: 7)
        jitter.push(sequence: 505, frame: [0], ssrc: 7)
        jitter.push(sequence: 506, frame: [0], ssrc: 7)
        #expect(jitter.late == 2 && jitter.resyncs == 0)
        #expect(play(&jitter, from: 520, count: 5, ssrc: 7).count == 5) // the stream carries on where it was
    }
}

#if canImport(CallingMediaC) && canImport(Darwin)
@Suite struct CallingSessionTests {
    /// Keeps a minute of what was played. `MemoryAudio` keeps one second, like the app: on a slow CI runner
    /// the silence that follows a tone overwrites it before the test gets to look.
    private final class RecordedAudio: CallAudioIO, @unchecked Sendable {
        let capture = PCMRing(capacity: 16_000)
        let playback = PCMRing(capacity: 16_000 * 60)
        func start() throws {}
        func stop() {}
    }

    func tone(frame: Int) -> [Int16] {
        (0..<320).map { Int16(8000 * sin(2 * Double.pi * 440 * Double($0 + frame * 320) / 16000)) }
    }

    func plan(remotePort: UInt16, out: Data, in input: Data, direction: String = "sendrecv") -> CallMediaPlan {
        CallMediaPlan(remoteIP: "127.0.0.1", remotePort: Int(remotePort), payloadType: 116, dtmfPayloadType: 120,
                      modeSet: Array(0...8), encoderMode: 8, octetAligned: false, suite: "AES_CM_128_HMAC_SHA1_80",
                      tagBytes: 10, outboundKey: out, inboundKey: input, direction: direction)
    }

    @Test func audioTravelsEncryptedBetweenTwoSessions() async throws {
        let keyA = SDP.randomKey(), keyB = SDP.randomKey()
        let socketA = try UDPSocket(queue: DispatchQueue(label: "a.socket"), bindAddress: "127.0.0.1")
        let socketB = try UDPSocket(queue: DispatchQueue(label: "b.socket"), bindAddress: "127.0.0.1")
        let audioA = MemoryAudio(), audioB = RecordedAudio()
        let a = try CallMediaSession(plan: plan(remotePort: socketB.port, out: keyA, in: keyB), socket: socketA,
                                     audio: audioA, queue: DispatchQueue(label: "a"))
        let b = try CallMediaSession(plan: plan(remotePort: socketA.port, out: keyB, in: keyA), socket: socketB,
                                     audio: audioB, queue: DispatchQueue(label: "b"))
        try a.start()
        try b.start()
        a.setSendEnabled(true)
        // setSendEnabled takes effect on A's queue. Wait for it: a send tick still queued from before
        // would see sending off and clear the capture buffer, tone and all, on a slow machine.
        _ = a.snapshot()
        for frame in 0..<40 { audioA.capture.write(tone(frame: frame)) } // 800 ms, capacity is 1 s
        // The tone is 40 packets. Wait for them rather than a fixed time: a slow runner sends fewer per second.
        let deadline = ContinuousClock.now + .seconds(10)
        while b.snapshot().received < 60, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        a.stop()
        b.stop()

        #expect(a.snapshot().sent > 20)
        let stats = b.snapshot()
        #expect(stats.received > 20 && stats.rejected == 0 && stats.decodeErrors == 0)
        // A tone at amplitude 8000 is above 1000 for 92% of its samples; silence never is.
        let loud = audioB.playback.read(audioB.playback.capacity).count { abs(Int($0)) > 1_000 }
        #expect(loud > 320 * 10)
    }

    @Test func packetsWithTheWrongKeyAreRejected() async throws {
        let socketA = try UDPSocket(queue: DispatchQueue(label: "a.socket"), bindAddress: "127.0.0.1")
        let socketB = try UDPSocket(queue: DispatchQueue(label: "b.socket"), bindAddress: "127.0.0.1")
        let audioA = MemoryAudio(), audioB = MemoryAudio()
        let a = try CallMediaSession(plan: plan(remotePort: socketB.port, out: SDP.randomKey(), in: SDP.randomKey()),
                                     socket: socketA, audio: audioA, queue: DispatchQueue(label: "a"))
        let b = try CallMediaSession(plan: plan(remotePort: socketA.port, out: SDP.randomKey(), in: SDP.randomKey()),
                                     socket: socketB, audio: audioB, queue: DispatchQueue(label: "b"))
        try a.start()
        try b.start()
        a.setEarlyKeepalive(true) // silence only
        try await Task.sleep(for: .milliseconds(400))
        a.stop()
        b.stop()
        let stats = b.snapshot()
        #expect(stats.received == 0 && stats.rejected > 5)
        #expect(audioB.playback.available == 0)
    }

    @Test func updateWithTheSameKeysKeepsReceivingPastARollover() async throws {
        let keyA = SDP.randomKey(), keyB = SDP.randomKey()
        let socketA = try UDPSocket(queue: DispatchQueue(label: "a.socket"), bindAddress: "127.0.0.1")
        let socketB = try UDPSocket(queue: DispatchQueue(label: "b.socket"), bindAddress: "127.0.0.1")
        let audioA = MemoryAudio(), audioB = MemoryAudio()
        let a = try CallMediaSession(plan: plan(remotePort: socketB.port, out: keyA, in: keyB), socket: socketA,
                                     audio: audioA, queue: DispatchQueue(label: "a"))
        let b = try CallMediaSession(plan: plan(remotePort: socketA.port, out: keyB, in: keyA), socket: socketB,
                                     audio: audioB, queue: DispatchQueue(label: "b"))
        a.setSequence(65_520) // wraps after 16 packets: A's rollover counter becomes 1, as deep into a real call
        try a.start()
        try b.start()
        a.setSendEnabled(true)
        try await Task.sleep(for: .milliseconds(800))
        let before = b.snapshot()
        #expect(before.received > 20 && before.rejected == 0)

        // The network moves the media anchor and changes the framing, with the same keys.
        var moved = plan(remotePort: socketA.port &+ 1, out: keyB, in: keyA)
        moved.encoderMode = 2
        try b.update(moved)
        // Wait for the packets rather than a fixed time: a slow CI runner sends fewer per second.
        var after = b.snapshot()
        let deadline = ContinuousClock.now + .seconds(5)
        while after.received - before.received <= 15, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            after = b.snapshot()
        }
        a.stop()
        b.stop()
        after = b.snapshot()
        #expect(after.received - before.received > 15)
        #expect(after.rejected == 0)
    }

    @Test func updateWithNewKeysStartsNewStreams() async throws {
        let keyA = SDP.randomKey(), keyB = SDP.randomKey(), keyC = SDP.randomKey()
        let socketA = try UDPSocket(queue: DispatchQueue(label: "a.socket"), bindAddress: "127.0.0.1")
        let socketB = try UDPSocket(queue: DispatchQueue(label: "b.socket"), bindAddress: "127.0.0.1")
        let socketC = try UDPSocket(queue: DispatchQueue(label: "c.socket"), bindAddress: "127.0.0.1")
        let audioA = MemoryAudio(), audioB = MemoryAudio(), audioC = MemoryAudio()
        let a = try CallMediaSession(plan: plan(remotePort: socketB.port, out: keyA, in: keyB), socket: socketA,
                                     audio: audioA, queue: DispatchQueue(label: "a"))
        let b = try CallMediaSession(plan: plan(remotePort: socketA.port, out: keyB, in: keyA), socket: socketB,
                                     audio: audioB, queue: DispatchQueue(label: "b"))
        try a.start()
        try b.start()
        a.setSendEnabled(true)
        try await Task.sleep(for: .milliseconds(300))
        #expect(b.snapshot().received > 5)

        // The remote re-keys and moves to C. B keeps its own outbound key, as an UPDATE answer does.
        let c = try CallMediaSession(plan: plan(remotePort: socketB.port, out: keyC, in: keyB), socket: socketC,
                                     audio: audioC, queue: DispatchQueue(label: "c"))
        a.stop()
        try b.update(plan(remotePort: socketC.port, out: keyB, in: keyC))
        let before = b.snapshot()
        try c.start()
        c.setSendEnabled(true)
        b.setSendEnabled(true)
        try await Task.sleep(for: .milliseconds(500))
        b.stop()
        c.stop()
        #expect(b.snapshot().received - before.received > 10)
        #expect(c.snapshot().received > 10 && c.snapshot().rejected == 0) // B's new outbound stream reaches C
    }

    @Test func resumingAnInactiveCallStartsSendingAndPlaying() async throws {
        let keyA = SDP.randomKey(), keyB = SDP.randomKey()
        let socketA = try UDPSocket(queue: DispatchQueue(label: "a.socket"), bindAddress: "127.0.0.1")
        let socketB = try UDPSocket(queue: DispatchQueue(label: "b.socket"), bindAddress: "127.0.0.1")
        let audioA = MemoryAudio(), audioB = MemoryAudio()
        let a = try CallMediaSession(plan: plan(remotePort: socketB.port, out: keyA, in: keyB), socket: socketA,
                                     audio: audioA, queue: DispatchQueue(label: "a"))
        // B answered a call offered inactive (on hold from the start).
        let b = try CallMediaSession(plan: plan(remotePort: socketA.port, out: keyB, in: keyA, direction: "inactive"),
                                     socket: socketB, audio: audioB, queue: DispatchQueue(label: "b"))
        try a.start()
        try b.start()
        a.setSendEnabled(true)
        b.setSendEnabled(true)
        try await Task.sleep(for: .milliseconds(300))
        #expect(b.snapshot().sent == 0 && b.snapshot().received == 0)
        #expect(audioB.playback.available == 0)

        b.setDirection("sendrecv") // re-INVITE resume
        for frame in 0..<20 { audioA.capture.write(tone(frame: frame)) }
        try await Task.sleep(for: .milliseconds(500))
        a.stop()
        b.stop()
        #expect(b.snapshot().sent > 10)
        #expect(b.snapshot().received > 10)
        #expect(a.snapshot().received > 10 && a.snapshot().rejected == 0)
        #expect(audioB.playback.available > 0)
    }

    @Test func earlyKeepaliveSendsSilenceNotMicrophone() async throws {
        let keyA = SDP.randomKey(), keyB = SDP.randomKey()
        let socketA = try UDPSocket(queue: DispatchQueue(label: "a.socket"), bindAddress: "127.0.0.1")
        let socketB = try UDPSocket(queue: DispatchQueue(label: "b.socket"), bindAddress: "127.0.0.1")
        let audioA = MemoryAudio(), audioB = MemoryAudio()
        let a = try CallMediaSession(plan: plan(remotePort: socketB.port, out: keyA, in: keyB), socket: socketA,
                                     audio: audioA, queue: DispatchQueue(label: "a"))
        let b = try CallMediaSession(plan: plan(remotePort: socketA.port, out: keyB, in: keyA), socket: socketB,
                                     audio: audioB, queue: DispatchQueue(label: "b"))
        try a.start()
        try b.start()
        a.setEarlyKeepalive(true) // sendEnabled stays false
        for frame in 0..<20 { audioA.capture.write(tone(frame: frame)) }
        try await Task.sleep(for: .milliseconds(600))
        a.stop()
        b.stop()
        #expect(b.snapshot().received > 10)
        let played = audioB.playback.read(16_000)
        let peak = played.map { abs(Int($0)) }.max() ?? 0
        #expect(peak < 200) // codec noise floor, nothing like the 8000-amplitude tone
    }
}
#endif
