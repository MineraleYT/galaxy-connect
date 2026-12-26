import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import GalaxyCore

final class MemoryJournal: CallingJournal, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    var current: Data? { lock.withLock { data } }
    func load() throws -> Data? { lock.withLock { data } }
    func save(_ data: Data) throws { lock.withLock { self.data = data } }
    func delete() throws { lock.withLock { data = nil } }
}

/// Scripted Samsung call services (account, ACS, entitlement server).
final class FakeCallServices: HTTPClient, @unchecked Sendable {
    let lock = NSLock()
    var log: [String] = []
    var requests: [URLRequest] = []
    var entitlementHost = "es-eu.samsungmdec.com"
    var enrolled: [String] = []
    /// The services each enrolled device declares, from its last POST or PUT.
    var services: [String: [String]] = [:]
    var rejectEnrollment = false
    /// Runs while Samsung enrolls a device.
    var onEnrollment: (@Sendable () async -> Void)?
    /// The Mac has no network.
    var offline = false
    /// Answers with this status, or with no answer at all, whatever `method` asks of the devices.
    var failing: (method: String, status: Int?)?
    /// Each sign-in gives a token of its own, and these ones are no longer good.
    var numbersTokens = false
    var tokens = 0
    var expiredTokens: Set<String> = []
    /// Answers for the message store, by request.
    var store: (@Sendable (URLRequest) -> (Int, Any))?

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        let route = (request.httpMethod ?? "GET") + " " + url.host! + url.path
        lock.withLock { log.append(route); requests.append(request) }
        if lock.withLock({ offline }) { throw URLError(.notConnectedToInternet) }
        let failure = url.path.contains("/devices") ? lock.withLock { failing } : nil
        if let failure, failure.method == request.httpMethod {
            guard let status = failure.status else {
                _ = respond(route, request) // done by Samsung, but the answer is lost
                throw URLError(.timedOut)
            }
            return (Data("{}".utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        if request.httpMethod == "POST", url.path.hasSuffix("/devices") { await onEnrollment?() }
        let (status, object) = respond(route, request)
        return (try JSONSerialization.data(withJSONObject: object),
                HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    func respond(_ route: String, _ request: URLRequest) -> (Int, Any) {
        if let token = request.value(forHTTPHeaderField: "Access-Token"), expiredTokens.contains(token) { return (401, [:]) }
        if request.url!.host == "nms.samsungmdec.com", let store { return store(request) }
        switch route.replacingOccurrences(of: "/users/user2", with: "/users/user1") { // both accounts have the same line
        case "GET eu-auth2.samsungosp.com/auth/oauth2/v2/authorize":
            let query = request.url!.query!
            #expect(query.contains("client_id=8f9l37bswj") && query.contains("userauth_token=MASTER"))
            #expect(!query.contains("scope"))
            return (200, ["code": "PHONECODE"])
        case "POST eu-auth2.samsungosp.com/auth/oauth2/token":
            #expect(String(decoding: request.httpBody!, as: UTF8.self).contains("code=PHONECODE"))
            let count = lock.withLock { tokens += 1; return tokens }
            return (200, ["access_token": numbersTokens ? "PHONE\(count)" : "PHONE", "expires_in": 3600])
        case "GET acs.samsungmdec.com/1.0/users/user1/localacsaddress":
            return (200, ["local_acs_address": "acs-eu.samsungmdec.com"])
        case "GET acs-eu.samsungmdec.com/1.0/defaultentitlementserveraddress":
            return (200, ["entitlement_server_address": "https://\(entitlementHost)"])
        case "GET \(entitlementHost)/1.0/users/user1":
            return (200, ["line": [["line_id": "LINE1", "device": phoneDevices()]]])
        case "GET acs-eu.samsungmdec.com/1.0/users/user1/lines/LINE1/deviceconfiguration":
            #expect(request.value(forHTTPHeaderField: "Auth-Device-Id") == "PRIMARY")
            return (200, ["configurations": ["pcscf_address_list": ["ims1.example.invalid:5061", "ims2.example.invalid:5061"],
                                            "nms_address": "nms.samsungmdec.com"]])
        case "POST \(entitlementHost)/1.0/users/user1/lines/LINE1/devices":
            if rejectEnrollment { return (200, ["response": ["result": false]]) }
            let body = try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let id = body["device_id"] as! String
            #expect(id.hasPrefix("pc_") && body["device_type"] as? String == "PC")
            lock.withLock { enrolled.append(id); services[id] = body["active_services"] as? [String] }
            return (200, ["response": ["result": true]])
        default:
            if route.hasPrefix("PUT \(entitlementHost)/1.0/users/user1/lines/LINE1/devices/pc_") {
                let id = String(route.split(separator: "/").last!)
                #expect(request.value(forHTTPHeaderField: "Auth-Device-Id") == id)
                let body = try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                #expect(body["device_id"] as? String == id)
                guard lock.withLock({ enrolled.contains(id) }) else { return (404, [:]) }
                lock.withLock { services[id] = body["active_services"] as? [String] }
                return (200, ["response": ["result": true]])
            }
            if route.hasPrefix("DELETE \(entitlementHost)/1.0/users/user1/lines/LINE1/devices/pc_") {
                let id = String(route.split(separator: "/").last!)
                #expect(request.value(forHTTPHeaderField: "Auth-Device-Id") == id)
                let had = lock.withLock { enrolled.contains(id) }
                lock.withLock { enrolled.removeAll { $0 == id } }
                return had ? (200, ["response": ["result": true]]) : (404, [:])
            }
            Issue.record("unexpected \(route)")
            return (500, [:])
        }
    }

    /// Lists this id as enrolled even when it isn't (a stale device list).
    var respondEnrolledAnyway: String?

    func phoneDevices() -> [[String: Any]] {
        let ids = lock.withLock { enrolled + (respondEnrolledAnyway.map { enrolled.contains($0) ? [] : [$0] } ?? []) }
        return [["device_id": "PRIMARY", "device_type": "Phone"], ["device_id": "BOOK", "device_type": "PC"]]
            + ids.map { ["device_id": $0, "device_type": "PC"] }
    }
}

@Suite struct CallingAccountTests {
    func makeAccount(_ http: FakeCallServices) throws -> SamsungAccount {
        let store = MemoryStore()
        try store.save(SamsungCredentials(authServer: "https://eu-auth2.samsungosp.com", masterToken: "MASTER",
                                          userID: "user1", loginID: "me@example.invalid", deviceID: "install-1"))
        return SamsungAccount(http: http, store: store)
    }

    @Test func discoversLineServersAndPrimaryPhone() async throws {
        let http = FakeCallServices()
        let context = try await makeAccount(http).callingContext()
        #expect(context.lineID == "LINE1" && context.primaryID == "PRIMARY")
        #expect(context.servers == ["ims1.example.invalid:5061", "ims2.example.invalid:5061"])
        #expect(context.headers["Access-Token"] == "PHONE" && context.headers["Auth-Server-Url"] == "eu-auth2.samsungosp.com")
        #expect(!context.isEnrolled)
        #expect(context.deviceID.hasPrefix("pc_") && context.deviceID.count == 35)
    }

    @Test func phoneTokenIsCachedBetweenContexts() async throws {
        let http = FakeCallServices()
        let account = try makeAccount(http)
        _ = try await account.callingContext()
        let context = try await account.callingContext()
        #expect(http.log.filter { $0.hasSuffix("/auth/oauth2/token") }.count == 1)
        await account.forgetCallingToken(of: context)
        _ = try await account.callingContext()
        #expect(http.log.filter { $0.hasSuffix("/auth/oauth2/token") }.count == 2)
    }

    @Test func leaseEnrollsOnlyOwnDeviceAndReleaseRemovesIt() async throws {
        let http = FakeCallServices()
        let account = try makeAccount(http)
        let journal = MemoryJournal()
        let context = try await account.enrollDevice(for: [.calls], journal: journal, replacingLeftover: true)
        #expect(http.enrolled == [context.deviceID])
        let stored = try #require(journal.current)
        let entry = try #require(try JSONSerialization.jsonObject(with: stored) as? [String: String])
        #expect(entry["device"] == context.deviceID)

        try await account.releaseCallingLease(context, journal: journal)
        #expect(http.enrolled.isEmpty && journal.current == nil)
        // The primary phone and the other PC were never touched.
        #expect(http.log.filter { $0.hasPrefix("DELETE") }.allSatisfy { $0.contains("/devices/pc_") })
    }

    @Test func leftoverEnrollmentIsRemovedThenRenewed() async throws {
        let http = FakeCallServices()
        let account = try makeAccount(http)
        let journal = MemoryJournal()
        let first = try await account.enrollDevice(for: [.calls], journal: journal, replacingLeftover: true)
        // The app died: enrollment and journal are both still there.
        _ = try await account.enrollDevice(for: [.calls], journal: journal, replacingLeftover: true)
        let log = http.log.filter { $0.contains("/devices") }
        #expect(log.contains { $0.hasPrefix("DELETE") && $0.hasSuffix(first.deviceID) })
        #expect(http.enrolled == [first.deviceID])
    }

    @Test func presentWithoutJournalIsUpdatedNotDuplicated() async throws {
        let http = FakeCallServices()
        let account = try makeAccount(http)
        let first = try await account.callingContext()
        http.enrolled = [first.deviceID]
        _ = try await account.enrollDevice(for: [.calls], journal: MemoryJournal(), replacingLeftover: true)
        #expect(!http.log.contains { $0.hasPrefix("POST") && $0.hasSuffix("/devices") })
        #expect(http.services[first.deviceID] == ["callforking", "calllogv2"])
    }

    @Test func oneDeviceCarriesCallsAndTexts() async throws {
        let http = FakeCallServices()
        let account = try makeAccount(http)
        let journal = MemoryJournal()
        let context = try await account.enrollDevice(for: [.texts], journal: journal, replacingLeftover: true)
        #expect(http.services[context.deviceID] == ["message", "msglogv2"])
        _ = try await account.enrollDevice(for: [.texts, .calls], journal: journal, replacingLeftover: false)
        _ = try await account.enrollDevice(for: [.calls], journal: journal, replacingLeftover: false)
        #expect(http.services[context.deviceID] == ["callforking", "calllogv2"])
        // One device all along: one POST, then updates in place, nothing removed.
        #expect(http.log.filter { $0.hasPrefix("POST") && $0.hasSuffix("/devices") }.count == 1)
        #expect(http.log.filter { $0.hasPrefix("PUT") }.count == 2)
        #expect(!http.log.contains { $0.hasPrefix("DELETE") })
        #expect(http.enrolled == [context.deviceID] && journal.current != nil)
    }

    @Test func updateOfADeviceRemovedMeanwhileEnrollsItAgain() async throws {
        let http = FakeCallServices()
        let account = try makeAccount(http)
        let journal = MemoryJournal()
        let context = try await account.enrollDevice(for: [.calls], journal: journal, replacingLeftover: true)
        // Removed from the phone's list, while the context still lists it.
        http.enrolled = []
        http.respondEnrolledAnyway = context.deviceID
        _ = try await account.enrollDevice(for: [.calls, .texts], journal: journal, replacingLeftover: false)
        #expect(http.enrolled == [context.deviceID])
        #expect(http.services[context.deviceID] == ["callforking", "calllogv2", "message", "msglogv2"])
    }

    @Test func recoverNeedsAJournalAndRemovesOnlyOurDevice() async throws {
        let http = FakeCallServices()
        let account = try makeAccount(http)
        let journal = MemoryJournal()
        #expect(try await account.recoverCallingLease(journal: journal) == false)
        #expect(http.log.isEmpty) // no journal: no network at all

        let context = try await account.enrollDevice(for: [.calls], journal: journal, replacingLeftover: true)
        #expect(try await account.recoverCallingLease(journal: journal))
        #expect(http.enrolled.isEmpty && journal.current == nil)
        _ = context

        try journal.save(JSONSerialization.data(withJSONObject: ["device": "pc_someoneelse", "url": "https://x"]))
        #expect(try await account.recoverCallingLease(journal: journal) == false)
        #expect(journal.current == nil)
        #expect(!http.log.contains { $0.hasSuffix("pc_someoneelse") })
    }

    @Test func refusedEnrollmentFailsAndLeavesNoJournal() async throws {
        let http = FakeCallServices()
        http.rejectEnrollment = true
        let journal = MemoryJournal()
        await #expect(throws: GalaxyError.self) { try await makeAccount(http).enrollDevice(for: [.calls], journal: journal, replacingLeftover: true) }
        #expect(journal.current == nil)
    }

    @Test func untrustedEntitlementServerIsRefused() async throws {
        let http = FakeCallServices()
        http.entitlementHost = "evil.example.com"
        await #expect(throws: GalaxyError.self) { try await makeAccount(http).callingContext() }
        #expect(!http.log.contains { $0.contains("evil.example.com") })
    }

    @Test func deviceIDIsStableAndAccountSpecific() {
        func context(_ install: String, _ user: String) -> CallingAccountContext {
            CallingAccountContext(userID: user, installationID: install, lineID: "L", primaryID: "P", servers: [],
                                  headers: [:], entitlement: URL(string: "https://es.samsungmdec.com")!, deviceIDs: [])
        }
        #expect(context("a", "u").deviceID == context("a", "u").deviceID)
        #expect(context("a", "u").deviceID != context("b", "u").deviceID)
        #expect(context("a", "u").deviceID != context("a", "v").deviceID)
        // RFC 4122 v5 sample: SHA-1 namespacing with a fixed vector from the reference's own test.
        #expect(CallingAccountContext.uuid5("synthetic") == "5823306d-9ce4-5166-9e15-261d24aa1430")
    }

    @Test func fileJournalIsPrivate() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = FileCallingJournal(url: directory.appendingPathComponent("cmc.json"))
        #expect(try journal.load() == nil)
        try journal.save(Data("x".utf8))
        #expect(try journal.load() == Data("x".utf8))
        let mode = try FileManager.default.attributesOfItem(atPath: journal.url.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        try journal.delete()
        #expect(try journal.load() == nil)
    }
}
