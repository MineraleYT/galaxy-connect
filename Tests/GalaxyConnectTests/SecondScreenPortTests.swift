import Foundation
import Network
import Testing
@testable import GalaxyConnect

/// Second screen's two servers on the Mac when it starts again right after a stop: macOS frees a
/// cancelled listener's port only a moment later. The controller is the real one; only the ports
/// and the tablet's side are the tests'.
@Suite(.serialized) @MainActor struct SecondScreenPortTests {
    private let controller = SecondScreenController()
    private let rtsp: UInt16
    private let uibc: UInt16

    init() async throws {
        rtsp = try await Self.freePort(in: 10_000..<15_000)
        uibc = try await Self.freePort(in: 15_000..<20_000)
    }

    private static func port(_ value: UInt16) -> NWEndpoint.Port { NWEndpoint.Port(rawValue: value)! }

    /// A port nothing listens on, in a range that macOS and the other tests don't pick from.
    private static func freePort(in range: Range<UInt16>) async throws -> UInt16 {
        for _ in 0..<50 {
            let value = UInt16.random(in: range)
            if await !answers(value) { return value }
        }
        throw CancellationError()
    }

    /// Whether a server on the Mac takes a connection to `value`.
    private static func answers(_ value: UInt16) async -> Bool {
        let connection = NWConnection(host: "127.0.0.1", port: port(value), using: .tcp)
        defer { connection.cancel() }
        return await withCheckedContinuation { continuation in
            let finished = OneShot()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: if finished.set() { continuation.resume(returning: true) }
                case .waiting, .failed, .cancelled: if finished.set() { continuation.resume(returning: false) }
                default: break
                }
            }
            connection.start(queue: .main)
        }
    }

    /// Another program that listens on `value`.
    private static func hold(_ value: UInt16) async throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port(value))
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { $0.cancel() }
        listener.start(queue: .main)
        try await wait { listener.state == .ready }
        return listener
    }

    private static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<1000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CancellationError()
    }

    private func start(_ reachTablet: @escaping () async -> Void) {
        controller.start(model: nil, rtspPort: rtsp, uibcPort: uibc) { _ in await reachTablet() }
    }

    private var isStarting: Bool {
        if case .starting = controller.state { return true }
        return false
    }

    private var hasFailed: Bool {
        if case .failed = controller.state { return true }
        return false
    }

    /// Starts again over a session that is still open, as "Riprova" does after the tablet did not
    /// answer: by the time the tablet is asked to connect, both servers must be there.
    @Test func bothServersAnswerAfterEachRestart() async throws {
        var reached = 0
        var answered = 0
        for round in 1...20 {
            start {
                if await Self.answers(rtsp), await Self.answers(uibc) { answered += 1 }
                reached += 1
            }
            try await Self.wait { reached == round }
        }
        #expect(answered == 20)
        #expect(isStarting)
        controller.stop()
    }

    /// The old session is replaced several times in one turn: only the last one reaches the tablet.
    @Test func lastStartWins() async throws {
        var reached: [Int] = []
        for number in 1...5 { start { reached.append(number) } }
        try await Self.wait { !reached.isEmpty }
        #expect(await Self.answers(rtsp))
        #expect(await Self.answers(uibc))
        try await Task.sleep(for: .milliseconds(100))
        #expect(reached == [5])
        #expect(isStarting)
        controller.stop()
    }

    @Test(arguments: [false, true]) func portHeldByAnotherProgramEndsTheSession(uibcHeld: Bool) async throws {
        let other = try await Self.hold(uibcHeld ? uibc : rtsp)
        defer { other.cancel() }
        var reached = false
        start { reached = true }
        try await Self.wait { hasFailed }
        #expect(!reached)
        // The first server does not stay behind.
        if uibcHeld {
            for _ in 0..<100 where await Self.answers(rtsp) { try await Task.sleep(for: .milliseconds(10)) }
            #expect(await !Self.answers(rtsp))
        }
    }

    /// Stopped while it waits for the port: off at once, and nothing happens later, not even once the port is free.
    @Test func stopDuringTheWaitWins() async throws {
        let other = try await Self.hold(rtsp)
        var reached = false
        start { reached = true }
        try await Task.sleep(for: .milliseconds(100))
        controller.stop()
        #expect(controller.state == .off)
        other.cancel()
        // Longer than the wait for a port in use.
        try await Task.sleep(for: .seconds(3))
        #expect(controller.state == .off)
        #expect(!reached)
        #expect(await !Self.answers(rtsp))
    }

    /// Started again while it waits for the port: only the new session goes on once the port is free.
    @Test func startDuringTheWaitWins() async throws {
        let other = try await Self.hold(rtsp)
        var reached: [String] = []
        start { reached.append("old") }
        try await Task.sleep(for: .milliseconds(100))
        start { reached.append("new") }
        other.cancel()
        try await Self.wait { !reached.isEmpty }
        try await Task.sleep(for: .seconds(3))
        #expect(reached == ["new"])
        #expect(isStarting)
        #expect(await Self.answers(rtsp))
        #expect(await Self.answers(uibc))
        controller.stop()
    }
}
