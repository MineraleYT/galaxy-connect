#if canImport(Darwin)
import Foundation
import Darwin

/// Minimal IPv4 UDP socket with a dispatch read source. Binds to an ephemeral port by default.
public final class UDPSocket: @unchecked Sendable {
    public let port: UInt16
    private var fd: Int32
    private var source: DispatchSourceRead?
    private let queue: DispatchQueue

    public init(queue: DispatchQueue, bindAddress: String = "0.0.0.0", port requested: UInt16 = 0) throws {
        self.queue = queue
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { throw GalaxyError.malformed("Could not open call audio port.") }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = requested.bigEndian
        guard inet_pton(AF_INET, bindAddress, &address.sin_addr) == 1 else {
            Darwin.close(descriptor)
            throw GalaxyError.malformed("Invalid call audio address.")
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            Darwin.close(descriptor)
            throw GalaxyError.malformed("Could not bind a call audio port.")
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        port = UInt16(bigEndian: actual.sin_port)
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        fd = descriptor
    }

    /// Calls `handler(data, sourceIP, sourcePort)` on the socket's queue for each datagram.
    public func startReceiving(_ handler: @escaping @Sendable (Data, String, UInt16) -> Void) {
        stopReceiving()
        let descriptor = fd
        let read = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        read.setEventHandler {
            // Room for any datagram: a cut one would corrupt a video frame unnoticed.
            var buffer = [UInt8](repeating: 0, count: 65_536)
            for _ in 0..<32 {
                var from = sockaddr_in()
                var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(descriptor, &buffer, buffer.count, 0, $0, &length)
                    }
                }
                if n <= 0 { break }
                var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                inet_ntop(AF_INET, &from.sin_addr, &text, socklen_t(INET_ADDRSTRLEN))
                handler(Data(buffer.prefix(n)), String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self), UInt16(bigEndian: from.sin_port))
            }
        }
        read.resume()
        source = read
    }

    @discardableResult
    public func send(_ data: Data, to ip: String, port: UInt16) -> Bool {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard fd >= 0, inet_pton(AF_INET, ip, &address.sin_addr) == 1 else { return false }
        return data.withUnsafeBytes { raw in
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, raw.baseAddress, data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == data.count
                }
            }
        }
    }

    /// Larger kernel buffer for bursty streams (video keyframes).
    /// Returns the size granted (the kernel refuses sizes near kern.ipc.maxsockbuf).
    @discardableResult
    public func setReceiveBuffer(_ bytes: Int32) -> Int32 {
        var value = bytes
        while value >= 1 << 18, setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &value, socklen_t(MemoryLayout<Int32>.size)) != 0 { value /= 2 }
        var granted: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_RCVBUF, &granted, &length)
        return granted
    }

    public func stopReceiving() {
        source?.cancel()
        source = nil
    }

    /// A running read handler keeps calling recvfrom on the descriptor, so with a read source
    /// active the descriptor is closed by its cancel handler, after that handler has returned.
    public func close() {
        let descriptor = fd
        fd = -1
        guard descriptor >= 0 else { stopReceiving(); return }
        if let source {
            source.setCancelHandler { Darwin.close(descriptor) }
            stopReceiving()
        } else {
            Darwin.close(descriptor)
        }
    }

    deinit { close() }
}
#endif
