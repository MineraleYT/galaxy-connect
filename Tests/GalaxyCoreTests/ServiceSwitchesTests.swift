import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import GalaxyCore

/// Calls and texts coming back on by themselves when the app opens again.
@MainActor @Suite struct ServiceSwitchesTests {
    final class Saved { var values: [CMCService: Bool] = [:] }

    let http = FakeCallServices()
    let journal = MemoryJournal()
    let store = MemoryStore()
    let saved = Saved()
    let account: SamsungAccount

    static let calls = ["callforking", "calllogv2"], texts = ["message", "msglogv2"]

    init() throws {
        try store.save(SamsungCredentials(authServer: "https://eu-auth2.samsungosp.com", masterToken: "MASTER",
                                          userID: "user1", loginID: "me@example.invalid", deviceID: "install-1"))
        account = SamsungAccount(http: http, store: store)
    }

    /// The app opens: what is on disk and on Samsung's side stays, the rest starts from nothing.
    func launch() -> CMCEnrollment {
        let saved = saved
        return CMCEnrollment(account: account, journal: journal,
                             switches: ServiceSwitches(load: { saved.values[$0] ?? false }, save: { saved.values[$0] = $1 }),
                             retries: [.milliseconds(20), .milliseconds(20), .milliseconds(20)])
    }

    func pacer() -> ReconnectPacer { ReconnectPacer(backoff: ReconnectBackoff(initial: 0.01, maximum: 0.02)) }

    /// What the app does at launch once the account is there.
    func resume(_ line: CMCEnrollment) async throws {
        line.recoverLeftoverInBackground()
        let tasks = CMCService.allCases.filter { line.switches[$0] }.map { service in
            Task { try await line.connect(service, pacer: pacer()) }
        }
        for task in tasks { _ = try await task.value }
    }

    func turnOn(_ services: CMCService..., in line: CMCEnrollment) async throws {
        for service in services {
            line.switches[service] = true
            _ = try await line.connect(service, pacer: pacer())
        }
    }

    func count(_ method: String) -> Int { http.log.filter { $0.hasPrefix(method) && $0.contains("/devices") }.count }

    func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition())
    }

    @Test func offTheFirstTimeAndRememberedOneByOne() {
        let first = launch().switches
        #expect(!first.isAnyOn && saved.values.isEmpty)
        first[.texts] = true
        let second = launch().switches
        #expect(second[.texts] && !second[.calls])
        second[.calls] = true
        second[.texts] = false
        let third = launch().switches
        #expect(third[.calls] && !third[.texts])
        // Demo mode has switches of its own.
        let demo = ServiceSwitches()
        #expect(!demo.isAnyOn)
        demo[.texts] = true
        #expect(demo[.texts] && !launch().switches[.texts])
    }

    @Test func oneOnComesBackAlone() async throws {
        try await turnOn(.texts, in: launch()) // then the app quits
        let next = launch()
        #expect(!next.hasLeftover)
        try await resume(next)
        #expect(next.services == [.texts] && http.enrolled.count == 1 && journal.current != nil)
        #expect(http.services[http.enrolled[0]] == Self.texts)
    }

    @Test func bothOnComeBackOnOneDeviceAfterACrash() async throws {
        try await turnOn(.calls, .texts, in: launch()) // then the app dies
        let next = launch()
        try await resume(next)
        #expect(next.services == [.calls, .texts] && http.enrolled.count == 1)
        #expect(http.services[http.enrolled[0]] == Self.calls + Self.texts)
        // The old device was replaced once, and no cleanup came after it.
        try await Task.sleep(for: .milliseconds(150))
        #expect(http.enrolled.count == 1 && count("DELETE") == 1 && journal.current != nil)
    }

    @Test func bothOffTheLeftoverIsCleaned() async throws {
        let line = launch()
        try await turnOn(.calls, in: line)
        line.switches[.calls] = false // turned off, and the app dies before Samsung knows
        let next = launch()
        #expect(next.hasLeftover)
        try await resume(next)
        try await eventually { http.enrolled.isEmpty && journal.current == nil }
    }

    @Test func noNetworkAtLaunchIsWaitedOut() async throws {
        try await turnOn(.calls, .texts, in: launch())
        http.offline = true
        let next = launch()
        var failures = 0
        let calls = Task { try await next.connect(.calls, pacer: pacer(), onRetry: { _ in failures += 1 }) }
        let texts = Task { try await next.connect(.texts, pacer: pacer()) }
        try await eventually { failures >= 3 }
        #expect(next.services.isEmpty && next.switches[.calls] && next.switches[.texts])
        #expect(try await next.recoverLeftover() == false) // the Calls page opened meanwhile
        http.lock.withLock { http.offline = false }
        _ = try await calls.value
        _ = try await texts.value
        #expect(http.enrolled.count == 1 && http.services[http.enrolled[0]] == Self.calls + Self.texts)
    }

    @Test func turnedOffWhileConnectingStaysOff() async throws {
        try await turnOn(.texts, in: launch())
        http.offline = true
        let next = launch()
        var failures = 0
        let texts = Task { try await next.connect(.texts, pacer: pacer(), onRetry: { _ in failures += 1 }) }
        try await eventually { failures >= 1 }
        next.switches[.texts] = false
        texts.cancel()
        await #expect(throws: CancellationError.self) { _ = try await texts.value }
        #expect(next.services.isEmpty && !launch().switches.isAnyOn)
        // The network is back: the device of the last run goes, and nothing is enrolled again.
        http.lock.withLock { http.offline = false }
        try await next.disable(.texts)
        next.recoverLeftoverInBackground()
        try await eventually { http.enrolled.isEmpty && journal.current == nil }
        #expect(count("POST") == 1)
    }

    @Test func turnedOffDuringTheTryThatWorksLeavesNothing() async throws {
        let line = launch()
        line.switches[.calls] = true
        var running: Task<CallingAccountContext, Error>?
        let turnOff = { @MainActor in
            line.switches[.calls] = false
            running?.cancel()
        }
        http.onEnrollment = { await turnOff() }
        let calls = Task { try await line.connect(.calls, pacer: pacer()) }
        running = calls
        await #expect(throws: CancellationError.self) { _ = try await calls.value }
        #expect(http.enrolled.count == 1) // that try could not be taken back
        try await line.disable(.calls)
        #expect(http.enrolled.isEmpty && journal.current == nil && line.services.isEmpty)
    }

    @Test func signingOutForgetsBothAndRemovesTheDevice() async throws {
        let line = launch()
        try await turnOn(.calls, .texts, in: line)
        for service in CMCService.allCases { line.switches[service] = false }
        try store.delete()
        try? await line.disable(.calls)
        try await line.disable(.texts)
        #expect(http.enrolled.isEmpty && journal.current == nil && !launch().switches.isAnyOn)
    }

    @Test func aPermanentErrorEndsTheTriesButNotTheChoice() async throws {
        http.rejectEnrollment = true
        let line = launch()
        line.switches[.texts] = true
        var failures = 0
        await #expect(throws: GalaxyError.self) { _ = try await line.connect(.texts, pacer: pacer(), onRetry: { _ in failures += 1 }) }
        #expect(failures == 0 && launch().switches[.texts])
    }

    @Test func whatIsWorthWaitingFor() {
        func http(_ status: Int) -> SamsungHTTPError { SamsungHTTPError(status: status, path: "/", code: nil) }
        for error: Error in [URLError(.notConnectedToInternet), http(429), http(408), http(503), GalaxyError.malformed("x")] {
            #expect(!ServiceFailure.isPermanent(error))
        }
        for error: Error in [GalaxyError.rejected("scaduto"), http(401), http(403), http(404)] { #expect(ServiceFailure.isPermanent(error)) }
        // A calls server that does not answer is a `rejected` too.
        #expect(!ServiceFailure.isPermanentRegistration(GalaxyError.rejected("non risponde")))
        #expect(!ServiceFailure.isPermanentRegistration(SIPRegistrar.RegistrarError.rejected(503)))
        #expect(ServiceFailure.isPermanentRegistration(SIPRegistrar.RegistrarError.rejected(404)))
        #expect(ServiceFailure.isPermanentRegistration(SIPRegistrar.RegistrarError.tokenRejected))
    }
}
