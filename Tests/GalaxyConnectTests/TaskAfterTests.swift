import Testing
@testable import GalaxyConnect

@Suite @MainActor struct TaskAfterTests {
    @Test func runsAfterTheDelay() async {
        var ran = false
        let start = ContinuousClock.now
        let task = Task.after(.milliseconds(50)) { ran = true }
        #expect(!ran)
        await task.value
        #expect(ran)
        #expect(ContinuousClock.now - start >= .milliseconds(50))
    }

    /// Cancelling ends the wait at once, so a missing check would run the body right then.
    @Test func neverRunsOnceCancelled() async {
        var ran = false
        let task = Task.after(.seconds(60)) { ran = true }
        task.cancel()
        await task.value
        #expect(!ran)
    }
}
