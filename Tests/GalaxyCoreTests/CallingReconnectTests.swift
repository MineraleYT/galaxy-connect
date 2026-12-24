import Foundation
import Testing
@testable import GalaxyCore

@Suite struct ReconnectBackoffTests {
    @Test func doublesUpToTheMaximum() {
        var backoff = ReconnectBackoff(initial: 1, maximum: 8, stableUptime: 60)
        #expect((0..<6).map { _ in backoff.nextDelay() } == [1, 2, 4, 8, 8, 8])
    }

    @Test func onlyARegistrationThatStayedUpStartsOver() {
        var backoff = ReconnectBackoff(initial: 1, maximum: 30, stableUptime: 60)
        _ = backoff.nextDelay()
        _ = backoff.nextDelay()
        backoff.connectionLost(after: 5) // dropped again right after registering: keep backing off
        #expect(backoff.nextDelay() == 4)
        backoff.connectionLost(after: 600)
        #expect(backoff.nextDelay() == 1)
    }

    @Test func manyAttemptsNeverOverflow() {
        var backoff = ReconnectBackoff(initial: 1, maximum: 30)
        for _ in 0..<10_000 { _ = backoff.nextDelay() }
        #expect(backoff.nextDelay() == 30)
    }
}

@MainActor @Suite struct ReconnectPacerTests {
    /// A pacer whose next wait would be 30 s.
    func offlineForAWhile() -> ReconnectPacer {
        var backoff = ReconnectBackoff(initial: 0.02, maximum: 30)
        for _ in 0..<20 { _ = backoff.nextDelay() }
        return ReconnectPacer(backoff: backoff)
    }

    @Test func networkReturnCutsTheWaitShort() async {
        let pacer = offlineForAWhile(), start = Date()
        var waits: [TimeInterval] = []
        Task { pacer.networkReturned() }
        await pacer.wait { waits.append($0) }
        #expect(waits == [30, 0.02])
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test func networkReturnDuringAnAttemptCountsForTheNextWait() async {
        let pacer = offlineForAWhile()
        var waits: [TimeInterval] = []
        pacer.networkReturned()
        await pacer.wait { waits.append($0) }
        await pacer.wait { waits.append($0) } // only once: then it backs off again
        #expect(waits == [0.02, 0.04])
    }

    @Test func turningCallsOffEndsTheWait() async {
        let pacer = offlineForAWhile(), start = Date()
        let waiting = Task { await pacer.wait() }
        try? await Task.sleep(nanoseconds: 20_000_000)
        waiting.cancel()
        await waiting.value
        #expect(Date().timeIntervalSince(start) < 5)
    }
}

/// Hands out a new scripted server for every connection, so a dropped one can be followed by a fresh one.
@MainActor final class ServerPool {
    private var made: [ScriptedSIP] = []
    /// Every host a connection was attempted to, including the ones that failed.
    private(set) var hosts: [String] = []
    private let make: @MainActor (String, Int) throws -> ScriptedSIP

    /// `make` gets the host and how many connections were opened before this one; throwing fails the attempt.
    init(_ make: @escaping @MainActor (String, Int) throws -> ScriptedSIP) { self.make = make }

    func connect(_ host: String) throws -> ScriptedSIP {
        hosts.append(host)
        let server = try make(host, made.count)
        made.append(server)
        return server
    }

    var servers: [ScriptedSIP] { made }
}

/// Holds the token the account would hand out now.
final class TokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = "TOKEN"
    var token: String {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

@MainActor @Suite struct CallingReconnectTests {
    nonisolated static func context(servers: [String], token: String) -> CallingAccountContext {
        let base = CallingRegistrarTests.context(servers: servers)
        return CallingAccountContext(userID: base.userID, installationID: base.installationID, lineID: base.lineID,
                                     primaryID: base.primaryID, servers: servers,
                                     headers: base.headers.merging(["Access-Token": token]) { $1 },
                                     entitlement: base.entitlement, deviceIDs: base.deviceIDs)
    }

    func waitFor(_ condition: @MainActor () -> Bool) async {
        let end = Date().addingTimeInterval(2)
        while !condition(), Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    func registrar(_ pool: ServerPool, servers: [String], tokens: TokenBox) -> SIPRegistrar {
        SIPRegistrar(context: Self.context(servers: servers, token: tokens.token), wlanNodeID: "",
                     connector: { host in try await pool.connect(host) }, timing: CallingRegistrarTests.fast,
                     contextProvider: { Self.context(servers: servers, token: tokens.token) })
    }

    @Test func registersAgainOnANewConnectionWithAFreshToken() async throws {
        let pool = ServerPool { _, _ in CallingRegistrarTests.friendlyServer() }
        let tokens = TokenBox()
        let registrar = registrar(pool, servers: ["a.example.invalid:1"], tokens: tokens)
        let closed = Notified()
        registrar.onClosed = { _ in closed.record("closed") }
        try await registrar.connectAndRegister()

        tokens.token = "TOKEN2" // the first one expired while registered
        pool.servers[0].close()
        await waitFor { closed.events.count == 1 }
        #expect(!registrar.registered)

        try await registrar.reconnect()
        #expect(registrar.registered && registrar.registerCount == 2)
        #expect(pool.servers.count == 2)
        let register = try #require(pool.servers[1].sent.last { $0.method == "REGISTER" && $0.header("expires") != "0" })
        #expect(register.header("access_token") == "TOKEN2")

        // The new registration reports its own loss too, so the owner can reconnect again.
        pool.servers[1].close()
        await waitFor { closed.events.count == 2 }
        #expect(closed.events.count == 2 && !registrar.registered)
    }

    @Test func startsFromTheServerThatWorkedLast() async throws {
        let pool = ServerPool { host, _ in
            if host.hasPrefix("a.") { throw GalaxyError.rejected("unreachable") }
            return CallingRegistrarTests.friendlyServer()
        }
        let registrar = registrar(pool, servers: ["a.example.invalid:1", "b.example.invalid:2"], tokens: TokenBox())
        let closed = Notified()
        registrar.onClosed = { _ in closed.record("closed") }
        try await registrar.connectAndRegister()
        #expect(registrar.serverIndex == 1)

        pool.servers.last?.close()
        await waitFor { closed.events.count == 1 }
        try await registrar.reconnect()
        #expect(pool.hosts == ["a.example.invalid:1", "b.example.invalid:2", "b.example.invalid:2"])
        #expect(registrar.registered)
        await registrar.stop()
    }

    @Test func refusedTokenEndsTheAttempt() async throws {
        let pool = ServerPool { _, count in CallingRegistrarTests.friendlyServer(registerStatus: count == 0 ? 200 : 403) }
        let registrar = registrar(pool, servers: ["a.example.invalid:1", "b.example.invalid:2"], tokens: TokenBox())
        let closed = Notified()
        registrar.onClosed = { _ in closed.record("closed") }
        try await registrar.connectAndRegister()
        pool.servers[0].close()
        await waitFor { closed.events.count == 1 }

        await #expect(throws: SIPRegistrar.RegistrarError.tokenRejected) { try await registrar.reconnect() }
        #expect(pool.servers.count == 2) // a refused token is final: the other server is not tried
        #expect(!registrar.registered && pool.servers[1].closed)
    }

    @Test func doesNothingWhileStillRegistered() async throws {
        let pool = ServerPool { _, _ in CallingRegistrarTests.friendlyServer() }
        let registrar = registrar(pool, servers: ["a.example.invalid:1"], tokens: TokenBox())
        try await registrar.connectAndRegister()
        try await registrar.reconnect()
        #expect(pool.servers.count == 1 && registrar.registerCount == 1)
        await registrar.stop()
    }
}
