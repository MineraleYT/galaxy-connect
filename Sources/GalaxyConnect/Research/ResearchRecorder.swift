#if DEBUG
import Foundation
import GalaxyCore

/// Protocol research tools (debug builds only; see Research/README.md).
///
/// One recorder per device connection. Everything lands in
/// ~/Library/Logs/GalaxyConnect, named after the device kind (phone, tablet):
/// - `resources-<kind>-<time>.json`: the device's resource tree (handler 9),
///   with `debug.dumpResources` on, at every connection or on request;
/// - `context-<kind>.log`: the device's context LTV items (BLE advertisements
///   and command packets), de-obfuscated, whenever they change, with `debug.logContext` on;
/// - `research-<kind>.log`: commands on handlers the app does not implement,
///   and raw commands sent with the `debug.rawCommand` hook.
@MainActor
final class ResearchRecorder {
    /// Handlers the device registers that the app does not implement.
    static let unimplementedHandlers: Set<UInt64> = [1, 3, 4, 5, 7, 8, 13, 14]

    var tag = "device"
    private var lastContext: [String: String] = [:]

    static var dumpResources: Bool { UserDefaults.standard.bool(forKey: "debug.dumpResources") }
    static var logContext: Bool { UserDefaults.standard.bool(forKey: "debug.logContext") }

    /// Every incoming command. Returns true when the command was only for research
    /// (a resource tree we asked for) and needs no further handling.
    func observe(_ packet: CommandPacket, _ command: Command, fingerprint: Data?) -> Bool {
        if Self.unimplementedHandlers.contains(packet.handler) {
            record("RX handler \(packet.handler) cmd \(command.id) kind \(command.kind): \(Self.describe(command.payload))")
        }
        if Self.logContext, !packet.extendedContext.isEmpty {
            // Same obfuscation as a BLE advertisement: decode it with the account fingerprint.
            let plain = fingerprint.flatMap { Advertisement.decode(Data([0x75, 0x00]) + packet.extendedContext, fingerprint: $0) }
            recordContext(plain.map { Data($0.raw) }, raw: packet.extendedContext, source: "cmd")
        }
        if packet.handler == DeviceResources.handler, command.kind == Command.Kind.response.rawValue {
            saveResources(command.payload)
            return true
        }
        return false
    }

    /// A de-obfuscated advertisement seen while connected.
    func observe(advertisement context: Data) {
        guard Self.logContext else { return }
        recordContext(context, raw: context, source: "adv")
    }

    func sent(handler: UInt64, command: UInt64, kind: Command.Kind, payload: Data) {
        record("TX handler \(handler) cmd \(command) kind \(kind.rawValue): \(Self.describe(payload))")
    }

    static func describe(_ payload: Data) -> String {
        let hex = payload.prefix(512).map { String(format: "%02x", $0) }.joined(separator: " ")
        let text = String(decoding: payload.prefix(2048), as: UTF8.self).filter { !$0.isNewline }
        return "[\(payload.count) B] \(hex) | \(text)"
    }

    // MARK: Files

    private func recordContext(_ decoded: Data?, raw: Data, source: String) {
        var bytes = [UInt8](raw)
        if let decoded {
            let frame = [UInt8](decoded)
            if frame.count >= 16, Int(frame[14]) + Int(frame[15]) <= frame.count {
                bytes = Array(frame[Int(frame[14])..<Int(frame[14]) + Int(frame[15])])
            }
        }
        let text = bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
        guard text != lastContext[source] else { return }
        lastContext[source] = text
        append("\(source)\(decoded == nil ? "-raw" : "") \(text)", to: "context-\(tag).log")
    }

    private func record(_ text: String) {
        append(text, to: "research-\(tag).log")
    }

    /// A handler 9 response: `[result] [id (4)] [JSON]`.
    private func saveResources(_ payload: Data) {
        let bytes = [UInt8](payload)
        guard bytes.count > 5 else {
            record("resources: result \(bytes.first ?? 255), no body")
            return
        }
        let body = Data(bytes.dropFirst(5))
        let pretty = (try? JSONSerialization.jsonObject(with: body))
            .flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.prettyPrinted, .sortedKeys]) } ?? body
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false).timeSeparator(.omitted))
        do {
            try pretty.write(to: Self.folder().appending(path: "resources-\(tag)-\(stamp).json"))
            Log.link.info("Resources of \(self.tag, privacy: .public) saved, \(body.count, privacy: .public) bytes")
        } catch {
            Log.link.error("Resources of \(self.tag, privacy: .public) not saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func append(_ text: String, to name: String) {
        let line = Data("\(Date().formatted(.iso8601)) \(text)\n".utf8)
        let file = Self.folder().appending(path: name)
        if let handle = try? FileHandle(forWritingTo: file) {
            handle.seekToEndOfFile()
            handle.write(line)
            try? handle.close()
        } else {
            try? line.write(to: file)
        }
    }

    private static func folder() -> URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/GalaxyConnect")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
#endif
