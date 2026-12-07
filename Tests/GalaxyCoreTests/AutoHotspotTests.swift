import Foundation
import Testing
@testable import GalaxyCore

@Suite struct AutoHotspotTests {
    @Test func activationRequestShape() throws {
        let command = AutoHotspot.activationRequest()
        #expect(command.id == 3)
        #expect(command.kind == Command.Kind.event.rawValue)
        #expect(Array(command.payload.prefix(2)) == [4, 0])
        let json = try JSONSerialization.jsonObject(with: command.payload.dropFirst(2)) as! [String: Int]
        #expect(json["messagetype"] == 3)
        #expect(json["membertype"] == 1)
        #expect(json["wpa3personalsupport"] == 0)
    }

    @Test func parsesCredentials() {
        let payload = Data([4, 0]) + Data(#"{"messagetype":4,"isSuccess":true,"ssid":"Galaxy S25","password":"secret123"}"#.utf8)
        let reply = AutoHotspot.parse(handler: 6, command: Command(id: 3, kind: .event, payload: payload))
        guard case .credentials(let credentials) = reply else { Issue.record("no credentials"); return }
        #expect(credentials.usable)
        #expect(credentials.ssid == "Galaxy S25")
    }

    @Test func parsesFailureAndStatus() {
        let failure = Data([4, 0]) + Data(#"{"messagetype":4,"isSuccess":false,"mhsfailed_reason":-6}"#.utf8)
        guard case .credentials(let c) = AutoHotspot.parse(handler: 6, command: Command(id: 3, kind: .event, payload: failure)) else { Issue.record("no reply"); return }
        #expect(!c.usable)
        #expect(c.mhsfailed_reason == -6)

        let status = Data([4, 0]) + Data(#"{"messagetype":2,"batteryLevel":64,"internet_availablity":true}"#.utf8)
        guard case .status(let s) = AutoHotspot.parse(handler: 6, command: Command(id: 3, kind: .event, payload: status)) else { Issue.record("no status"); return }
        #expect(s.battery == 64)
    }

    @Test func ignoresOtherTraffic() {
        #expect(AutoHotspot.parse(handler: 2, command: Command(id: 3, kind: .event, payload: Data([4, 0, 0x7B, 0x7D]))) == nil)
        #expect(AutoHotspot.parse(handler: 6, command: Command(id: 3, kind: .event, payload: Data([1, 0, 0x7B, 0x7D]))) == nil)
        #expect(AutoHotspot.parse(handler: 6, command: Command(id: 3, kind: .event, payload: Data([4, 0]) + Data("not json".utf8))) == nil)
    }
}
