import Foundation
import Testing
@testable import GalaxyCore

@Suite struct RemoteMediaTests {
    private func json(_ command: Command) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: command.payload) as? [String: Any])
    }

    @Test func requestAndCancel() throws {
        let request = RemoteMedia.request(id: 7, kind: .documentScan)
        #expect(request.id == 1 && request.kind == Command.Kind.request.rawValue)
        let body = try json(request)
        #expect(body["requestId"] as? Int == 7 && body["requestMediaType"] as? Int == 4 && body["returnType"] as? Int == 1)

        let cancel = RemoteMedia.cancel(id: 7)
        #expect(cancel.id == 4 && cancel.kind == Command.Kind.request.rawValue)
        #expect(try json(cancel)["requestId"] as? Int == 7)
    }

    @Test func answers() throws {
        let ready = RemoteMedia.ready(id: 7, kind: .photo)
        #expect(ready.id == 2 && ready.kind == Command.Kind.response.rawValue)
        #expect(try json(ready)["resultCode"] as? Int == 260)
        let received = RemoteMedia.fileReceived()
        #expect(received.id == 3 && received.kind == Command.Kind.response.rawValue)
        #expect(try json(received)["resultCode"] as? Int == 270)
    }

    @Test func parsesDeviceMessages() {
        let accepted = Command(id: 1, kind: .response, payload: Data(#"{"requestId":1,"requestMediaType":1,"returnType":1,"resultCode":100}"#.utf8))
        #expect(RemoteMedia.parse(handler: 10, command: accepted) == .answer(code: 100))
        #expect(RemoteMedia.parse(handler: 2, command: accepted) == nil)

        let media = Command(id: 2, kind: .request, payload: Data(#"{"requestId":1,"resultCode":250,"fileInfo":[{"fileName":"a.jpg","fileSize":3,"returnType":1}]}"#.utf8))
        #expect(RemoteMedia.parse(handler: 10, command: media) == .media(code: 250, files: [.init(fileName: "a.jpg", fileSize: 3, returnType: 1)]))

        let cancelled = Command(id: 4, kind: .response, payload: Data(#"{"requestId":1,"resultCode":120}"#.utf8))
        #expect(RemoteMedia.parse(handler: 10, command: cancelled) == .cancelled(code: 120))
        #expect(RemoteMedia.reason(104).contains("permesso"))
    }

    @Test func downloadsFilesInChunks() throws {
        var download = RemoteMediaDownload()
        let header = Command(id: 3, kind: .request, payload: Data(#"{"fileName":"../../DCIM/IMG_1.jpg","fileSize":5,"returnType":1}"#.utf8))
        #expect(try download.receive(.command(header)).isEmpty)
        #expect(try download.receive(.chunk(Data([1, 2]))).isEmpty)
        let outputs = try download.receive(.chunk(Data([3, 4, 5])))
        #expect(outputs == [.send(RemoteMedia.fileReceived()), .file(Data([1, 2, 3, 4, 5]), name: "IMG_1.jpg")])
        #expect(throws: GalaxyError.self) { try download.receive(.chunk(Data([6]))) }
    }

    @Test func rejectsOversizedFilesAndExtraData() throws {
        var download = RemoteMediaDownload()
        let huge = Command(id: 3, kind: .request, payload: Data(#"{"fileName":"a.jpg","fileSize":999999999}"#.utf8))
        #expect(throws: GalaxyError.self) { try download.receive(.command(huge)) }
        let small = Command(id: 3, kind: .request, payload: Data(#"{"fileName":"a.jpg","fileSize":2}"#.utf8))
        _ = try download.receive(.command(small))
        #expect(throws: GalaxyError.self) { try download.receive(.chunk(Data([1, 2, 3]))) }
    }

    @Test func safeNames() {
        #expect(RemoteMediaDownload.safeName("IMG_1.jpg") == "IMG_1.jpg")
        #expect(RemoteMediaDownload.safeName("a\\b/c.pdf") == "c.pdf")
        #expect(RemoteMediaDownload.safeName("..") == "foto.jpg")
        #expect(RemoteMediaDownload.safeName("") == "foto.jpg")
        #expect(RemoteMediaDownload.safeName(".hidden") == "foto.jpg")
    }

    @Test func dataChannelCarriesHandler10() throws {
        let key = Data(repeating: 7, count: 32)
        let frame = try ClipboardData.encode(command: RemoteMedia.fileReceived(), key: key, handler: RemoteMedia.handler)
        #expect(try ClipboardData.decode(frame, key: key, handler: RemoteMedia.handler) == [.command(RemoteMedia.fileReceived())])
        #expect(throws: GalaxyError.self) { try ClipboardData.decode(frame, key: key) }

        let request = try ClipboardData.channelRequest(local: try BluetoothAddress("AA:BB:CC:DD:EE:FF"), name: "ab12", networks: [], port: 9,
                                                       handler: RemoteMedia.handler)
        #expect(try json(request)["HI"] as? Int == 10)
    }

    @Test func namesFilesByContent() {
        let date = Date(timeIntervalSince1970: 0)
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE1, 0, 0, 0, 0, 0, 0, 0, 0])
        let name = RemoteMedia.fileName(for: jpeg, original: "TEMP1796767968344", kind: .photo, date: date)
        #expect(name.hasPrefix("Foto ") && name.hasSuffix(".jpg"))
        #expect(RemoteMedia.fileExtension(of: Data("%PDF-1.7".utf8)) == "pdf")
        #expect(RemoteMedia.fileExtension(of: Data([0, 0, 0, 24]) + Data("ftypheic".utf8)) == "heic")
        #expect(RemoteMedia.fileName(for: Data([1, 2]), original: "x", kind: .documentScan, date: date).hasPrefix("Scansione "))
    }

    @Test func scanAsText() {
        #expect(RemoteMedia.text(Data("Ciao mondo".utf8), name: "remoteMediaScan.txt") == "Ciao mondo")
        #expect(RemoteMedia.text(Data("Ciao".utf8), name: "a.jpg") == nil)
        #expect(RemoteMedia.text(Data([0xFF, 0xD8, 0xFF, 0x00]), name: "a.txt") == nil)
    }
}
