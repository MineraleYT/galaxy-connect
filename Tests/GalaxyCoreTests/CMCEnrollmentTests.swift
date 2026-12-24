import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import GalaxyCore

/// Calls and texts on one device, as the app turns them on and off.
@MainActor @Suite struct CMCEnrollmentTests {
    let http = FakeCallServices()
    let journal = MemoryJournal()
    let store = MemoryStore()
    let account: SamsungAccount

    static let calls = ["callforking", "calllogv2"], texts = ["message", "msglogv2"]

    init() throws {
        try store.save(SamsungCredentials(authServer: "https://eu-auth2.samsungosp.com", masterToken: "MASTER",
                                          userID: "user1", loginID: "me@example.invalid", deviceID: "install-1"))
        account = SamsungAccount(http: http, store: store)
    }

    func enrollment(retries: [Duration] = []) -> CMCEnrollment {
        CMCEnrollment(account: account, journal: journal, switches: ServiceSwitches(), retries: retries)
    }

    func count(_ method: String) -> Int { http.log.filter { $0.hasPrefix(method) && $0.contains("/devices") }.count }

    func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition())
    }

    @Test func servicesComeAndGoOnOneDevice() async throws {
        let line = enrollment()
        let id = try await line.enable(.calls).deviceID
        _ = try await line.enable(.texts)
        #expect(http.services[id] == Self.calls + Self.texts)
        try await line.disable(.calls)
        #expect(http.services[id] == Self.texts && http.enrolled == [id] && line.services == [.texts])
        try await line.disable(.texts)
        #expect(http.enrolled.isEmpty && journal.current == nil && line.services.isEmpty && !line.hasLeftover)
        #expect(count("POST") == 1 && count("PUT") == 2 && count("DELETE") == 1)
    }

    @Test func turnedOnTogetherTheyDoNotOverwriteEachOther() async throws {
        let line = enrollment()
        async let calls = line.enable(.calls)
        async let texts = line.enable(.texts)
        let id = try await calls.deviceID
        _ = try await texts
        #expect(http.services[id] == Self.calls + Self.texts && count("POST") == 1)
        // Both off together too (sign out).
        async let first: Void = line.disable(.calls)
        async let second: Void = line.disable(.texts)
        _ = try await (first, second)
        #expect(http.enrolled.isEmpty && journal.current == nil)
    }

    @Test func turningOffAfterTheTokenExpiredUsesANewOne() async throws {
        http.numbersTokens = true
        let line = enrollment()
        _ = try await line.enable(.texts)
        http.expiredTokens = ["PHONE1"]
        try await line.disable(.texts)
        #expect(http.enrolled.isEmpty && journal.current == nil)
    }

    @Test func signedOutTheDeviceIsStillRemoved() async throws {
        let line = enrollment()
        _ = try await line.enable(.calls)
        _ = try await line.enable(.texts)
        try store.delete()
        await #expect(throws: GalaxyError.self) { try await line.disable(.calls) } // can't be updated any more
        try await line.disable(.texts)
        #expect(http.enrolled.isEmpty && journal.current == nil)
    }

    @Test func anotherAccountIsNeverEnrolledByTurningOff() async throws {
        let line = enrollment()
        _ = try await line.enable(.calls)
        _ = try await line.enable(.texts)
        await #expect(throws: GalaxyError.self) {
            try await account.enrollDevice(for: [.texts], journal: journal, replacingLeftover: false, onlyFor: "someone-else")
        }
        #expect(count("POST") == 1 && count("PUT") == 1)
    }

    @Test func failedUpdateIsRetriedInTheBackground() async throws {
        let line = enrollment(retries: [.milliseconds(20), .milliseconds(20), .milliseconds(20)])
        let id = try await line.enable(.calls).deviceID
        _ = try await line.enable(.texts)
        http.failing = ("PUT", 503)
        await #expect(throws: SamsungHTTPError.self) { try await line.disable(.texts) }
        #expect(http.services[id] == Self.calls + Self.texts && line.services == [.calls])
        http.lock.withLock { http.failing = nil }
        try await eventually { http.services[id] == Self.calls }
    }

    @Test func failedRemovalIsRetriedInTheBackground() async throws {
        let line = enrollment(retries: [.milliseconds(20), .milliseconds(20), .milliseconds(20)])
        _ = try await line.enable(.texts)
        http.failing = ("DELETE", 503)
        await #expect(throws: SamsungHTTPError.self) { try await line.disable(.texts) }
        #expect(journal.current != nil && line.hasLeftover)
        http.lock.withLock { http.failing = nil }
        try await eventually { http.enrolled.isEmpty && journal.current == nil }
    }

    @Test func crashWithTextsOnIsCleanedAtTheNextStart() async throws {
        _ = try await enrollment().enable(.texts) // and the app dies
        let next = enrollment()
        #expect(next.hasLeftover)
        next.recoverLeftoverInBackground()
        try await eventually { http.enrolled.isEmpty && journal.current == nil }
    }

    @Test func turnedOnAtTheNextStartKeepsTheNewDevice() async throws {
        _ = try await enrollment().enable(.texts) // and the app dies
        let next = enrollment()
        next.recoverLeftoverInBackground()
        let id = try await next.enable(.calls).deviceID
        #expect(try await next.recoverLeftover() == false)
        #expect(http.enrolled == [id] && http.services[id] == Self.calls && journal.current != nil)
    }

    @Test func enrollmentWithALostAnswerIsStillRecorded() async throws {
        http.failing = ("POST", nil)
        let line = enrollment()
        await #expect(throws: URLError.self) { try await line.enable(.texts) }
        #expect(http.enrolled.count == 1 && line.hasLeftover)
        http.lock.withLock { http.failing = nil }
        #expect(try await line.recoverLeftover())
        #expect(http.enrolled.isEmpty && journal.current == nil)
    }
}
