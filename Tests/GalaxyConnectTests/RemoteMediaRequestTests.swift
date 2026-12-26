import Foundation
import GalaxyCore
import Network
import Testing
@testable import GalaxyConnect

/// Inside `SteadyRowTests` for the same reason as `ImageChannelTests`: sockets need the main actor.
extension SteadyRowTests {
    /// Photo and scan requests that end while the Mac prepares to receive the picture. A made-up account; the
    /// phone's side is played by the test, on a Wi-Fi command link over this Mac's loopback.
    @Suite @MainActor struct RemoteMediaRequestTests {
        @Test func noNetworkClosesThePhonesCamera() async throws {
            let pair = try await LinkedPair()
            defer { pair.close() }
            pair.mac.localNetworks = { [] }

            let id = try await pair.request()
            pair.answer(id: id, code: RemoteMedia.Code.accepted)
            #expect(await holds { pair.failures == [String(localized: "Il Mac non è collegato a una rete: la foto arriva via Wi-Fi.")] })
            try await pair.settle()
            #expect(pair.media == [RemoteMedia.request(id: id, kind: .photo), RemoteMedia.cancel(id: id)])
            #expect(pair.channelRequests == 0)

            // The phone may still answer the request that failed: that says nothing about the next one.
            let next = try await pair.request()
            pair.answer(id: id, code: 103)
            try await pair.settle()
            #expect(pair.failures.count == 1)
            #expect(pair.media.last == RemoteMedia.request(id: next, kind: .photo))
        }

        @Test func aListenerThatDoesNotStartClosesThePhonesCamera() async throws {
            let pair = try await LinkedPair()
            defer { pair.close() }
            pair.onCameraOpen = {
                // Stopped again at every step, so it never gets to be ready.
                Task { while pair.failures.isEmpty, !pair.closed { pair.mac.imageChannel?.stop(); await Task.yield() } }
            }

            let id = try await pair.request()
            pair.answer(id: id, code: RemoteMedia.Code.accepted)
            #expect(await holds { !pair.failures.isEmpty })
            #expect(pair.failures.count == 1 && pair.failures[0].hasPrefix("Impossibile ricevere la foto: "))
            try await pair.settle()
            #expect(pair.media == [RemoteMedia.request(id: id, kind: .photo), RemoteMedia.cancel(id: id)])
            #expect(pair.channelRequests == 0)
        }

        /// The phone already ended these by itself.
        @Test(arguments: [(UInt64(1), Command.Kind.response, 103), (2, .request, 201)])
        func aRequestThePhoneEndedIsNotCancelled(command: UInt64, kind: Command.Kind, code: Int) async throws {
            let pair = try await LinkedPair()
            defer { pair.close() }
            let id = try await pair.request()
            pair.answer(command: command, kind: kind, id: id, code: code)
            #expect(await holds { pair.failures == [RemoteMedia.reason(code)] })
            try await pair.settle()
            #expect(pair.media == [RemoteMedia.request(id: id, kind: .photo)])
        }

        @Test func thePhoneIsAskedToConnectForTheCurrentRequest() async throws {
            let pair = try await LinkedPair()
            defer { pair.close() }
            pair.answer(id: try await pair.request(), code: RemoteMedia.Code.accepted)
            #expect(await holds { pair.channelRequests == 1 })
            #expect(pair.failures.isEmpty)
        }

        @Test func thePhoneIsNotAskedToConnectForACancelledRequest() async throws {
            let pair = try await LinkedPair()
            defer { pair.close() }
            // Before the listener is ready, which takes more than one turn of the main actor.
            pair.onCameraOpen = { Task { pair.mac.cancelRemoteMedia() } }

            let id = try await pair.request()
            pair.answer(id: id, code: RemoteMedia.Code.accepted)
            #expect(await holds { pair.media.count == 2 })
            try await pair.settle()
            #expect(pair.media == [RemoteMedia.request(id: id, kind: .photo), RemoteMedia.cancel(id: id)])
            #expect(pair.channelRequests == 0)
            #expect(pair.failures.isEmpty)
        }

        @Test func aReplacedRequestDoesNotFailTheNewOne() async throws {
            let pair = try await LinkedPair()
            defer { pair.close() }
            pair.mac.localNetworks = { [] }
            pair.onCameraOpen = { Task { pair.mac.requestRemoteMedia(.documentScan) } }

            let id = try await pair.request()
            pair.answer(id: id, code: RemoteMedia.Code.accepted)
            #expect(await holds { pair.media.count == 3 })
            try await pair.settle()
            // Only the first is cancelled, by the request that replaced it.
            #expect(pair.media.count == 3)
            #expect(pair.media[1] == RemoteMedia.cancel(id: id))
            #expect(pair.failures.isEmpty)
        }
    }
}

/// Waits up to 5 s for `condition`.
@MainActor private func holds(_ condition: () -> Bool) async -> Bool {
    let deadline = Date.now.addingTimeInterval(5)
    while !condition(), Date.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    return condition()
}

/// A `PhoneConnection` and the phone at the other end of its Wi-Fi command link.
@MainActor private final class LinkedPair {
    let mac: PhoneConnection
    var onCameraOpen: (() -> Void)?
    /// The error texts the Mac reported.
    private(set) var failures: [String] = []
    /// The remote media commands the phone received.
    private(set) var media: [Command] = []
    /// How many times the phone was asked to connect for a picture.
    private(set) var channelRequests = 0
    private(set) var closed = false
    private var marks = 0
    private let phone: CommandLink
    private let listener: NWListener

    init() async throws {
        let macAddress = try BluetoothAddress("02:00:00:00:00:01"), phoneAddress = try BluetoothAddress("02:00:00:00:00:02")
        func profile(local: BluetoothAddress, peer: BluetoothAddress) -> AccountProfile {
            AccountProfile(accountKey: Data(repeating: 7, count: 32), localAddress: local, peers: [.init(address: peer, name: "Device")],
                           expiresAt: Int64(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000))
        }
        let macProfile = profile(local: macAddress, peer: phoneAddress), phoneProfile = profile(local: phoneAddress, peer: macAddress)
        mac = PhoneConnection(profile: macProfile, target: phoneAddress)
        mac.localNetworks = { [.init(isWiFi: true, ip: "192.0.2.1", mask: "255.255.255.0", hardwareAddress: "")] }

        // Never used to send: commands prefer the Wi-Fi link.
        let initiator = try Handshake.Initiator(profile: macProfile), responder = try Handshake.Responder(profile: phoneProfile)
        mac.session = CommandSession(result: try initiator.finish(responder.answer(initiator.hello())).1)

        let listener = try NWListener(using: .phoneLink, on: .any)
        self.listener = listener
        var macLink: CommandLink?
        listener.newConnectionHandler = { connection in
            MainActor.assumeIsolated {
                macLink = CommandLink(socket: FramedSocket(connection: connection), profile: macProfile, role: .responder)
                macLink?.start()
            }
        }
        listener.start(queue: .main)
        try #require(await holds { listener.state == .ready })
        phone = CommandLink(socket: FramedSocket(host: "127.0.0.1", port: try #require(listener.port).rawValue), profile: phoneProfile,
                            role: .initiator(channel: nil, expectedPeer: macAddress))
        phone.onCommand = { [weak self] packet, command in self?.received(packet, command) }
        phone.start()
        try #require(await holds { macLink?.ready == true })
        mac.adoptHandedOver(try #require(macLink))
        mac.onRemoteMedia = { [weak self] update in
            switch update {
            case .cameraOpen: self?.onCameraOpen?()
            case .failed(let reason): self?.failures.append(reason)
            default: break
            }
        }
    }

    private func received(_ packet: CommandPacket, _ command: Command) {
        switch CommandPacket.Handler(rawValue: packet.handler) {
        case .remoteMedia: media.append(command)
        case .communication where command.id == 2: channelRequests += 1
        case .handoff: marks += 1
        default: break
        }
    }

    /// Asks for a photo and returns the id the phone got.
    func request() async throws -> Int {
        let before = media.count
        try #require(mac.requestRemoteMedia(.photo))
        try #require(await holds { media.count > before })
        return try #require(JSONDecoder().decode(RemoteMedia.Message.self, from: media[before].payload).requestId)
    }

    /// The phone's answer to a request, or another command about it.
    func answer(command: UInt64 = 1, kind: Command.Kind = .response, id: Int, code: Int) {
        phone.send(.remoteMedia, Command(id: command, kind: kind, payload: Data(#"{"requestId":\#(id),"resultCode":\#(code)}"#.utf8)), context: Data())
    }

    /// Waits until the Mac's listener is up and everything sent so far, both ways, has arrived.
    func settle() async throws {
        _ = try? await mac.imageChannel?.port()
        try await Task.sleep(for: .milliseconds(200))
        let before = marks
        mac.acknowledgeHandoff(app: 1)
        try #require(await holds { marks > before })
    }

    func close() {
        closed = true
        mac.stop()
        phone.close()
        listener.cancel()
    }
}
