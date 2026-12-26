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

    @Test func clipObjectEndsWithThePath() {
        let path = Data("/data/user/0/com.samsung.android.honeyboard/clipboard/remote_send/image.png".utf8)
        let object = KeyboardClip.clipObject(fileName: "image.png", date: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(object.dropFirst(KeyboardClip.objectPrefix.count) == Data([0x74, 0, 75]) + path + Data([0x71, 0, 0x7E, 0, 8]))
    }

    /// Byte for byte what Python's `struct` and `zlib` build from the ZIP format; its `zipfile` reads it back.
    @Test func zipBytes() {
        let zip = KeyboardClip.zip([("image.png", Data("img".utf8)), ("clip", Data("object".utf8))])
        #expect(zip.map { String(format: "%02x", $0) }.joined() == [
            "504b030414000000000000002100acc8c2bb030000000300000009000000", "696d6167652e706e67", "696d67",
            "504b030414000000000000002100ecabada8060000000600000004000000", "636c6970", "6f626a656374",
            "504b0102140014000000000000002100acc8c2bb0300000003000000090000000000000000000000000000000000", "696d6167652e706e67",
            "504b0102140014000000000000002100ecabada8060000000600000004000000000000000000000000002a000000", "636c6970",
            "504b0506000000000200020069000000520000000000",
        ].joined())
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
