import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import GalaxyCore

/// Scripted Samsung account and Samsung Find servers.
final class FakeFind: HTTPClient, @unchecked Sendable {
    let lock = NSLock()
    var log: [String] = []
    var requests: [URLRequest] = []
    var tokensIssued = 0
    /// Answers the next Find request with 401, as an expired token would.
    var rejectNext = false
    var operations: [[String: Any]] = []

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        let route = (request.httpMethod ?? "GET") + " " + url.host! + url.path
        lock.withLock { log.append(route); requests.append(request) }
        let (status, object) = respond(route, request)
        return (try JSONSerialization.data(withJSONObject: object), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    func respond(_ route: String, _ request: URLRequest) -> (Int, Any) {
        if route.hasPrefix("GET eu-auth2.samsungosp.com/auth/oauth2/v2/authorize") {
            #expect(request.url!.query!.contains("client_id=2a6tmruo33"))
            return (200, ["code": "FINDCODE"])
        }
        if route == "POST eu-auth2.samsungosp.com/auth/oauth2/token" {
            tokensIssued += 1
            return (200, ["access_token": "FIND\(tokensIssued)", "expires_in": 3600])
        }
        if rejectNext { rejectNext = false; return (401, ["message": "Invalid user "]) }
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer FIND\(tokensIssued)")
        #expect(request.value(forHTTPHeaderField: "appId") == "2a6tmruo33")
        #expect(request.value(forHTTPHeaderField: "userId") == "user-1")
        #expect(request.value(forHTTPHeaderField: "serverUrl") == "https://eu-auth2.samsungosp.com")
        switch route {
        case "POST up.samsungdive.com/v1/sup/fmx/device", "DELETE up.samsungdive.com/v1/sup/fmx/device":
            return (200, ["message": "OK", "activeMode": 0, "regionCode": 0, "result": false])
        case "POST mg.samsungdive.com/v2/smg/device/push/register":
            return (200, ["code": "BIZ-0010"])
        case "POST dm.samsungdive.com/v2/sdm/device/operation":
            return (200, ["operations": operations])
        default:
            if route.hasPrefix("POST dm.samsungdive.com/v2/sdm/device/result/") { return (200, [String: Any]()) }
            Issue.record("unexpected \(route)")
            return (404, [String: Any]())
        }
    }

    func body(_ index: Int) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: lock.withLock { requests[index].httpBody! }) as! [String: Any]
    }
}

@Suite struct SamsungFindTests {
    func account(_ http: FakeFind) throws -> SamsungAccount {
        let store = MemoryStore()
        var credentials = SamsungCredentials(authServer: "https://eu-auth2.samsungosp.com", masterToken: "MASTER",
                                             userID: "user-1", loginID: "me@example.com", deviceID: "dev-1")
        credentials.bluetoothAddress = "AA:BB:CC:DD:EE:FF"
        try store.save(credentials)
        return SamsungAccount(http: http, store: store, deviceName: { "MacBook di prova" })
    }

    @Test func registersUnderAGalaxyBookModel() async throws {
        let http = FakeFind()
        try await account(http).registerForFind(appVersion: "1.2.3")
        #expect(http.log.last == "POST up.samsungdive.com/v1/sup/fmx/device")
        let body = try http.body(2)
        #expect(body["type"] as? String == "PC")
        #expect(body["deviceId"] as? String == "dev-1")
        #expect(body["modelNumber"] as? String == "NP960XJG")
        #expect(body["operationList"] as? [String] == ["LOCATION"])
        #expect(body["nickName"] as? String == Data("MacBook di prova".utf8).base64EncodedString())
        #expect(body["swVersion"] as? String == "1.2.3")
        #expect(body["btAddress"] as? String == "AA:BB:CC:DD:EE:FF")
    }

    @Test func registersAPushChannel() async throws {
        let http = FakeFind()
        try await account(http).registerFindPush(channel: "channel-1")
        #expect(http.log.last == "POST mg.samsungdive.com/v2/smg/device/push/register")
        let body = try http.body(2)
        #expect(body["registrationId"] as? String == "channel-1")
        #expect(body["deviceId"] as? String == "dev-1")
        #expect(body["pushType"] as? String == "WNS")
        #expect(body["clientType"] as? String == "DMW")
    }

    @Test func loggedShapeHidesPersonalValues() {
        let shape = SamsungAccount.findShape(["message": "OK", "userId": "user-1", "operations": [["operation": "GetMyLocation", "requestId": "abc"]]])
        #expect(shape == "{message:OK, operations:[1]({operation:GetMyLocation, requestId:text(3)}), userId:text(6)}")
    }

    @Test func unregisterSendsTheDeviceAsHeader() async throws {
        let http = FakeFind()
        try await account(http).unregisterFromFind()
        #expect(http.log.last == "DELETE up.samsungdive.com/v1/sup/fmx/device")
        #expect(http.requests.last?.value(forHTTPHeaderField: "deviceId") == "dev-1")
        #expect(http.requests.last?.httpBody == nil)
    }

    @Test func tokenIsReusedThenMintedAgainWhenRejected() async throws {
        let http = FakeFind()
        let find = try account(http)
        _ = try await find.pendingFindOperations()
        _ = try await find.pendingFindOperations()
        #expect(http.tokensIssued == 1)
        http.rejectNext = true
        _ = try await find.pendingFindOperations()
        #expect(http.tokensIssued == 2)
    }

    @Test func parsesPendingOperations() async throws {
        let http = FakeFind()
        http.operations = [
            ["sessionId": "30B1", "requestId": "1", "operation": "GetMyLocation", "oprnStatusCode": "4000",
             "data": ["requesterId": "x", "region": "EU"]],
            ["sessionId": "4B42", "requestId": "2", "operation": "ConnectionCheck"],
            ["sessionId": "6243", "requestId": "3", "operation": "OnlineBeaconing", "data": "{\"findingId\":\"AAAA\"}"],
            ["sessionId": "7", "requestId": "", "operation": "Broken"],
        ]
        let operations = try await account(http).pendingFindOperations()
        #expect(operations.map(\.kind) == [.location, .connectionCheck, .searchNearby])
        #expect(try http.body(2)["deviceType"] as? String == "notepc")
    }

    @Test func reportsLocationInAndroidFormat() throws {
        let operation = FindOperation(sessionID: "30B1", requestID: "1", name: "GetMyLocation")
        let location = FindLocation(latitude: 45.5, longitude: 12.25, accuracy: 35, timestamp: Date(timeIntervalSince1970: 1_800_000_000))
        let item = SamsungAccount.findResult(operation, reply: .location(location))
        #expect(item["oprnStatusCode"] as? String == "2800")
        #expect(item["oprnResultCode"] as? String == "1200")
        let data = item["data"] as! [String: Any]
        #expect(data["latitude"] as? Double == 45.5)
        #expect(data["horizontalUncertainty"] as? Double == 35)
        #expect(data["gpsUtcDt"] as? String == "20270115080000")
        #expect(data["locationType"] as? String == "basic")
    }

    @Test func reportsBatteryAsText() {
        let operation = FindOperation(sessionID: "4B42", requestID: "2", name: "ConnectionCheck")
        let online = SamsungAccount.findResult(operation, reply: .online(battery: 90))["data"] as! [String: Any]
        #expect(online["battery"] as? String == "90")
        #expect(online["isConnected"] as? Bool == true)
        let desktop = SamsungAccount.findResult(operation, reply: .online(battery: nil))["data"] as! [String: Any]
        #expect(desktop["battery"] as? String == "-1")
        let failed = SamsungAccount.findResult(operation, reply: .failed)
        #expect(failed["oprnStatusCode"] as? String == "2900")
        #expect(failed["data"] == nil)
    }

    @Test func answerPostsToTheOperationPath() async throws {
        let http = FakeFind()
        try await account(http).answerFind(FindOperation(sessionID: "s", requestID: "r", name: "ConnectionCheck"), with: .online(battery: 50))
        #expect(http.log.last == "POST dm.samsungdive.com/v2/sdm/device/result/ConnectionCheck")
        let items = try http.body(2)["operations"] as! [[String: Any]]
        #expect(items.first?["requestId"] as? String == "r")
    }
}
