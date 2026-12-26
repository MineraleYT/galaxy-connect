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

    /// Every request of one try at enrolling a device that is not there yet, with a new token.
    static let enrollmentTry = [
        "GET eu-auth2.samsungosp.com/auth/oauth2/v2/authorize", "POST eu-auth2.samsungosp.com/auth/oauth2/token",
        "GET acs.samsungmdec.com/1.0/users/user1/localacsaddress", "GET acs-eu.samsungmdec.com/1.0/defaultentitlementserveraddress",
        "GET es-eu.samsungmdec.com/1.0/users/user1", "GET acs-eu.samsungmdec.com/1.0/users/user1/lines/LINE1/deviceconfiguration",
        "POST es-eu.samsungmdec.com/1.0/users/user1/lines/LINE1/devices",
    ]

    /// Samsung answers 401 to the first `times` enrollments: the token of each stops being good just before.
    func refuseEnrollments(_ times: Int) {
        http.numbersTokens = true
        http.onEnrollment = { [http, journal] in
            #expect(journal.current != nil) // recorded before asking
            http.lock.withLock { if http.tokens <= times { http.expiredTokens.insert("PHONE\(http.tokens)") } }
        }
    }

    @Test func enrollmentRefusedOnceIsTriedAgainWithANewToken() async throws {
        refuseEnrollments(1)
        let context = try await account.enrollDevice(for: [.calls], journal: journal, replacingLeftover: true, onlyFor: "user1")
        #expect(http.log == Self.enrollmentTry + Self.enrollmentTry)
        #expect(context.headers["Access-Token"] == "PHONE2")
        #expect(http.enrolled == [context.deviceID] && journal.current != nil)
    }

    @Test func enrollmentRefusedTwiceFails() async throws {
        refuseEnrollments(2)
        let error = await #expect(throws: SamsungHTTPError.self) {
            try await account.enrollDevice(for: [.calls], journal: journal, replacingLeftover: true)
        }
        #expect(error?.status == 401 && http.log == Self.enrollmentTry + Self.enrollmentTry)
        #expect(http.enrolled.isEmpty && journal.current == nil)
    }

    @Test func newTokenRefusedBeforeTheEnrollmentIsNotTriedAgain() async throws {
        http.numbersTokens = true
        http.expiredTokens = ["PHONE1"]
        await #expect(throws: SamsungHTTPError.self) {
            try await account.enrollDevice(for: [.calls], journal: journal, replacingLeftover: true)
        }
        #expect(http.log == Array(Self.enrollmentTry.prefix(3)) && journal.current == nil)
    }

    @Test func anotherAccountIsNotEnrolledByTheSecondTry() async throws {
        http.numbersTokens = true
        http.onEnrollment = { [http, store] in
            http.lock.withLock { http.expiredTokens = ["PHONE1"] }
            try? store.save(SamsungCredentials(authServer: "https://eu-auth2.samsungosp.com", masterToken: "MASTER",
                                               userID: "user2", loginID: "other@example.invalid", deviceID: "install-1"))
        }
        await #expect(throws: GalaxyError.self) {
            try await account.enrollDevice(for: [.calls], journal: journal, replacingLeftover: true, onlyFor: "user1")
        }
        #expect(http.tokens == 2 && count("POST") == 1 && http.enrolled.isEmpty && journal.current == nil)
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

    /// The answer is lost: Samsung may have added texts, which are not on.
    @Test func failedAdditionIsTakenBackInTheBackground() async throws {
        let line = enrollment(retries: [.milliseconds(20), .milliseconds(20), .milliseconds(20)])
        let id = try await line.enable(.calls).deviceID
        http.failing = ("PUT", nil)
        await #expect(throws: URLError.self) { try await line.enable(.texts) }
        #expect(http.services[id] == Self.calls + Self.texts && line.services == [.calls])
        http.lock.withLock { http.failing = nil }
        try await eventually { http.services[id] == Self.calls }
        #expect(line.services == [.calls] && http.enrolled == [id] && count("POST") == 1)
    }

    @Test func failingRetriesRunOutWithoutStartingNewOnes() async throws {
        let line = enrollment(retries: [.milliseconds(20), .milliseconds(20)])
        _ = try await line.enable(.calls)
        http.failing = ("PUT", 503)
        await #expect(throws: SamsungHTTPError.self) { try await line.enable(.texts) }
        try await eventually { count("PUT") == 3 } // the change, then the two retries
        try await Task.sleep(for: .milliseconds(200))
        #expect(count("PUT") == 3 && line.services == [.calls])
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
