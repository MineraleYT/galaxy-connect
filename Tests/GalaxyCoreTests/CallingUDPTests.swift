#if canImport(Darwin)
import Foundation
import Darwin
import Testing
@testable import GalaxyCore

@Suite struct CallingUDPTests {
    /// The descriptor bound to 127.0.0.1:`port`, found by asking every open descriptor its local address.
    /// Matching on the address, not the number, keeps the check right while parallel tests reuse numbers.
    func descriptor(boundTo port: UInt16) -> Int32? {
        (0..<getdtablesize()).first { bound(port, on: $0) }
    }

    func bound(_ port: UInt16, on fd: Int32) -> Bool {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return result == 0 && address.sin_family == sa_family_t(AF_INET)
            && UInt16(bigEndian: address.sin_port) == port && address.sin_addr.s_addr == inet_addr("127.0.0.1")
    }

    @Test func closeLeavesTheDescriptorToTheReadSourceCancelHandler() throws {
        let queue = DispatchQueue(label: "udp.close")
        let socket = try UDPSocket(queue: queue, bindAddress: "127.0.0.1")
        let fd = try #require(descriptor(boundTo: socket.port))
        socket.startReceiving { _, _, _ in }

        // Hold the socket's queue as a running read handler would: nothing may close the
        // descriptor under it, or its next recvfrom could read from a reused number.
        let holding = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        queue.async { holding.signal(); release.wait() }
        holding.wait()
        socket.close()
        #expect(bound(socket.port, on: fd), "closed while the read source could still be using it")
        #expect(!socket.send(Data([1]), to: "127.0.0.1", port: socket.port), "send must stop at once")
        release.signal()

        // The cancel handler runs on the queue once it is free and closes the descriptor.
        let deadline = ContinuousClock.now + .seconds(2)
        while bound(socket.port, on: fd), ContinuousClock.now < deadline { usleep(10_000) }
        #expect(!bound(socket.port, on: fd), "never closed")
    }

    @Test func closeWithoutAReadSourceClosesAtOnce() throws {
        let socket = try UDPSocket(queue: DispatchQueue(label: "udp.idle"), bindAddress: "127.0.0.1")
        let fd = try #require(descriptor(boundTo: socket.port))
        socket.close()
        #expect(!bound(socket.port, on: fd))
    }

    @Test func receivingStillWorksAfterRestartingTheSource() async throws {
        let receiver = try UDPSocket(queue: DispatchQueue(label: "udp.rx"), bindAddress: "127.0.0.1")
        let sender = try UDPSocket(queue: DispatchQueue(label: "udp.tx"), bindAddress: "127.0.0.1")
        let got = DatagramBox()
        receiver.startReceiving { _, _, _ in }
        receiver.startReceiving { data, _, _ in got.append(data) } // the `.replace` path: same fd, new source
        let deadline = ContinuousClock.now + .seconds(2)
        while got.count == 0, ContinuousClock.now < deadline {
            sender.send(Data([7]), to: "127.0.0.1", port: receiver.port)
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(got.count > 0)
        receiver.close()
        sender.close()
    }
}

private final class DatagramBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Data] = []
    func append(_ data: Data) { lock.withLock { items.append(data) } }
    var count: Int { lock.withLock { items.count } }
}
#endif
