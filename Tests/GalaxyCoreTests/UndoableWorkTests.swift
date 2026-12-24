import Foundation
import Testing
@testable import GalaxyCore

/// Cancelling a hotspot join while macOS is associating must not leave the Mac on the hotspot.
@MainActor @Suite struct UndoableWorkTests {
    private final class Network: @unchecked Sendable {
        private let lock = NSLock()
        private var _joined: String?
        var joined: String? {
            get { lock.withLock { _joined } }
            set { lock.withLock { _joined = newValue } }
        }
    }

    @Test func successIsKept() async throws {
        let network = Network()
        try await UndoableWork().run({ network.joined = "phone" }, undo: { network.joined = nil })
        #expect(network.joined == "phone")
    }

    @Test func failureIsReportedAndNotUndone() async {
        struct Failed: Error {}
        var undone = false
        await #expect(throws: Failed.self) { try await UndoableWork().run({ throw Failed() }, undo: { undone = true }) }
        #expect(!undone)
    }

    @Test func cancelledWorkIsUndoneBeforeNewerWorkStarts() async throws {
        let work = UndoableWork(), network = Network()
        let started = DispatchSemaphore(value: 0), finish = DispatchSemaphore(value: 0)
        let old = Task { @MainActor in
            try await work.run({
                started.signal()
                finish.wait()
                network.joined = "phone"
            }, undo: { network.joined = nil })
        }
        await Task.detached { Self.wait(started) }.value
        old.cancel()
        var sawAtStart: String? = "unset"
        let new = Task { @MainActor in
            await work.settled()
            sawAtStart = network.joined
            try await work.run({ network.joined = "phone" }, undo: { network.joined = nil })
        }
        for _ in 0..<100 { await Task.yield() }
        finish.signal()
        await #expect(throws: CancellationError.self) { try await old.value }
        try await new.value
        #expect(sawAtStart == nil)
        #expect(network.joined == "phone")
    }

    nonisolated private static func wait(_ semaphore: DispatchSemaphore) { semaphore.wait() }
}
