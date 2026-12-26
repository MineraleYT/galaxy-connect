import Foundation
import Testing
@testable import GalaxyCore

@Suite struct ImageDownloadTests {
    let key = Data(repeating: 3, count: 32)

    func roundTrip(_ items: [ClipboardData.Item]) throws -> [ClipboardData.Item] {
        var frame = Data()
        for item in items {
            switch item {
            case .command(let c): frame += try ClipboardData.encode(command: c, key: key)
            case .chunk(let d): frame += try ClipboardData.encode(chunk: d, key: key)
            }
        }
        return try ClipboardData.decode(frame, key: key)
    }

    @Test func protoDataRoundTrip() throws {
        let items: [ClipboardData.Item] = [.command(Command(id: 8, kind: .request, payload: Data([7]))), .chunk(Data("ciao".utf8))]
        #expect(try roundTrip(items) == items)
        #expect(throws: GalaxyError.self) { try ClipboardData.decode(Data(), key: key) }
    }

    @Test func lengthEncoding() throws {
        #expect(try ClipboardData.length(ClipboardData.length(123_456)) == 123_456)
        #expect(throws: GalaxyError.self) { try ClipboardData.length(ClipboardData.length(0)) }
        #expect(throws: GalaxyError.self) { try ClipboardData.length(ClipboardData.length(64 << 20)) }
    }

    @Test func fullDownload() throws {
        let image = Data((0..<1500).map { UInt8($0 % 251) })
        var download = ImageDownload(sequence: 9)
        #expect(download.start() == [.send(Command(id: 8, kind: .request, payload: Data([9])))])

        let list = try JSONEncoder().encode([ClipboardData.URIEntry(relativePath: "Screenshot.png", uri: "content://clip/1", size: image.count, isFolder: false)])
        #expect(try download.receive(.chunk(list)).isEmpty)
        let request = try download.receive(.command(Command(id: 8, kind: .response, payload: Data([9, 0]))))
        #expect(request == [.send(Command(id: 5, kind: .request, payload: Data("content://clip/1".utf8)))])

        #expect(try download.receive(.command(Command(id: 5, kind: .response, payload: Data([16]) + ClipboardData.length(image.count)))).isEmpty)
        #expect(try download.receive(.chunk(image.prefix(1000))).isEmpty)
        let end = try download.receive(.chunk(image.dropFirst(1000)))
        #expect(end == [.send(Command(id: 3, kind: .request, payload: Data([9, 1]))), .finished(image, name: "Screenshot.png")])
        #expect(download.done)
    }

    /// The phone picks the name; it becomes a file name on the Mac, so it gets the same cleaning
    /// as a remote media file: no folders, no hidden files, nothing empty.
    @Test(arguments: [
        ("DCIM/Screenshots/Screenshot.png", "Screenshot.png"),
        ("a\\b\\c.jpg", "c.jpg"),
        (".hidden.png", "image"),
        ("Pictures/..", "image"),
        ("..", "image"),
        ("", "image"),
        ("/", "image"),
        ("  spazi.png  ", "spazi.png"),
        ("a:b\n.png", "ab.png"),
    ])
    func sanitisesPhoneName(relativePath: String, expected: String) throws {
        let image = Data([1, 2, 3, 4])
        var download = ImageDownload(sequence: 2)
        let list = try JSONEncoder().encode([ClipboardData.URIEntry(relativePath: relativePath, uri: "content://clip/2", size: image.count, isFolder: false)])
        _ = try download.receive(.chunk(list))
        _ = try download.receive(.command(Command(id: 8, kind: .response, payload: Data([2, 0]))))
        _ = try download.receive(.command(Command(id: 5, kind: .response, payload: Data([16]) + ClipboardData.length(image.count))))
        let end = try download.receive(.chunk(image))
        #expect(end.last == .finished(image, name: expected))
    }

    @Test func rejectsOversizeAndMultipleFiles() throws {
        var download = ImageDownload(sequence: 1)
        let two = try JSONEncoder().encode([
            ClipboardData.URIEntry(relativePath: "a.png", uri: "u1", size: 10, isFolder: false),
            ClipboardData.URIEntry(relativePath: "b.png", uri: "u2", size: 10, isFolder: false),
        ])
        _ = try download.receive(.chunk(two))
        #expect(throws: GalaxyError.self) { try download.receive(.command(Command(id: 8, kind: .response, payload: Data([1, 0])))) }

        var other = ImageDownload(sequence: 1)
        let one = try JSONEncoder().encode([ClipboardData.URIEntry(relativePath: "a.png", uri: "u1", size: 4, isFolder: false)])
        _ = try other.receive(.chunk(one))
        _ = try other.receive(.command(Command(id: 8, kind: .response, payload: Data([1, 0]))))
        _ = try other.receive(.command(Command(id: 5, kind: .response, payload: Data([16]) + ClipboardData.length(4))))
        #expect(throws: GalaxyError.self) { try other.receive(.chunk(Data(repeating: 0, count: 5))) }
    }

    /// A download that has its list and a file header announcing `size` bytes.
    private func downloading(size: Int) throws -> ImageDownload {
        var download = ImageDownload(sequence: 1)
        let list = try JSONEncoder().encode([ClipboardData.URIEntry(relativePath: "a.png", uri: "u1", size: 99, isFolder: false)])
        _ = try download.receive(.chunk(list))
        _ = try download.receive(.command(Command(id: 8, kind: .response, payload: Data([1, 0]))))
        _ = try download.receive(header(16, size))
        return download
    }

    private func header(_ code: UInt8, _ size: Int = 0) -> ClipboardData.Item {
        .command(Command(id: 5, kind: .response, payload: Data([code]) + ClipboardData.length(size)))
    }

    @Test func endHeaderBeforeTheWholeImage() throws {
        var download = try downloading(size: 4)
        let incomplete = GalaxyError.malformed("L'immagine è arrivata incompleta.")
        #expect(throws: incomplete) { try download.receive(header(0)) }
        _ = try download.receive(.chunk(Data([1, 2, 3])))
        #expect(throws: incomplete) { try download.receive(header(0)) }
        #expect(!download.done)
    }

    @Test func endHeaderAfterTheWholeImage() throws {
        var download = try downloading(size: 4)
        let end = try download.receive(.chunk(Data([1, 2, 3, 4])))
        #expect(end.last == .finished(Data([1, 2, 3, 4]), name: "a.png"))
        #expect(download.done)
        #expect(try download.receive(header(0)).isEmpty)
    }

    /// The header's size replaces the list's, but only until data comes.
    @Test func secondFileHeader() throws {
        var download = try downloading(size: 4)
        #expect(try download.receive(header(16, 3)).isEmpty)
        #expect(try download.receive(.chunk(Data([1, 2]))).isEmpty)
        #expect(throws: GalaxyError.malformed("Duplicate file header.")) { try download.receive(header(16, 2)) }
        #expect(try download.receive(.chunk(Data([3]))).last == .finished(Data([1, 2, 3]), name: "a.png"))
    }

    @Test func unknownFileHeaderCode() throws {
        var download = try downloading(size: 4)
        #expect(throws: GalaxyError.rejected("Il telefono non ha potuto inviare l'immagine (codice 7).")) { try download.receive(header(7)) }
    }

    @Test func fileHeaderBeforeTheListAndSecondList() throws {
        var download = ImageDownload(sequence: 1)
        #expect(throws: GalaxyError.malformed("Invalid file header from the phone.")) { try download.receive(header(16, 4)) }
        download = try downloading(size: 4)
        #expect(throws: GalaxyError.malformed("Invalid file list from the phone.")) {
            try download.receive(.command(Command(id: 8, kind: .response, payload: Data([1, 0]))))
        }
    }

    @Test func channelRequestShape() throws {
        let network = ClipboardData.Network(isWiFi: true, ip: "192.168.1.20", mask: "255.255.255.0", hardwareAddress: "aa:bb:cc:dd:ee:ff", bssid: "11:22:33:44:55:66", ssid: "Casa")
        #expect(network.subnet == "192.168.1.0")
        let command = try ClipboardData.channelRequest(local: BluetoothAddress("02:00:00:00:00:01"), name: "ab12", networks: [network], port: 50123)
        #expect(command.id == 2)
        let json = try JSONSerialization.jsonObject(with: command.payload) as! [String: Any]
        #expect(json["CN"] as? String == "ab12")
        #expect(json["HI"] as? Int == 2)
        let array = json["ARRAY"] as! [[String: Any]]
        #expect(array.first?["LPT"] as? Int == 50123)
        #expect(array.first?["TYPE"] as? String == "wlan")
        #expect(ClipboardData.isValidChannelName(ClipboardData.channelName()))
        #expect(!ClipboardData.isValidChannelName("../x"))
    }
}

@Suite struct LANRecordTests {
    @Test func roundTrip() throws {
        let profile = AccountProfile(accountKey: Data(repeating: 1, count: 32), localAddress: try BluetoothAddress("02:00:00:00:00:01"),
                                     peers: [.init(address: try BluetoothAddress("02:00:00:00:00:02"), name: "P")],
                                     expiresAt: Int64(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000))
        let record = try LANRecord.make(profile: profile)
        #expect(record.name.count == 24)
        #expect(LANRecord.open(name: record.name, deviceID: record.deviceID, profile: profile) == profile.localAddress)
        var other = profile
        other.accountKey = Data(repeating: 2, count: 32)
        #expect(LANRecord.open(name: record.name, deviceID: record.deviceID, profile: other) == nil)
        // We announce both values in upper case; `open` takes either, so check it here.
        let known = try LANRecord.make(profile: profile, nonce: Data(repeating: 0xAB, count: 12))
        #expect(known.name == String(repeating: "AB", count: 12))
        #expect(known.deviceID == known.deviceID.uppercased())
    }
}
