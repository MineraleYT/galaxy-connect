import Foundation
import Testing
@testable import GalaxyCore

@MainActor
@Suite struct SharedStartupTests {
    /// Counts startups and lets a test decide when each one ends.
    @MainActor final class Starter {
        var runs = 0
        var failNext = false
        private var gates: [CheckedContinuation<Void, Never>] = []

        func start() async throws -> UInt16 {
            runs += 1
            let run = runs
            let fail = failNext
            await withCheckedContinuation { gates.append($0) }
            if fail { throw CancellationError() }
            return UInt16(1000 + run)
        }

        /// Lets every startup waiting so far finish.
        func open() {
            let waiting = gates
            gates = []
            waiting.forEach { $0.resume() }
        }

        /// Yields until `count` startups are waiting.
        func waitForStarted(_ count: Int) async {
            while gates.count < count { await Task.yield() }
        }
    }

    @Test func callersArrivingDuringStartupShareIt() async throws {
        let startup = SharedStartup<UInt16>()
        let starter = Starter()
        let first = Task { try await startup.value { try await starter.start() } }
        await starter.waitForStarted(1)
        // The second caller arrives while the first is still waiting for its listener.
        let second = Task { try await startup.value { try await starter.start() } }
        for _ in 0..<10 { await Task.yield() }
        starter.open()
        #expect(try await first.value == 1001)
        #expect(try await second.value == 1001)
        #expect(starter.runs == 1)
        // Later callers get the same result without starting again.
        #expect(try await startup.value { try await starter.start() } == 1001)
        #expect(starter.runs == 1)
    }

    @Test func failedStartupIsRetriedByTheNextCaller() async throws {
        let startup = SharedStartup<UInt16>()
        let starter = Starter()
        starter.failNext = true
        let failing = Task { try await startup.value { try await starter.start() } }
        await starter.waitForStarted(1)
        starter.open()
        await #expect(throws: CancellationError.self) { try await failing.value }

        starter.failNext = false
        let retry = Task { try await startup.value { try await starter.start() } }
        await starter.waitForStarted(1)
        starter.open()
        #expect(try await retry.value == 1002)
        #expect(starter.runs == 2)
    }

    @Test func resetStartsOverOnNextCall() async throws {
        let startup = SharedStartup<UInt16>()
        let starter = Starter()
        let first = Task { try await startup.value { try await starter.start() } }
        await starter.waitForStarted(1)
        starter.open()
        #expect(try await first.value == 1001)

        startup.reset()
        let second = Task { try await startup.value { try await starter.start() } }
        await starter.waitForStarted(1)
        starter.open()
        #expect(try await second.value == 1002)
    }

    /// A startup reset while it runs (the channel was stopped) is not handed to later callers,
    /// and its failure does not discard the startup that replaced it.
    @Test func resetDuringStartupIsNotReused() async throws {
        let startup = SharedStartup<UInt16>()
        let starter = Starter()
        starter.failNext = true
        let stale = Task { try await startup.value { try await starter.start() } }
        await starter.waitForStarted(1)
        startup.reset()

        starter.failNext = false
        let fresh = Task { try await startup.value { try await starter.start() } }
        await starter.waitForStarted(2)
        starter.open()
        await #expect(throws: CancellationError.self) { try await stale.value }
        #expect(try await fresh.value == 1002)
        // The stale failure left the fresh result in place.
        #expect(try await startup.value { try await starter.start() } == 1002)
        #expect(starter.runs == 2)
    }
}
