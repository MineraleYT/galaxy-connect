import Foundation
import Testing
@testable import GalaxyCore

/// The hotspot join (#110): superseded work must not write its result, and a
/// second Location prompt must not leak the first one's continuation.
@MainActor @Suite struct LatestTaskTests {
    /// Waits for `condition` without sleeping: lets other main-actor work run.
    private func until(_ condition: () -> Bool) async {
        for _ in 0..<10_000 where !condition() { await Task.yield() }
    }

    @Test func cancelledWorkCannotOverwriteNewerWork() async {
        let work = LatestTask()
        var state = "idle"
        let answer = PendingAnswer()
        var oldFinished = false
        // A join that is waiting when the user asks again.
        work.run { isCurrent in
            do { try await answer.wait {} } catch {
                #expect(error is CancellationError)
                if isCurrent() { state = "idle" }
            }
            oldFinished = true
        }
        await until { answer.isWaiting }
        state = "requesting"
        work.run { _ in }
        await until { oldFinished }
        #expect(oldFinished)
        #expect(state == "requesting")
    }

    @Test func currentWorkCanReport() async {
        let work = LatestTask()
        var reported = false
        var current = false
        work.run { isCurrent in
            await Task.yield()
            current = isCurrent()
            reported = true
        }
        await until { reported }
        #expect(current)
    }

    @Test func cancelEndsReporting() async {
        let work = LatestTask()
        let answer = PendingAnswer()
        var current: Bool?
        work.run { isCurrent in
            try? await answer.wait {}
            current = isCurrent()
        }
        await until { answer.isWaiting }
        work.cancel()
        await until { current != nil }
        #expect(current == false)
        #expect(!answer.isWaiting)
    }
}

// A leaked continuation shows up as a wait that never ends: fail instead of hanging.
@MainActor @Suite(.timeLimit(.minutes(1))) struct PendingAnswerTests {
    private func until(_ condition: () -> Bool) async {
        for _ in 0..<10_000 where !condition() { await Task.yield() }
    }

    private struct Denied: Error {}

    @Test func answerResumesTheWait() async throws {
        let answer = PendingAnswer()
        var asked = 0
        let waiting = Task { @MainActor in try await answer.wait { asked += 1 } }
        await until { answer.isWaiting }
        #expect(asked == 1)
        answer.answer(.success(()))
        try await waiting.value
        #expect(!answer.isWaiting)
    }

    @Test func answerCarriesAFailure() async {
        let answer = PendingAnswer()
        let waiting = Task { @MainActor in try await answer.wait {} }
        await until { answer.isWaiting }
        answer.answer(.failure(Denied()))
        await #expect(throws: Denied.self) { try await waiting.value }
    }

    @Test func secondWaitEndsTheFirst() async throws {
        let answer = PendingAnswer()
        let first = Task { @MainActor in try await answer.wait {} }
        await until { answer.isWaiting }
        let second = Task { @MainActor in try await answer.wait {} }
        // The first wait ends at once, before anyone answers.
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(answer.isWaiting)
        answer.answer(.success(()))
        try await second.value
        #expect(!answer.isWaiting)
    }

    @Test func cancellingTheTaskEndsItsWait() async {
        let answer = PendingAnswer()
        let waiting = Task { @MainActor in try await answer.wait {} }
        await until { answer.isWaiting }
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        #expect(!answer.isWaiting)
        // A late answer for nobody is ignored.
        answer.answer(.success(()))
    }

    @Test func alreadyCancelledTaskDoesNotAsk() async {
        let answer = PendingAnswer()
        var asked = false
        let waiting = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try await answer.wait { asked = true }
        }
        await #expect(throws: CancellationError.self) { try await waiting.value }
        #expect(!asked)
        #expect(!answer.isWaiting)
    }
}
