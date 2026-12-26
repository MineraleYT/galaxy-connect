import Foundation
import GalaxyCore
import IOKit
import Network
import Testing
@testable import GalaxyConnect

/// What reaches the tablet when Second screen stops over Samsung's USB channel.
@Suite(.serialized) @MainActor struct USBTunnelStopTests {
    /// The tablet's daemon at the other end of the cable: answers every request and keeps what it
    /// is sent. Runs on the link's queue. The cable is given back when `cable` goes away.
    private final class FakeTablet: @unchecked Sendable {
        final class Cable {}
        weak var cable: Cable?
        let link: USBTunnelLink
        /// The payload of each stream, by the tablet's own stream id.
        var streams: [UInt32: Data] = [:]
        /// Types of the link's requests, in the order they left.
        var log: [String] = []
        /// Holds back the answers to video datagrams while set.
        var holdsVideo = false
        var heldVideo: [USBTunnel.Message] = []
        var unplugged = false
        private var decoder = USBTunnel.Decoder()
        private var handles: [UInt16: UInt32] = [:]
        private var nextStream: UInt32 = 0x3E8
        private var nextSequence: UInt32 = 1

        init(ports: [USBTunnel.Port]) { link = USBTunnelLink(ports: ports) }

        func plugIn() async {
            await withCheckedContinuation { continuation in
                link.onReady = { continuation.resume() }
                let cable = Cable()
                self.cable = cable
                link.queue.sync {
                    link.begin { [unowned self] message, done in
                        withExtendedLifetime(cable) {}
                        link.queue.asyncAfter(deadline: .now() + 0.001) {
                            if unplugged { return done(kIOReturnNoDevice) }
                            done(kIOReturnSuccess)
                            take(message)
                        }
                    }
                }
            }
            link.onReady = nil
        }

        private static func words(_ values: UInt32...) -> Data { values.withUnsafeBytes { Data($0) } }
        private static let address = Data("127.0.0.1".utf8) + Data(count: 7)

        private func word(_ data: Data, _ index: Int) -> UInt32 {
            data.dropFirst(index * 4).prefix(4).reversed().reduce(0) { $0 << 8 | UInt32($1) }
        }

        private func take(_ bytes: Data) {
            for message in (try? decoder.feed(bytes)) ?? [] {
                guard message.kind == USBTunnel.Kind.request.rawValue, let type = USBTunnel.MessageType(rawValue: message.type) else { continue }
                log.append("\(type)")
                if type == .data, word(message.body, 0) == USBTunnel.Transport.udp.rawValue, holdsVideo {
                    heldVideo.append(message)
                } else {
                    answer(message)
                }
            }
        }

        func answer(_ message: USBTunnel.Message) {
            var body = Self.words(0)
            switch USBTunnel.MessageType(rawValue: message.type) {
            case .deviceInfo:
                body += Data(count: 192)
            case .openPort:
                handles[UInt16(word(message.body, 21))] = word(message.body, 0)
            case .openStream:
                nextStream += 1
                streams[nextStream] = Data()
                body += Self.words(0, word(message.body, 0)) + Self.address + Self.words(nextStream)
            case .data where word(message.body, 0) == USBTunnel.Transport.tcp.rawValue:
                streams[word(message.body, 4), default: Data()] += message.body.dropFirst(36)
            default: break
            }
            // About the round trip measured on a Tab S9.
            link.queue.asyncAfter(deadline: .now() + 0.005) { [self] in
                link.receive(USBTunnel.Message(type: message.type, kind: USBTunnel.Kind.response.rawValue, sequence: message.sequence, body: body).encoded)
            }
        }

        /// An app on the tablet connects to one of the Mac's ports.
        func connect(to port: UInt16) -> UInt32 {
            link.queue.sync {
                nextStream += 1
                streams[nextStream] = Data()
                link.receive(USBTunnel.Message(.openStream, kind: .request, sequence: nextSequence,
                                               body: Self.words(handles[port]!) + Self.address + Self.words(nextStream)).encoded)
                nextSequence += 1
                return nextStream
            }
        }
    }

    /// The controller's side of a running session: its RTSP listener, and a connection of each kind.
    private final class Session {
        let tablet: FakeTablet
        let mice: NWConnection
        let rtsp: NWConnection
        let listener: NWListener
        let rtspStream: UInt32
        let miceStream: UInt32
        var source = WFDSource()
        let sourceID = UUID()

        /// `replacing`: a session that was just stopped. Its cable must come free first, as with the
        /// real interface, and meanwhile its tablet still tries to connect (`onStranger`: it got through).
        @MainActor init(_ ports: (mice: UInt16, rtsp: UInt16), replacing old: Session? = nil, onStranger: @escaping () -> Void = {}) async throws {
            listener = try USBTunnelStopTests.listen(on: ports.rtsp)
            listener.newConnectionHandler = { $0.cancel(); onStranger() }
            if let old {
                _ = old.tablet.connect(to: ports.rtsp)
                let started = ContinuousClock.now
                try await USBTunnelStopTests.wait { old.tablet.cable == nil }
                #expect(ContinuousClock.now - started < .seconds(1))
            }
            tablet = FakeTablet(ports: [.init(.toDevice, .tcp, ports.mice), .init(.fromDevice, .tcp, ports.rtsp), .init(.toDevice, .udp, 19000)])
            await tablet.plugIn()

            let mice = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: ports.mice)!, using: .tcp)
            self.mice = mice
            mice.start(queue: .main)
            mice.send(content: Data("ready".utf8), completion: .idempotent)
            let tablet = tablet
            try await USBTunnelStopTests.wait { tablet.link.queue.sync { tablet.streams.values.contains(Data("ready".utf8)) } }
            let miceStream = tablet.link.queue.sync { tablet.streams.first!.key }
            self.miceStream = miceStream
            tablet.link.queue.sync { tablet.streams[miceStream] = Data() }

            var accepted: NWConnection?
            listener.newConnectionHandler = { accepted = $0 }
            rtspStream = tablet.connect(to: ports.rtsp)
            try await USBTunnelStopTests.wait { accepted != nil }
            rtsp = accepted!
            let rtsp = rtsp
            rtsp.start(queue: .main)
            rtsp.send(content: Data("play".utf8), completion: .idempotent)
            let rtspStream = rtspStream
            try await USBTunnelStopTests.wait { tablet.link.queue.sync { tablet.streams[rtspStream] == Data("play".utf8) } }
            tablet.link.queue.sync { tablet.streams[rtspStream] = Data(); tablet.log = [] }
        }

        var teardown: Data {
            var source = WFDSource()
            guard case .send(let data)? = source.stop().first else { return Data() }
            return data
        }
        var stopProjection: Data { MICE.stopProjection(sourceID: sourceID) }

        /// The same calls, in the same order, as `SecondScreenController.stop()`.
        @MainActor func stop() {
            for case .send(let data) in source.stop() { SecondScreenController.close(rtsp, after: data) }
            SecondScreenController.close(mice, after: stopProjection)
            listener.cancel()
            tablet.link.onEnd = nil
            tablet.link.stop()
        }
    }

    private static func listen(on port: UInt16) throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { $0.cancel() }
        listener.start(queue: .main)
        return listener
    }

    private static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CancellationError()
    }

    private let ports = (mice: UInt16.random(in: 20_000..<30_000), rtsp: UInt16.random(in: 30_000..<40_000))

    @Test(arguments: [false, true]) func goodbyeReachesTheTablet(behindVideo: Bool) async throws {
        let session = try await Session(ports)
        let tablet = session.tablet
        if behindVideo {
            // More than the window lets through unanswered: the goodbye has to wait its turn.
            tablet.link.queue.sync { tablet.holdsVideo = true }
            for _ in 0..<250 { tablet.link.send(datagram: Data(count: 1316), to: 19000) }
            try await Self.wait { tablet.link.queue.sync { tablet.heldVideo.count == 250 } }
            tablet.link.queue.sync { tablet.log = [] }
        }
        let started = ContinuousClock.now
        session.stop()
        if behindVideo {
            tablet.link.queue.asyncAfter(deadline: .now() + 0.01) { tablet.heldVideo.forEach(tablet.answer) }
        }
        try await Self.wait { tablet.cable == nil }
        #expect(ContinuousClock.now - started < .seconds(1))
        #expect(tablet.streams[session.rtspStream] == session.teardown)
        #expect(tablet.streams[session.miceStream] == session.stopProjection)
        // Nothing else on the cable, and the ports close last.
        #expect(tablet.log == ["data", "data", "closePort", "closePort", "closePort"])
    }

    /// Started again as soon as a hand could, while the old link still waits. (Not in the same turn:
    /// macOS then often refuses the port a listener has just left, goodbye or not.)
    @Test func newStartRightAfterAStop() async throws {
        let old = try await Session(ports)
        old.stop()
        try await Task.sleep(for: .milliseconds(20))
        var refused = 0
        let new = try await Session(ports, replacing: old) { refused += 1 }
        #expect(refused == 0, "The old session's tablet reached the new session's server")
        #expect(old.tablet.streams[old.rtspStream] == old.teardown && old.tablet.streams[old.miceStream] == old.stopProjection)
        // `Session` has already checked that both new connections work, and nothing old came through.
        #expect(new.tablet.streams.count == 2 && new.tablet.streams.values.allSatisfy(\.isEmpty))
        new.stop()
        try await Self.wait { new.tablet.cable == nil }
        #expect(new.tablet.streams[new.rtspStream] == new.teardown && new.tablet.streams[new.miceStream] == new.stopProjection)
    }

    @Test func cableUnpluggedWhileStopping() async throws {
        let session = try await Session(ports)
        let tablet = session.tablet
        tablet.link.queue.sync { tablet.unplugged = true }
        session.stop()
        try await Self.wait { tablet.cable == nil }
        try await Task.sleep(for: .milliseconds(300))
        #expect(tablet.log.isEmpty)
    }
}
