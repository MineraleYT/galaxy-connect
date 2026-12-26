import Foundation
import Testing
@testable import GalaxyCore

@Suite struct USBTunnelTests {
    private func hex(_ string: String) -> Data {
        var data = Data()
        var index = string.startIndex
        while index < string.endIndex {
            let next = string.index(index, offsetBy: 2)
            data.append(UInt8(string[index ..< next], radix: 16)!)
            index = next
        }
        return data
    }

    private func message(_ type: UInt32, kind: UInt32, sequence: UInt32, _ words: [UInt32], tail: Data = Data()) -> Data {
        let body = words.reduce(into: Data()) { $0 += le32($1) } + tail
        return USBTunnel.Message(type: type, kind: kind, sequence: sequence, body: body).encoded
    }

    private func writes(_ outputs: [USBTunnelSession.Output]) throws -> [USBTunnel.Message] {
        var decoder = USBTunnel.Decoder()
        var messages: [USBTunnel.Message] = []
        for case .write(let data) in outputs { messages += try decoder.feed(data) }
        return messages
    }

    private let address = Data("127.0.0.1".utf8) + Data(count: 7)
    private let uuid = Data("80ffd41e-345e-433e-8844-5f83e3c16634".utf8) + Data(count: 28)

    /// Starts a session against a scripted tablet and returns it ready.
    private func readySession(_ ports: [USBTunnel.Port]) throws -> USBTunnelSession {
        var session = USBTunnelSession(ports: ports)
        let start = try writes(session.start())
        #expect(start.map(\.type) == [2, 9])
        // Version, as the Tab S9 answers it.
        _ = try session.receive(hex("434f4e4e02000000600000000200000001000000000000000200000000000000322e31392e312e30") + Data(count: 56))
        #expect(session.deviceVersion == "2.19.1.0")
        let attach = try writes(session.receive(message(9, kind: 2, sequence: 2, [0], tail: uuid + Data(count: 128))))
        #expect(attach.map(\.type) == [0x0B])
        let attached = try session.receive(message(0x0B, kind: 2, sequence: 3, [0]))
        let open = try writes(attached)
        #expect(open.count == ports.count && open.allSatisfy { $0.type == 0x14 && $0.body.count == 96 })
        var outputs = attached.filter { if case .write = $0 { false } else { true } }
        for (index, request) in open.enumerated() {
            outputs += try session.receive(message(0x14, kind: 2, sequence: request.sequence, [0, UInt32(0x100 + index), UInt32(ports[index].port), 0]))
        }
        #expect(outputs == [.ready] && session.isReady)
        return session
    }

    @Test func byteOrder() {
        #expect(le16(0x0102, 0xFF00) == Data([2, 1, 0, 0xFF]) && le32(0x0102_0304, 5) == Data([4, 3, 2, 1, 5, 0, 0, 0]))
        #expect(be16(0x0102, 0xFF00) == Data([1, 2, 0xFF, 0]) && be32(0x0102_0304, 5) == Data([1, 2, 3, 4, 0, 0, 0, 5]))
    }

    @Test func framesAndSplitsMessages() throws {
        let keepAlive = USBTunnel.Message(.keepAlive, kind: .request, sequence: 12)
        #expect(keepAlive.encoded == hex("434f4e4e0a00000014000000010000000c000000"))
        var decoder = USBTunnel.Decoder()
        // A bare 16-byte "session closed" indication, then two responses split across reads.
        let stream = hex("434f4e4e0d0000001000000003000000") + hex("434f4e4e0b00000018000000020000000b00000000000000")
            + hex("434f4e4e0a00000018000000020000000c00000000000000")
        #expect(try decoder.feed(stream.prefix(30)).map(\.type) == [0x0D])
        let rest = try decoder.feed(stream.dropFirst(30))
        #expect(rest.map(\.type) == [0x0B, 0x0A] && rest.map(\.sequence) == [11, 12])
        // Stray bytes before a header are skipped, as seen once on a Tab S9.
        let resynced = try decoder.feed(Data([0x5A]) + hex("434f4e4e0a00000018000000020000000d00000000000000"))
        #expect(resynced.map(\.sequence) == [13] && decoder.skippedBytes == 1)
        #expect(try decoder.feed(Data("garbage-bytes".utf8)).isEmpty)
    }

    @Test func opensPortsWithTheDevicesUUID() throws {
        var session = USBTunnelSession(ports: [.init(.fromDevice, .tcp, 7778)])
        _ = session.start()
        _ = try session.receive(message(9, kind: 2, sequence: 2, [0], tail: uuid + Data(count: 128)))
        let open = try writes(session.receive(message(0x0B, kind: 2, sequence: 3, [0])))
        // Byte for byte what the tablet accepted during the research.
        #expect(open.first?.body == hex("00010000") + uuid + hex("01011c00010000000400000006000000621e00000000000000000000"))
    }

    @Test func refusedPortEndsTheSession() throws {
        var session = USBTunnelSession(ports: [.init(.toDevice, .tcp, 7250)])
        _ = session.start()
        _ = try session.receive(message(9, kind: 2, sequence: 2, [0], tail: uuid))
        _ = try session.receive(message(0x0B, kind: 2, sequence: 3, [0]))
        let outputs = try session.receive(message(0x14, kind: 2, sequence: 4, [5, 0x100, 0, 0]))
        #expect(outputs.count == 1 && { if case .sessionEnded = outputs[0] { true } else { false } }())
    }

    @Test func streamToTheTablet() throws {
        var session = try readySession([.init(.toDevice, .tcp, 7250)])
        let (id, open) = session.openStream(to: 7250)
        let request = try #require(try writes(open).first)
        #expect(request.type == 3 && request.body == hex("00010000") + address + hex("01000000"))
        // Data queued before the tablet answers goes out once it does.
        #expect(try writes(session.send(Data("hello".utf8), on: id)).isEmpty)
        let opened = try session.receive(message(3, kind: 2, sequence: request.sequence, [0, 0, 0x100], tail: address + hex("ee030000")))
        #expect(opened.first == .streamOpened(id))
        let data = try #require(try writes(opened).first)
        #expect(data.type == 5 && data.body == hex("060000000001000004000000") + hex("01000000ee030000") + hex("521c0000521c000038000000") + hex("05000000") + Data("hello".utf8))

        // The tablet's data is acknowledged and delivered.
        let incoming = message(5, kind: 1, sequence: 8, [6, 0x100, 4, 0x3EE, id, 7250, 0, 0x38, 3], tail: Data("abc".utf8))
        let delivered = try session.receive(incoming)
        #expect(delivered.contains(.received(id, Data("abc".utf8))))
        let ack = try #require(try writes(delivered).first)
        #expect(ack.kind == 2 && ack.sequence == 8 && ack.body == hex("00000000") + hex("3b000000") + hex("00000000"))

        // Closed by the tablet.
        let closed = try session.receive(message(4, kind: 1, sequence: 9, [0x100], tail: address + hex("01000000")))
        #expect(closed.contains(.streamClosed(id)))
        #expect(try writes(closed).first?.kind == 2)
    }

    @Test func refusedStream() throws {
        var session = try readySession([.init(.toDevice, .tcp, 7250)])
        let (id, open) = session.openStream(to: 7250)
        let request = try #require(try writes(open).first)
        // Status 4, errno 111: nothing listens on the tablet yet.
        let outputs = try session.receive(message(3, kind: 2, sequence: request.sequence, [4, 111, 0x100], tail: address + hex("00000000")))
        #expect(outputs == [.streamFailed(id)])
        #expect(session.send(Data([1]), on: id).isEmpty)
    }

    @Test func streamFromTheTablet() throws {
        var session = try readySession([.init(.fromDevice, .tcp, 7236)])
        // As captured: the tablet connected to the listening port.
        let outputs = try session.receive(message(3, kind: 1, sequence: 5, [0x100], tail: Data(count: 16) + hex("ea030000")))
        guard case .incomingStream(let id, port: 7236) = outputs.first else { Issue.record("no incoming stream"); return }
        let answer = try #require(try writes(session.acceptIncoming(id, connected: true)).first)
        #expect(answer.kind == 2 && answer.sequence == 5 && answer.body == Data(count: 8) + hex("00010000") + address + hex("01000000"))
        let data = try #require(try writes(session.send(Data("RTSP".utf8), on: id)).first)
        #expect(data.body.u32(at: 12) == id && data.body.u32(at: 16) == 0x3EA)

        // A refused local connection is reported back and forgotten.
        _ = try session.receive(message(3, kind: 1, sequence: 6, [0x100], tail: Data(count: 16) + hex("eb030000")))
        let refused = try #require(try writes(session.acceptIncoming(id + 1, connected: false)).first)
        #expect(refused.body == hex("040000006f00000000010000") + address + hex("02000000"))

        // Closed by us, with the tablet's id for the stream.
        let close = try #require(try writes(session.close(id)).first)
        #expect(close.type == 4 && close.body == hex("00010000") + address + hex("ea030000"))
    }

    @Test func splitsLargeWritesAndRespectsTheWindow() throws {
        var session = try readySession([.init(.toDevice, .tcp, 7250)])
        session.window = 3 * USBTunnel.maxMessageSize
        let (id, open) = session.openStream(to: 7250)
        let request = try #require(try writes(open).first)
        _ = try session.receive(message(3, kind: 2, sequence: request.sequence, [0, 0, 0x100], tail: address + hex("ee030000")))
        let sent = try writes(session.send(Data(count: 10 * USBTunnel.maxPayload), on: id))
        #expect(sent.count == 3 && sent.allSatisfy { $0.encoded.count <= USBTunnel.maxMessageSize })
        // Each acknowledgement lets one more chunk go.
        let more = try writes(session.receive(message(5, kind: 2, sequence: sent[0].sequence, [0, UInt32(sent[0].encoded.count), 0])))
        #expect(more.count == 1)
    }

    @Test(arguments: [false, true]) func closingAStreamWithAFullWindowLetsTheNextOneSend(closedByTheTablet: Bool) throws {
        var session = try readySession([.init(.toDevice, .tcp, 7250)])
        session.window = 3 * USBTunnel.maxMessageSize
        var ids: [USBTunnel.StreamID] = []
        for remote: UInt32 in [0x3EE, 0x3EF] {
            let (id, open) = session.openStream(to: 7250)
            let request = try #require(try writes(open).first)
            _ = try session.receive(message(3, kind: 2, sequence: request.sequence, [0, 0, 0x100], tail: address + le32(remote)))
            ids.append(id)
        }
        let sent = try writes(session.send(Data(count: 10 * USBTunnel.maxPayload), on: ids[0]))
        #expect(sent.count == 3)
        #expect(session.send(Data("next".utf8), on: ids[1]).isEmpty)

        // The first stream closes with most of its data still queued.
        if closedByTheTablet {
            let closed = try session.receive(message(4, kind: 1, sequence: 9, [0x100], tail: address + le32(ids[0])))
            #expect(closed.contains(.streamClosed(ids[0])) && closed.count == 2)
        } else {
            #expect(try writes(session.close(ids[0])).map(\.type) == [4])
        }
        #expect(session.send(Data([1]), on: ids[0]).isEmpty)

        // The next acknowledgement lets the second one send, and nothing more of the first goes out.
        let acknowledged = try sent.map { try writes(session.receive(message(5, kind: 2, sequence: $0.sequence, [0, UInt32($0.encoded.count), 0]))) }
        #expect(acknowledged.map(\.count) == [1, 0, 0])
        let data = try #require(acknowledged[0].first)
        #expect(data.body.u32(at: 12) == ids[1] && data.body.u32(at: 16) == 0x3EF && data.body.suffix(4) == Data("next".utf8))
    }

    @Test func datagramsToTheTablet() throws {
        var session = try readySession([.init(.toDevice, .udp, 19000)])
        let datagram = try #require(try writes(session.sendDatagram(Data(count: 1316), to: 19000, from: 40000)).first)
        #expect(datagram.body.u32(at: 0) == 17 && datagram.body.u32(at: 4) == 0x100 && datagram.body.u32(at: 32) == 1316)
        #expect(datagram.body.u32(at: 12) == 19000 && datagram.body.u32(at: 16) == 40000 && datagram.body.u32(at: 20) == 19000)
        #expect(session.sendDatagram(Data(count: USBTunnel.maxPayload + 1), to: 19000, from: 40000).isEmpty)
        #expect(session.sendDatagram(Data(count: 10), to: 19001, from: 40000).isEmpty)
        #expect(session.droppedDatagrams == 2)
    }

    @Test func addsPortsLater() throws {
        var session = try readySession([.init(.toDevice, .tcp, 7250)])
        let rtp = USBTunnel.Port(.toDevice, .udp, 19000)
        let request = try #require(try writes(session.addPort(rtp)).first)
        #expect(request.type == 0x14 && request.body.u32(at: 0) == 0x101 && request.body.u32(at: 80) == 17)
        #expect(session.sendDatagram(Data([1]), to: 19000, from: 1).isEmpty)   // not open yet
        #expect(try session.receive(message(0x14, kind: 2, sequence: request.sequence, [0, 0x101, 19000, 0])) == [.portOpened(rtp)])
        #expect(session.sendDatagram(Data([1]), to: 19000, from: 1).count == 1)
        #expect(session.addPort(rtp) == [.portOpened(rtp)])

        let other = USBTunnel.Port(.toDevice, .udp, 19001)
        let refused = try #require(try writes(session.addPort(other)).first)
        #expect(try session.receive(message(0x14, kind: 2, sequence: refused.sequence, [3, 0x102, 0, 0])) == [.portFailed(other)])
        #expect(session.isReady)
    }

    @Test func addsPortsWhileOpening() throws {
        let (first, early, late) = (USBTunnel.Port(.toDevice, .tcp, 7250), USBTunnel.Port(.toDevice, .udp, 19000), USBTunnel.Port(.toDevice, .udp, 19001))
        var session = USBTunnelSession(ports: [first])
        _ = session.start()
        // Not attached yet: opened with the others.
        #expect(session.addPort(early).isEmpty)
        _ = try session.receive(message(9, kind: 2, sequence: 2, [0], tail: uuid))
        #expect(try writes(session.receive(message(0x0B, kind: 2, sequence: 3, [0]))).map { $0.body.u32(at: 0) } == [0x100, 0x101])
        // Attached and still opening: asked for at once, only one time, and the session waits for it too.
        #expect(try session.receive(message(0x14, kind: 2, sequence: 4, [0])).isEmpty)
        let request = try #require(try writes(session.addPort(late)).first)
        #expect(request.type == 0x14 && request.sequence == 6 && request.body.u32(at: 0) == 0x102)
        #expect(session.addPort(late).isEmpty)
        #expect(try session.receive(message(0x14, kind: 2, sequence: 5, [0])).isEmpty)
        #expect(try session.receive(message(0x14, kind: 2, sequence: 5, [0])).isEmpty)   // a repeated answer does not count
        #expect(!session.isReady)
        #expect(try session.receive(message(0x14, kind: 2, sequence: 6, [0])) == [.ready])
        #expect(session.ports == [first, early, late] && session.isReady)
    }

    @Test func keepAliveAndSessionEnd() throws {
        var session = try readySession([])
        let first = try #require(try writes(session.keepAliveTick()).first)
        _ = try session.receive(message(0x0A, kind: 2, sequence: first.sequence, [0]))
        for _ in 0..<3 { #expect(try writes(session.keepAliveTick()).count == 1) }
        guard case .sessionEnded = session.keepAliveTick().first else { Issue.record("no end after silence"); return }

        // A stale "closed" from the previous session, read before our attach, is ignored.
        var fresh = USBTunnelSession(ports: [])
        _ = fresh.start()
        #expect(try fresh.receive(hex("434f4e4e0d0000001000000003000000")).isEmpty)

        var closed = try readySession([])
        let ended = try closed.receive(hex("434f4e4e0d0000001000000003000000"))
        guard case .sessionEnded = ended.first else { Issue.record("0x0d not handled"); return }
        #expect(closed.keepAliveTick().isEmpty)
    }

    @Test func stopClosesPorts() throws {
        var session = try readySession([.init(.toDevice, .tcp, 7250), .init(.fromDevice, .tcp, 7236)])
        let closes = try writes(session.stop())
        #expect(closes.map(\.type) == [0x15, 0x15])
        #expect(closes[0].body == uuid + hex("00010000"))
    }
}
