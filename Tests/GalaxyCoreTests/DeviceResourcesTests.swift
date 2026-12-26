import Foundation
import Testing
@testable import GalaxyCore

@Suite struct DeviceResourcesTests {
    let resources = DeviceResources.computer(features: [2], sequence: 3)

    @Test func availabilityBits() {
        // A Galaxy Tab sends DFE00000: features 1, 2, 4...10 plus one role bit of feature 3.
        #expect(DeviceResources.availabilityBits([1, 2, 4, 5, 6, 7, 8, 9, 10]) == 0xCFE0_0000)
        #expect(DeviceResources.availabilityBits([2]) == 0x4000_0000)
    }

    @Test func wholeTree() throws {
        let reply = try #require(resources.reply(to: Command(id: 1, kind: .request)))
        #expect(reply.kind == Command.Kind.response.rawValue)
        #expect(Array(reply.payload.prefix(5)) == [0, 0, 0, 0, 0])
        let root = try #require(try JSONSerialization.jsonObject(with: reply.payload.dropFirst(5)) as? [String: Any])
        #expect(root["ID"] as? Int == 0 && root["SEQ"] as? Int == 3)
        let profile = try #require((root["CHILD"] as? [[String: Any]])?.first)
        #expect(profile["ID"] as? Int == 0x0100_0000)
        let clusters = try #require(profile["CHILD"] as? [[String: Any]])
        #expect(clusters.compactMap { $0["ID"] as? Int } == [0x0102_0000, 0x0106_0000])
        let continuity = try #require(clusters.last?["CHILD"] as? [[String: Any]])
        let availability = continuity.first { $0["ID"] as? Int == 0x0106_0103 }
        #expect(availability?["VALUE"] as? Int == 0x4000_0000)
    }

    @Test func sequencesAndComponents() throws {
        let sequences = try #require(resources.reply(to: Command(id: 2, kind: .request)))
        #expect([UInt8](sequences.payload) == [0, 0, 0, 0, 0, 1, 0, 0, 0, 3])
        let cluster = try #require(resources.reply(to: Command(id: 2, kind: .request, payload: Data([1, 6, 0, 0]))))
        #expect(cluster.payload.count == 5 + 6 * 5)
        let missing = try #require(resources.reply(to: Command(id: 1, kind: .request, payload: Data([9, 9, 0, 0]))))
        #expect([UInt8](missing.payload) == [1, 9, 9, 0, 0])
        #expect(resources.reply(to: Command(id: 1, kind: .response)) == nil)
    }

    @Test(arguments: [1, 2] as [UInt64]) func attributesAreRefused(command: UInt64) throws {
        let attribute = Command(id: command, kind: .request, payload: Data([1, 6, 1, 3]))
        #expect(try [UInt8](#require(resources.reply(to: attribute)).payload) == [1, 1, 6, 1, 3])
        // No real tree has attributes with the id of the root, a profile or a cluster, but the request can name any id.
        for id: UInt32 in [0, 0x0100_0000, 0x0106_0000] {
            let odd = DeviceResources(attributes: [id: .int(1), 0x0106_0103: .int(2)])
            let bytes = [UInt8](DeviceResources.bigEndian(id))
            let reply = try #require(odd.reply(to: Command(id: command, kind: .request, payload: Data(bytes))))
            #expect([UInt8](reply.payload) == [1] + bytes)
        }
    }

    @Test func emptyTreeHasOnlyItsRoot() throws {
        let empty = DeviceResources(sequence: 3, attributes: [:])
        let sequences = try #require(empty.reply(to: Command(id: 2, kind: .request)))
        #expect([UInt8](sequences.payload) == [0, 0, 0, 0, 0])
        let tree = try #require(empty.reply(to: Command(id: 1, kind: .request)))
        #expect(tree.payload == Data([0, 0, 0, 0, 0]) + Data(#"{"CHILD":[],"ID":0,"SEQ":3}"#.utf8))
        let profile = try #require(empty.reply(to: Command(id: 2, kind: .request, payload: Data([1, 0, 0, 0]))))
        #expect([UInt8](profile.payload) == [1, 1, 0, 0, 0])
    }

    @Test func contextCarriesResourceSequence() throws {
        let mac = try BluetoothAddress("02:00:00:00:00:01")
        let data = ClipContext.make(local: mac, event: nil, contextSequence: 5, extras: resources.contextItems)
        // Same shape as a Galaxy Tab's "5B 02 DA 60" app entry.
        #expect(Array(data.suffix(8)) == [0x56, 0x5B, 2, 0x40, 0, 0xF0, 0x17, 3])
        #expect(Int(data[15]) == data.count - 16)
    }
}

@Suite struct MyDeviceCommandTests {
    @Test func multiControlRequestAndReply() throws {
        // Captured from a Galaxy S26 Ultra: "switch Multi Control on", sequence 2.
        let command = Command(id: 2, kind: .request, payload: Data([2, 2, 1]))
        let request = try #require(MyDeviceCommand.request(handler: 11, command: command))
        #expect(request.feature == MyDeviceCommand.Feature.multiControl.rawValue && request.on)
        #expect([UInt8](request.reply(success: true).payload) == [2, 2, 1, 1, 0])
        #expect([UInt8](request.reply(success: false).payload) == [2, 2, 1, 2, 100])
        #expect(MyDeviceCommand.request(handler: 9, command: command) == nil)
    }

    @Test func secondScreenRequestFromTablet() throws {
        // Captured from a Galaxy Tab S9: "Second screen" tapped under the Mac, sequence 2.
        let command = Command(id: 2, kind: .request, payload: Data([9, 2, 1]))
        let request = try #require(MyDeviceCommand.request(handler: 11, command: command))
        #expect(request.feature == MyDeviceCommand.Feature.secondScreen.rawValue && request.on)
        #expect(DeviceResources.availabilityBits([2, 9]) == 0x4040_0000)
    }
}
