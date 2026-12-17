import Darwin
import Foundation

/// Starts the tablet's Second screen player through the helper app in
/// `tools/SecondScreenBridge`, which runs on the tablet: one TCP line over the
/// LAN, no adb, no cable, no Wi-Fi Direct.
///
/// The helper answers `OK` when it started the player, `TAP` when Android
/// would not let it start an activity from the background and it posted a
/// notification instead, `ERR …` otherwise.
enum SecondScreenBridge {
    static let port: UInt16 = 7241

    enum Reply: Equatable {
        case started
        case tap
        case failed(String)
    }

    /// The tablet is on the same Wi-Fi: a refused connection means the helper
    /// is not installed or not running, and adb can still do the job.
    static func isReachable(tabletIP: String, timeout: TimeInterval = 1.5) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: connect(host: tabletIP, timeout: timeout) != nil)
            }
        }
    }

    static func start(tabletIP: String, rtspPort: UInt16, timeout: TimeInterval = 2.5) async -> Reply {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: start(tabletIP: tabletIP, rtspPort: rtspPort, timeout: timeout))
            }
        }
    }

    private static func start(tabletIP: String, rtspPort: UInt16, timeout: TimeInterval) -> Reply {
        guard let descriptor = connect(host: tabletIP, timeout: timeout) else {
            return .failed("unreachable")
        }
        defer { close(descriptor) }
        var receive = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &receive, socklen_t(MemoryLayout<timeval>.size))
        let line = Array("START \(rtspPort)\n".utf8)
        guard send(descriptor, line, line.count, 0) == line.count else { return .failed("send") }
        var buffer = [UInt8](repeating: 0, count: 256)
        let count = recv(descriptor, &buffer, buffer.count, 0)
        guard count > 0 else { return .failed("no reply") }
        let reply = String(decoding: buffer[0..<Int(count)], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if reply.hasPrefix("OK") { return .started }
        if reply == "TAP" { return .tap }
        return .failed(reply)
    }

    /// A connected socket, or nil when the helper is not there.
    private static func connect(host: String, timeout: TimeInterval) -> Int32? {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else {
            close(descriptor)
            return nil
        }
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connected != 0 {
            guard errno == EINPROGRESS else {
                close(descriptor)
                return nil
            }
            var pending = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
            let milliseconds = Int32(max(1, timeout * 1000))
            guard poll(&pending, 1, milliseconds) == 1 else {
                close(descriptor)
                return nil
            }
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &length)
            guard error == 0 else {
                close(descriptor)
                return nil
            }
        }
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) & ~O_NONBLOCK)
        return descriptor
    }
}
