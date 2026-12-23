import Foundation
import CLinuxBT
import GalaxyCore

/// A connected socket as a byte stream: the phone's LE L2CAP channel, or a TCP data socket.
/// Writes are cut to `mtu` (an L2CAP SDU limit) and the reader reassembles frames, like
/// CoreBluetooth's and Network's streams on the Mac.
final class SocketLink {
    private let fd: Int32
    let mtu: Int

    init(fd: Int32, mtu: Int) {
        self.fd = fd
        self.mtu = mtu
    }

    /// Opens an LE credit-based L2CAP channel, or a Bluetooth classic one with `classic`.
    /// Blocks until it is open (the kernel gives up after about 40 s).
    static func l2cap(address: BluetoothAddress, random: Bool = false, classic: Bool = false, psm: UInt16) throws -> SocketLink {
        var mtu: UInt16 = 0
        let type: Int32 = classic ? 0 : (random ? 2 : 1)
        let fd = address.bytes.withUnsafeBufferPointer { gc_l2cap_connect($0.baseAddress, type, psm, &mtu) }
        guard fd >= 0 else { throw GalaxyError.rejected("Canale L2CAP non aperto: \(String(cString: strerror(errno))).") }
        // The kernel reports it only on LE: classic channels use the default 672, LE at least 23.
        return SocketLink(fd: fd, mtu: mtu > 0 ? Int(mtu) : (classic ? 672 : 23))
    }

    /// Connects to a device on the LAN. Blocks until connected or refused.
    static func tcp(host: String, port: UInt16) throws -> SocketLink {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else { throw GalaxyError.rejected("Indirizzo non valido.") }
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
        guard fd >= 0 else { throw GalaxyError.rejected("Socket non creato: \(String(cString: strerror(errno))).") }
        tune(fd)
        // A phone that left the network never answers: give up after 6 s.
        var timeout = timeval(tv_sec: 6, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        guard connected else {
            let reason = String(cString: strerror(errno))
            Glibc.close(fd)
            throw GalaxyError.rejected("Collegamento TCP non riuscito: \(reason).")
        }
        return SocketLink(fd: fd, mtu: 256 * 1024)
    }

    /// Listens on a free TCP port and calls `onAccept` (on the main queue) with each socket.
    static func listen(onAccept: @escaping (SocketLink) -> Void) throws -> UInt16 {
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
        guard fd >= 0 else { throw GalaxyError.rejected("Socket non creato: \(String(cString: strerror(errno))).") }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && Glibc.listen(fd, 4) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound else {
            let reason = String(cString: strerror(errno))
            Glibc.close(fd)
            throw GalaxyError.rejected("Nessuna porta libera: \(reason).")
        }
        Thread.detachNewThread {
            while true {
                let client = accept(fd, nil, nil)
                if client >= 0 {
                    // Not inherited by wl-copy, which outlives us and would keep the socket open.
                    _ = fcntl(client, F_SETFD, FD_CLOEXEC)
                    tune(client)
                    DispatchQueue.main.async { onAccept(SocketLink(fd: client, mtu: 256 * 1024)) }
                } else if errno != EINTR {
                    return
                }
            }
        }
        return UInt16(bigEndian: address.sin_port)
    }

    /// Like the Mac's `phoneLink`: a device that leaves the network never closes its socket, so
    /// drop it after 6 s of unacknowledged data or 3 failed probes when idle.
    private static func tune(_ fd: Int32) {
        func set(_ level: Int32, _ option: Int32, _ value: Int32) {
            var value = value
            setsockopt(fd, level, option, &value, socklen_t(MemoryLayout<Int32>.size))
        }
        set(Int32(IPPROTO_TCP), TCP_NODELAY, 1)
        set(SOL_SOCKET, SO_KEEPALIVE, 1)
        set(Int32(IPPROTO_TCP), TCP_KEEPIDLE, 5)
        set(Int32(IPPROTO_TCP), TCP_KEEPINTVL, 2)
        set(Int32(IPPROTO_TCP), TCP_KEEPCNT, 3)
        set(Int32(IPPROTO_TCP), TCP_USER_TIMEOUT, 6000)
    }

    /// Reads on a background thread until the channel closes; then closes the socket.
    func start(onData: @escaping (Data) -> Void, onClose: @escaping (String) -> Void) {
        started = true
        let fd = self.fd
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = read(fd, &buffer, buffer.count)
                if count > 0 { onData(Data(buffer[0..<count])); continue }
                if count < 0 && errno == EINTR { continue }
                let reason = count == 0 ? "Il canale si è chiuso." : "Lettura non riuscita: \(String(cString: strerror(errno)))."
                Glibc.close(fd)
                onClose(reason)
                return
            }
        }
    }

    /// shortcut: blocking writes on the caller's thread; frames are small, a queue would matter only for big uploads.
    func send(_ data: Data) -> Bool {
        var offset = data.startIndex
        while offset < data.endIndex {
            let end = min(offset + mtu, data.endIndex)
            let written = data[offset..<end].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if written < 0 && errno == EINTR { continue }
            guard written > 0 else { return false }
            offset += written
        }
        return true
    }

    private var started = false

    /// Wakes the reader, which closes the socket and reports the close; without one, closes it here.
    func close() {
        shutdown(fd, Int32(SHUT_RDWR))
        if !started { started = true; Glibc.close(fd) }
    }
}
