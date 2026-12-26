import Foundation
import GalaxyCore
import Testing
@testable import GalaxyConnect

/// Inside `SteadyRowTests` because that suite is serialized: its layouts keep the main actor busy for up to
/// a minute, and sockets served meanwhile would run out of time.
extension SteadyRowTests {
    /// The image listener against sockets on this Mac: a made-up account, and the phone's side played by the test.
    @Suite @MainActor struct ImageChannelTests {
        private static let sequence: UInt8 = 9

        /// Anyone on the LAN can open sockets to the listener: they must not take the phone's place.
        @Test(arguments: [2, InboundAdmission.pendingLimit + 1])
        func idleSocketsDoNotKeepThePhoneOut(count: Int) async throws {
            let channel = ImageChannel(profile: try profile(local: Self.mac, peer: Self.phone))
            defer { channel.stop() }
            let port = try await channel.port()
            channel.expect(name: "ab12", sequence: Self.sequence)

            var idle: [IdleSocket] = []
            for _ in 0..<count { idle.append(try await IdleSocket(port: port)) }
            let phone = try PhoneSocket(port: port, profile: profile(local: Self.phone, peer: Self.mac), channel: "ab12")
            #expect(await holds { phone.wasAskedForImage })
            withExtendedLifetime(idle) {}
        }

        /// Room for new sockets is made only among those still in the handshake.
        @Test func idleSocketsDoNotCloseATransfer() async throws {
            let channel = ImageChannel(profile: try profile(local: Self.mac, peer: Self.phone))
            defer { channel.stop() }
            var received: Data?
            channel.onImage = { data, _ in received = data }
            let port = try await channel.port()
            channel.expect(name: "ab12", sequence: Self.sequence)
            // Another image is expected, so the listener keeps taking sockets during the transfer.
            channel.expect(name: "cd34", sequence: Self.sequence)

            let phone = try PhoneSocket(port: port, profile: profile(local: Self.phone, peer: Self.mac), channel: "ab12")
            #expect(await holds { phone.wasAskedForImage })
            var idle: [IdleSocket] = []
            for _ in 0...InboundAdmission.pendingLimit { idle.append(try await IdleSocket(port: port)) }
            #expect(await holds { idle[0].closed })
            #expect(!idle[1...].contains { $0.closed })
            #expect(!phone.closed)

            let image = Data((0..<1500).map { UInt8($0 % 251) })
            try phone.send(image: image, sequence: Self.sequence)
            #expect(await holds { received == image })
        }

        /// The last answer of an image transfer reaches the phone, and what follows the image is ignored.
        @Test func theLastAnswerLeavesAfterTheImage() async throws {
            let channel = ImageChannel(profile: try profile(local: Self.mac, peer: Self.phone))
            defer { channel.stop() }
            var received: [Data] = []
            channel.onImage = { data, _ in received.append(data) }
            let port = try await channel.port()
            channel.expect(name: "ab12", sequence: Self.sequence)

            let phone = try PhoneSocket(port: port, profile: profile(local: Self.phone, peer: Self.mac), channel: "ab12")
            #expect(await holds { phone.wasAskedForImage })
            let image = Data((0..<1500).map { UInt8($0 % 251) })
            try phone.send(image: image, sequence: Self.sequence, extraChunk: Data([1, 2, 3]))
            #expect(await holds { phone.received.last == Command(id: ClipboardData.Op.finish, kind: .request, payload: Data([Self.sequence, 1])) })
            #expect(await holds { phone.closed })
            #expect(received == [image])
        }

        /// Photos and scans we asked for: every file is answered, and the phone closes the channel after the last one.
        @Test func remoteMediaEndsWhenThePhoneClosesAfterItsFiles() async throws {
            let channel = ImageChannel(profile: try profile(local: Self.mac, peer: Self.phone))
            defer { channel.stop() }
            var files: [Data] = [], names: [String] = [], ends: [String?] = []
            channel.onMedia = { files.append($0); names.append($1) }
            channel.onMediaEnd = { ends.append($0) }
            let port = try await channel.port()
            channel.expectMedia(name: "ab12")

            let phone = try PhoneSocket(port: port, profile: profile(local: Self.phone, peer: Self.mac), channel: "ab12",
                                        handler: RemoteMedia.handler)
            #expect(await holds { phone.isAuthenticated })
            // Larger than a chunk and than one read of the socket.
            let photos = [251, 241].map { modulus in Data((0..<700_000).map { UInt8($0 % modulus) }) }
            for (index, photo) in photos.enumerated() { try phone.send(file: photo, name: "\(index).jpg") }
            #expect(await holds { phone.received.count == 2 })
            #expect(phone.received == [RemoteMedia.fileReceived(), RemoteMedia.fileReceived()])
            #expect(files == photos)
            #expect(names == ["0.jpg", "1.jpg"])
            #expect(ends.isEmpty)

            phone.close()
            #expect(await holds { !ends.isEmpty })
            #expect(ends == [nil])
        }

        @Test func remoteMediaFailsWhenThePhoneClosesWithoutAFile() async throws {
            let channel = ImageChannel(profile: try profile(local: Self.mac, peer: Self.phone))
            defer { channel.stop() }
            var files = 0, ends: [String?] = []
            channel.onMedia = { _, _ in files += 1 }
            channel.onMediaEnd = { ends.append($0) }
            let port = try await channel.port()
            channel.expectMedia(name: "ab12")

            let phone = try PhoneSocket(port: port, profile: profile(local: Self.phone, peer: Self.mac), channel: "ab12",
                                        handler: RemoteMedia.handler)
            #expect(await holds { phone.isAuthenticated })
            phone.close()
            #expect(await holds { !ends.isEmpty })
            #expect(ends.count == 1 && ends.first != .some(nil))
            #expect(files == 0)
        }

        private static let mac = "02:00:00:00:00:01"
        private static let phone = "02:00:00:00:00:02"

        private func profile(local: String, peer: String) throws -> AccountProfile {
            AccountProfile(accountKey: Data(repeating: 7, count: 32), localAddress: try BluetoothAddress(local),
                           peers: [.init(address: try BluetoothAddress(peer), name: "Device")],
                           expiresAt: Int64(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000))
        }
    }
}

/// Waits for `condition`, for less than the time an idle socket is given to authenticate.
@MainActor private func holds(_ condition: () -> Bool) async -> Bool {
    let deadline = Date.now.addingTimeInterval(InboundAdmission.handshakeTimeout / 2)
    while !condition(), Date.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    return condition()
}

/// Connects and says nothing.
@MainActor private final class IdleSocket {
    private(set) var closed = false
    private let socket: FramedSocket

    init(port: UInt16) async throws {
        socket = FramedSocket(host: "127.0.0.1", port: port)
        var connected = false
        socket.onClose = { [weak self] _ in self?.closed = true }
        socket.start { connected = true }
        try #require(await holds { connected })
    }
}

/// The phone's side of an image or remote media transfer.
@MainActor private final class PhoneSocket {
    private(set) var closed = false
    /// The commands the Mac sent on the channel.
    private(set) var received: [Command] = []
    /// The Mac authenticated us and asked which image was copied.
    var wasAskedForImage: Bool { received.contains { $0.id == ClipboardData.Op.uriList } }
    var isAuthenticated: Bool { key != nil }
    private let socket: FramedSocket
    private let handshake: Handshake.Initiator
    private let handler: UInt64
    private var key: Data?

    init(port: UInt16, profile: AccountProfile, channel: String, handler: UInt64 = CommandPacket.Handler.clipboard.rawValue) throws {
        self.handler = handler
        socket = FramedSocket(host: "127.0.0.1", port: port)
        handshake = try Handshake.Initiator(profile: profile)
        let hello = try handshake.hello(channel: channel).encoded
        socket.onClose = { [weak self] _ in self?.closed = true }
        socket.onFrame = { [weak self] frame in
            do { try self?.handle(frame) } catch { Issue.record(error) }
        }
        socket.start { [socket] in socket.send(hello) }
    }

    private func handle(_ frame: Data) throws {
        if let key {
            for case .command(let command) in try ClipboardData.decode(frame, key: key, handler: handler) { received.append(command) }
        } else {
            let (confirmation, result) = try handshake.finish(CommandPacket(decoding: frame))
            key = result.sessionKey
            socket.authenticated()
            socket.send(confirmation.encoded)
        }
    }

    func close() { socket.close("") }

    func send(file: Data, name: String) throws {
        let key = try #require(key)
        let info = Data(#"{"fileName":"\#(name)","fileSize":\#(file.count),"returnType":1}"#.utf8)
        socket.send(try ClipboardData.encode(command: Command(id: 3, kind: .request, payload: info), key: key, handler: handler))
        for start in stride(from: 0, to: file.count, by: ClipboardData.chunkSize) {
            socket.send(try ClipboardData.encode(chunk: file[start..<min(start + ClipboardData.chunkSize, file.count)], key: key))
        }
    }

    /// `extraChunk` follows the image in the same frame.
    func send(image: Data, sequence: UInt8, extraChunk: Data? = nil) throws {
        let key = try #require(key)
        let list = #"[{"relativePath":"a.png","uri":"content://clip/1","size":\#(image.count),"isFolder":false}]"#
        socket.send(try ClipboardData.encode(chunk: Data(list.utf8), key: key))
        socket.send(try ClipboardData.encode(command: Command(id: ClipboardData.Op.uriList, kind: .response, payload: Data([sequence, 0])), key: key))
        let header = Data([16]) + ClipboardData.length(image.count)
        socket.send(try ClipboardData.encode(command: Command(id: ClipboardData.Op.fileRequest, kind: .response, payload: header), key: key))
        let extra = try extraChunk.map { try ClipboardData.encode(chunk: $0, key: key) } ?? Data()
        socket.send(try ClipboardData.encode(chunk: image, key: key) + extra)
    }
}
