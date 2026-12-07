import Foundation
import Testing
@testable import GalaxyCore

@Suite struct ClipboardUploadTests {
    @Test func uploadChunksAndConfirmation() throws {
        let data = Data(repeating: 9, count: ClipboardData.chunkSize + 10)
        var upload = ImageUpload(sequence: 5, data: data)
        let chunks = upload.start()
        #expect(chunks.count == 2)
        #expect(try upload.receive(.chunk(Data([1]))).isEmpty)
        #expect(try upload.receive(.command(Command(id: 3, kind: .request, payload: Data([5, 1]))))
                == [.send(.command(Command(id: 3, kind: .response, payload: Data([5])))), .finished])
        #expect(upload.done)
        var other = ImageUpload(sequence: 5, data: data)
        #expect(throws: GalaxyError.self) { try other.receive(.command(Command(id: 3, kind: .request, payload: Data([5, 0])))) }
    }

    @Test func zipLayout() {
        let archive = KeyboardClip.archive(image: Data("img".utf8), fileName: "image.png", date: Date(timeIntervalSince1970: 1_800_000_000))
        let bytes = [UInt8](archive)
        #expect(Array(bytes.prefix(4)) == [0x50, 0x4B, 0x03, 0x04])
        #expect(Array(bytes.suffix(22).prefix(4)) == [0x50, 0x4B, 0x05, 0x06])
        #expect(archive.range(of: Data("clip".utf8)) != nil)
        #expect(archive.range(of: Data("remote_send/image.png".utf8)) != nil)
        // Java serialization magic inside the clip entry.
        #expect(archive.range(of: Data([0xAC, 0xED, 0x00, 0x05])) != nil)
    }

    @Test func endpointChoice() {
        let local = [ClipboardData.Network(isWiFi: false, ip: "192.168.1.50", mask: "255.255.255.0", hardwareAddress: "")]
        let sameLAN = WifiOffer.Endpoint(ip: "192.168.1.10", port: 1, subnet: nil)
        let otherLAN = WifiOffer.Endpoint(ip: "192.168.10.20", port: 2, subnet: nil)
        let public_ = WifiOffer.Endpoint(ip: "8.8.8.8", port: 3, subnet: nil)
        #expect(WifiOffer.choose([otherLAN, sameLAN], local: local, allowRouted: false) == sameLAN)
        #expect(WifiOffer.choose([otherLAN], local: local, allowRouted: false) == nil)
        #expect(WifiOffer.choose([public_, otherLAN], local: local, allowRouted: true) == otherLAN)
        #expect(WifiOffer.choose([public_], local: local, allowRouted: true) == nil)
    }

    @Test func featureRequestShape() throws {
        let network = ClipboardData.Network(isWiFi: true, ip: "192.168.1.50", mask: "255.255.255.0", hardwareAddress: "aa:bb:cc:dd:ee:ff")
        let command = try ClipboardFeature.request(local: BluetoothAddress("02:00:00:00:00:01"), networks: [network], commandPort: 4321)
        #expect(Array(command.payload.prefix(4)) == [102, 12, 30, 21])
        #expect(ClipboardFeature.accepted(Command(id: 1, kind: .response, payload: Data([102, 12, 1]))) == true)
        #expect(ClipboardFeature.accepted(Command(id: 1, kind: .response, payload: Data([102, 12, 6]))) == false)
        #expect(ClipboardFeature.accepted(Command(id: 1, kind: .response, payload: Data([10, 12, 1]))) == nil)
    }
}

@Suite struct RoutedLANTests {
    @Test func bridgeEntryUsesPhoneIdentityAndOurAddress() {
        let mac = ClipboardData.Network(isWiFi: false, ip: "192.168.1.50", mask: "255.255.255.0", hardwareAddress: "aa:aa:aa:aa:aa:aa")
        let phone = ClipboardData.Network(isWiFi: true, ip: "192.168.10.20", mask: "255.255.255.0", hardwareAddress: "", bssid: "11:22:33:44:55:66", ssid: "Ospiti")
        let out = WifiOffer.networks(local: [mac], phone: phone)
        #expect(out.count == 2)
        #expect(out[0].ip == "192.168.1.50")
        #expect(out[0].subnet == "192.168.10.0")
        #expect(out[0].bssid == "11:22:33:44:55:66")
        #expect(out[0].isWiFi)
        // Already on the phone's subnet: unchanged.
        let same = ClipboardData.Network(isWiFi: true, ip: "192.168.10.5", mask: "255.255.255.0", hardwareAddress: "")
        #expect(WifiOffer.networks(local: [same], phone: phone) == [same])
        #expect(WifiOffer.networks(local: [mac], phone: nil) == [mac])
    }
}
