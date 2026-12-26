import Foundation
import Testing
@testable import GalaxyConnect

/// The 2 s between a stalled start of Second screen and asking the tablet again.
/// In demo mode the tablet has no connection, so asking it again ends in `.failed`: that tells whether it was asked.
@Suite @MainActor struct SecondScreenRestartTests {
    private func waitingModel() throws -> AppModel {
        setenv("GALAXY_CONNECT_DEMO", "1", 1)
        setenv("GALAXY_CONNECT_DEMO_DOCKED", "1", 1)
        let model = AppModel()
        try #require(model.restartStalledSecondScreen())
        guard case .starting = model.secondScreen else { throw CancellationError() }
        return model
    }

    @Test func asksAgainWhenLeftAlone() async throws {
        let model = try waitingModel()
        try await Task.sleep(for: .seconds(3))
        guard case .failed = model.secondScreen else {
            Issue.record("The tablet was not asked again: \(model.secondScreen)")
            return
        }
    }

    /// What an "off" from the tablet does: it may only be answering the stop that the restart sent.
    @Test func offFromTheTabletDoesNotEndTheWait() async throws {
        let model = try waitingModel()
        model.endSecondScreenSession()
        guard case .starting = model.secondScreen else {
            Issue.record("The wait ended: \(model.secondScreen)")
            return
        }
        try await Task.sleep(for: .seconds(3))
        guard case .failed = model.secondScreen else {
            Issue.record("The tablet was not asked again: \(model.secondScreen)")
            return
        }
    }

    @Test func stopEndsTheWait() async throws {
        let model = try waitingModel()
        model.stopSecondScreen()
        #expect(model.secondScreen == .off)
        try await Task.sleep(for: .seconds(3))
        #expect(model.secondScreen == .off)
    }

    /// The old wait must not ask the tablet a second time over a newer start.
    @Test(arguments: [true, false]) func newStartIsLeftAlone(stoppedFirst: Bool) async throws {
        let model = try waitingModel()
        if stoppedFirst { model.stopSecondScreen() }
        model.requestSecondScreen()
        // What the controller reports once a real tablet was asked.
        model.secondScreen = .starting("New start")
        try await Task.sleep(for: .seconds(3))
        #expect(model.secondScreen == .starting("New start"))
    }
}
