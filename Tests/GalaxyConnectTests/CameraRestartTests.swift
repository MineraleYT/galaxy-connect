import Foundation
import GalaxyCore
import Network
import Testing
@testable import GalaxyConnect

/// Inside `SteadyRowTests` for the same reason as `ImageChannelTests`: its layouts keep the main actor busy.
extension SteadyRowTests {
    /// Camera share against a phone played by the test on this Mac, with real sockets and a real H.264 picture.
    /// The late picture is made by keeping the main thread busy while it is decoded, as a busy app would.
    @Suite @MainActor struct CameraRestartTests {
        @Test func aLatePictureDoesNotBlockTheNextStart() async throws {
            let phone = try await CameraPhone()
            let camera = CameraShareController()
            defer { camera.disconnect(); phone.close() }
            var pictures = 0
            camera.onFrame = { _ in pictures += 1 }
            try await stream(from: phone, to: camera)
            #expect(await holds { pictures == 1 })

            try phone.sendPicture()
            keepMainThreadBusy()
            camera.stopStreaming()
            camera.startStreaming()
            #expect(camera.state == .starting)
            try #require(await holds { phone.count("MediaConfig") == 2 })
            #expect(camera.state == .starting)
            #expect(pictures == 1)

            // The phone gets its start, and the first picture of the new stream is not lost.
            phone.acceptMediaConfig()
            try #require(await holds { phone.count("startStreamingRTP") == 2 })
            phone.sendStreamInfo()
            try #require(await holds { phone.plays == 2 })
            try phone.sendPicture()
            #expect(await holds { camera.state == .streaming })
            #expect(pictures == 2)
        }

        @Test func aLatePictureIsNotShownAfterTurningTheCameraOff() async throws {
            let phone = try await CameraPhone()
            let camera = CameraShareController()
            defer { camera.disconnect(); phone.close() }
            var pictures = 0
            camera.onFrame = { _ in pictures += 1 }
            try await stream(from: phone, to: camera)
            #expect(await holds { pictures == 1 })

            try phone.sendPicture()
            keepMainThreadBusy()
            camera.disconnect()
            try await Task.sleep(for: .milliseconds(100))
            #expect(pictures == 1)

            try await stream(from: phone, to: camera)
            #expect(await holds { pictures == 2 })
        }

        /// Long enough to decode a picture, which then waits for the main queue.
        private func keepMainThreadBusy() { Thread.sleep(forTimeInterval: 0.5) }

        /// From the connection to the first picture.
        private func stream(from phone: CameraPhone, to camera: CameraShareController) async throws {
            let configs = phone.count("MediaConfig"), starts = phone.count("startStreamingRTP"), plays = phone.plays
            camera.connect { ("127.0.0.1", phone.port, [CameraPhone.key]) }
            camera.startStreaming()
            try #require(await holds { phone.count("MediaConfig") == configs + 1 })
            phone.acceptMediaConfig()
            try #require(await holds { phone.count("startStreamingRTP") == starts + 1 })
            phone.sendStreamInfo()
            try #require(await holds { phone.plays == plays + 1 })
            #expect(camera.state == .starting)
            try phone.sendPicture()
            try #require(await holds { camera.state == .streaming })
        }
    }
}

@MainActor private func holds(_ condition: () -> Bool) async -> Bool {
    // Longer than the RTSP client's own 10 s timeout, so a slow CI runner does not hide a real failure.
    let deadline = Date.now.addingTimeInterval(15)
    while !condition(), Date.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    return condition()
}

/// The phone's side of Camera share: the session, its RTSP server and the video.
@MainActor private final class CameraPhone {
    static let key = Data(repeating: 7, count: 32)
    /// Requests to play the video.
    private(set) var plays = 0
    var port: UInt16 { sessions.port?.rawValue ?? 0 }
    private let sessions: NWListener
    private let videos: NWListener
    private let udp = Result { try UDPSocket(queue: .main, bindAddress: "127.0.0.1") }
    private var session: FeatureConnection?
    private var received: [String] = []
    private var rtsp: [NWConnection] = []
    private var videoPort: UInt16 = 0
    private var sequence: UInt8 = 0
    private var pictures: UInt8 = 0

    init() async throws {
        sessions = try Self.listener()
        videos = try Self.listener()
        sessions.newConnectionHandler = { [weak self] connection in MainActor.assumeIsolated { self?.open(connection) } }
        videos.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                self?.rtsp.append(connection)
                connection.start(queue: .main)
                self?.answer(connection)
            }
        }
        sessions.start(queue: .main)
        videos.start(queue: .main)
        try #require(await holds { port != 0 && (videos.port?.rawValue ?? 0) != 0 })
    }

    private static func listener() throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        return try NWListener(using: parameters)
    }

    /// How many messages with `name` the Mac sent.
    func count(_ name: String) -> Int { received.count { $0.contains(name) } }

    func acceptMediaConfig() { session?.send(Data(#"{"type":"RESP","message":"MediaConfig","result":{"error":0}}"#.utf8)) }

    func sendStreamInfo() {
        session?.send(Data(#"{"TYPE":1,"PORT":\#(videos.port?.rawValue ?? 0),"SECURE_OPTION":0}"#.utf8), type: FeatureProtocol.streamCommandType)
    }

    func close() {
        sessions.cancel()
        videos.cancel()
        session?.close()
        rtsp.forEach { $0.cancel() }
    }

    private func open(_ connection: NWConnection) {
        let session = FeatureConnection(socket: FramedSocket(connection: connection), keys: [Self.key])
        session.onData = { [weak self] data in self?.received.append(String(decoding: data, as: UTF8.self)) }
        self.session = session
        session.start()
    }

    /// The Mac sends one request at a time, but TCP may still split or join them.
    private func answer(_ connection: NWConnection, buffer: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self else { return }
                var buffer = buffer
                if let data { buffer.append(data) }
                let requests: [RTSPMessage]
                do {
                    requests = try RTSPMessage.parse(&buffer)
                } catch {
                    connection.cancel()
                    return
                }
                for request in requests { self.answer(request, on: connection) }
                if done || error != nil { return }
                self.answer(connection, buffer: buffer)
            }
        }
    }

    private func answer(_ request: RTSPMessage, on connection: NWConnection) {
        if let transport = request.header("Transport"), let range = transport.range(of: "client_port=") {
            videoPort = UInt16(transport[range.upperBound...].prefix { $0.isNumber }) ?? 0
        }
        if request.method == "PLAY" { plays += 1 }
        let body = request.method == "DESCRIBE" ? "v=0\r\nm=video 0 RTP/AVP 96\r\n" : ""
        let response = "RTSP/1.0 200 OK\r\nCSeq: \(request.cseq)\r\nSession: 1\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in })
    }

    /// A whole picture: parameter sets and keyframe, one RTP packet each.
    func sendPicture() throws {
        let udp = try udp.get()
        pictures += 1
        for (index, unit) in Self.picture.enumerated() {
            sequence += 1
            let last = index == Self.picture.count - 1
            // Version 2, marker on the last packet, payload type 96, then sequence, timestamp and SSRC.
            let header: [UInt8] = [0x80, last ? 0xE0 : 0x60, 0, sequence, 0, 0, pictures, 0, 0, 0, 0, 1]
            #expect(udp.send(Data(header) + unit, to: "127.0.0.1", port: videoPort))
        }
    }

    /// A grey 320x240 picture encoded by VideoToolbox: SPS, PPS and IDR slice.
    private static let picture = ["J0IADatAoPyA", "KM48gA==", "JbggHk" + String(repeating: "7", count: 19) + String(repeating: "6", count: 280) + "8A="]
        .map { Data(base64Encoded: $0)! }
}
