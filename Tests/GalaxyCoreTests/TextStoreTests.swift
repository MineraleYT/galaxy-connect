import Foundation
import Testing
@testable import GalaxyCore

@Suite struct TextStoreTests {
    @Test func serverURLFromAddress() {
        #expect(TextStore.serverURL("nms-m0-ec1.samsungmdec.com")?.absoluteString == "https://nms-m0-ec1.samsungmdec.com")
        #expect(TextStore.serverURL("https://nms-m0-ec1.samsungmdec.com/")?.absoluteString == "https://nms-m0-ec1.samsungmdec.com")
        #expect(TextStore.serverURL("https://nms.samsungmdec.com:443")?.absoluteString == "https://nms.samsungmdec.com")
        #expect(TextStore.serverURL("http://nms.samsungmdec.com") == nil)
        #expect(TextStore.serverURL("https://nms.samsungmdec.com/other") == nil)
        #expect(TextStore.serverURL("https://nms.samsungmdec.com:8443") == nil)
    }

    @Test func mailboxURLs() throws {
        let server = try #require(TextStore.serverURL("nms.samsungmdec.com"))
        #expect(TextStore.objectsURL(server: server, lineID: "ab12_0_xyz")?.absoluteString
            == "https://nms.samsungmdec.com/nms/v1/msgstore/box:ab12_0_xyz/objects")
        #expect(TextStore.searchURL(server: server, lineID: "ab12_0_xyz")?.absoluteString
            == "https://nms.samsungmdec.com/nms/v2/msgstore/box:ab12_0_xyz/objects/operations/search")
        #expect(TextStore.objectsURL(server: server, lineID: "../x") == nil)
        #expect(TextStore.objectsURL(server: server, lineID: "") == nil)
    }

    @Test func outgoingTextIsPendingPagerMessage() throws {
        let date = try #require(TextStore.date("2026-12-12T10:24:11.760Z"))
        let body = TextStore.outgoing(text: "ciao", to: "+390000000001", from: nil, deviceID: "pc_1",
                                      date: date, correlationTag: "0123456789abcdef")
        let object = try #require(body["object"] as? [String: Any])
        #expect(object["correlationTag"] as? String == "0123456789abcdef")
        #expect((object["flags"] as? [String: Any])?["flag"] as? [String] == ["\\Pending"])
        let message = try #require(TextStore.message(body))
        #expect(message.direction == .outgoing)
        #expect(message.context == "pager-message")
        #expect(message.to == ["+390000000001"])
        #expect(message.from.isEmpty)
        #expect(message.text == "ciao")
        #expect(message.date == date)
        let attributes = try #require((object["attributes"] as? [String: Any])?["attribute"] as? [[String: Any]])
        #expect(attributes.contains { $0["name"] as? String == "Date" && $0["value"] as? [String] == ["2026-12-12T10:24:11.760Z"] })
    }

    @Test func searchBodyAndAnswer() throws {
        let body = TextStore.search(since: Date(timeIntervalSince1970: 0), cursor: "c1")
        let selection = try #require(body["selectionCriteria"] as? [String: Any])
        #expect(selection["maxEntries"] as? Int == 100)
        #expect(selection["fromCursor"] as? String == "c1")
        let criteria = try #require((selection["searchCriteria"] as? [String: Any])?["criterion"] as? [[String: Any]])
        #expect(criteria.first?["value"] as? String == "minDate=1970-01-01T00:00:00.000Z")
        #expect(criteria.last?["value"] as? String == "message")

        // Shape of an incoming text as the store returns it (made-up numbers and text).
        let incoming: [String: Any] = [
            "parentFolder": "f", "correlationTag": "87f970c2b90a3630", "lastModSeq": 1,
            "resourceURL": "https://nms.samsungmdec.com/nms/v1/msgstore/box:L/objects/382bf563",
            "flags": ["flag": ["\\Recent"]],
            "attributes": ["attribute": [
                ["name": "Box-Type", "value": [""]],
                ["name": "Date", "value": ["2026-12-12T10:27:14.397Z"]],
                ["name": "Direction", "value": ["IN"]],
                ["name": "From", "value": ["+390000000002"]],
                ["name": "Message-Context", "value": ["pager-message"]],
                ["name": "TextContent", "value": "ciao"],
                ["name": "To", "value": ["+390000000001"]],
            ]],
        ]
        let page = TextStore.searchResult(["objectList": ["object": [incoming], "cursor": ""]])
        #expect(page.cursor == nil)
        let message = try #require(page.messages.first)
        #expect(message.direction == .incoming)
        #expect(message.from == ["+390000000002"])
        #expect(message.text == "ciao")
        #expect(message.flags == ["\\Recent"])
        #expect(message.correlationTag == "87f970c2b90a3630")
        #expect(message.resourceURL?.lastPathComponent == "382bf563")
    }

    @Test func enrollmentDeclaresOnlyTheServicesThatAreOn() throws {
        let context = CallingAccountContext(userID: "u", installationID: "i", lineID: "L", primaryID: "P", servers: [],
                                            headers: [:], entitlement: URL(string: "https://es.samsungmdec.com")!,
                                            deviceIDs: [], nmsServer: URL(string: "https://nms.samsungmdec.com"))
        func activation(_ services: Set<CMCService>) throws -> (services: [String], calls: Int, texts: Int, sync: Bool) {
            let body = context.enrollment(deviceName: "Mac", services: services)
            let data = try #require(body["device_data"] as? [String: Any])
            let info = try #require(((data["cmc_state"] as? [String: Any])?["cmc_activation_info"]) as? [String: Any])
            let types = try #require(((data["cmc_capability"] as? [String: Any])?["cmc_service_type"]) as? [String: Any])
            return (body["active_services"] as? [String] ?? [], info["call_activation"] as? Int ?? -1,
                    info["message_activation"] as? Int ?? -1, (types["message_sync"] as? [String: Any])?["supported"] as? Bool ?? false)
        }
        let calls = try activation([.calls])
        #expect(calls.services == ["callforking", "calllogv2"] && calls.calls == 1 && calls.texts == 0 && !calls.sync)
        let texts = try activation([.texts])
        #expect(texts.services == ["message", "msglogv2"] && texts.calls == 0 && texts.texts == 1 && texts.sync)
        let both = try activation([.texts, .calls])
        #expect(both.services == ["callforking", "calllogv2", "message", "msglogv2"] && both.calls == 1 && both.texts == 1)
        #expect(context.enrollment(deviceName: "Mac")["device_id"] as? String == context.deviceID)

        let own = try #require(TextDeviceContext(calling: context))
        #expect(own.deviceID == context.deviceID && own.headers["X-Device-ID"] == context.deviceID)
        let probe = context.probeDeviceID(suffix: "texts")
        #expect(probe.hasPrefix("pc_") && probe.count == 35 && probe != context.deviceID)
    }
}
