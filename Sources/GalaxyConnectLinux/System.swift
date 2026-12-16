import Foundation
import GalaxyCore

/// GALAXY_DEBUG=1 logs every command and copy event with millisecond times (never payloads).
let verbose = ProcessInfo.processInfo.environment["GALAXY_DEBUG"] == "1"

func log(_ text: String) {
    let time = Date().formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute().second().secondFraction(.fractional(3)))
    FileHandle.standardError.write(Data("[\(time)] \(text)\n".utf8))
}

/// Account files in ~/.config/galaxy-connect, readable only by the user. The credentials live in
/// the keyring (KeyringCredentialStore); their file is the fallback without one.
enum Files {
    static let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]
        ?? NSHomeDirectory() + "/.config").appendingPathComponent("galaxy-connect")
    static let profile = directory.appendingPathComponent("profile.json")
    static let credentials = directory.appendingPathComponent("credentials.json")
    static let callback = directory.appendingPathComponent("signin-callback")
    static let lock = directory.appendingPathComponent("run.lock")
    /// The clipboard sequence counters: the phone ignores copy events whose number it has already seen.
    /// Older versions' single file, read once per device when its own is missing.
    static let sequences = directory.appendingPathComponent("clipboard.json")
    /// Each device keeps its own counters: one device's last numbers would be stale for another.
    static func sequences(for peer: AccountProfile.Peer) -> URL {
        directory.appendingPathComponent("clipboard-\(peer.address.description).json")
    }
    static let settings = directory.appendingPathComponent("settings.json")

    static func write(_ data: Data, to url: URL) throws {
        // The folder is 0700, so the file is never readable by others even before its chmod.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func remove(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    static func loadProfile() -> AccountProfile? {
        (try? Data(contentsOf: profile)).flatMap { try? JSONDecoder().decode(AccountProfile.self, from: $0) }
    }
}

/// The clipboard through wl-clipboard on Wayland, xclip on X11 sessions.
enum Clipboard {
    /// X11 only when no Wayland display is there: under Wayland, X apps share its clipboard anyway.
    private static let x11 = ProcessInfo.processInfo.environment["WAYLAND_DISPLAY"] == nil
        && ProcessInfo.processInfo.environment["DISPLAY"] != nil

    static func set(_ text: String) { copy(Data(text.utf8), type: nil) }

    /// An image from the phone, typed by its file name.
    static func set(image: Data, name: String) {
        let type = switch (name as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg": "image/jpeg"
        case "heic": "image/heic"
        default: "image/png"
        }
        log("Immagine dal telefono: \(image.count / 1024) KB.")
        written = image
        copy(image, type: type)
    }

    private static func copy(_ data: Data, type: String?) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = x11
            // In the foreground (-quiet), so the watcher knows that a running child xclip owns the clipboard.
            ? ["xclip", "-quiet", "-selection", "clipboard"] + (type.map { ["-target", $0] } ?? [])
            : ["wl-copy"] + (type.map { ["--type", $0] } ?? [])
        let input = Pipe()
        process.standardInput = input
        if x11 {  // -quiet narrates each paste on stderr.
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        }
        do {
            try process.run()
            input.fileHandleForWriting.write(data)
            try input.fileHandleForWriting.close()
        } catch {
            log("\(x11 ? "xclip" : "wl-copy") non riuscito: \(error)")
        }
    }

    enum Copy {
        case text(String)
        case image(Data, name: String)
    }

    /// The last image put on the clipboard or announced, so it is not sent (back) to the phone twice.
    private static var written: Data?

    /// Calls `onCopy` on the main queue with each text or image copied on this computer. A copied file
    /// comes first, then text, then image data. Items that password managers mark as secret (KDE's
    /// hint) are skipped, like concealed items on the Mac. One base64 line per copy, tagged T/U/P/J.
    /// A single PNG or JPEG file copied in a file manager, sent as it is. Other files are not sent.
    static func image(fromURIList list: String) -> Copy? {
        let uris = list.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
        guard uris.count == 1, let url = URL(string: uris[0]), url.isFileURL, ["png", "jpg", "jpeg"].contains(url.pathExtension.lowercased()),
              let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
              size > 0, size <= ClipboardData.imageLimit,
              let data = try? Data(contentsOf: url) else { return nil }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return .image(data, name: "image.png") }
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return .image(data, name: "image.jpg") }
        return nil
    }

    static func watch(onCopy: @escaping (Copy) -> Void) -> Process? {
        let (list, get, text) = x11
            ? ("xclip -o -selection clipboard -target TARGETS", "xclip -o -selection clipboard -target", "UTF8_STRING")
            : ("wl-paste --list-types", "wl-paste --no-newline --type", "text")
        let read = """
        types=$(\(list) 2>/dev/null)
        has() { printf '%s\\n' "$types" | grep -qx "$1"; }
        if has x-kde-passwordManagerHint; then echo
        elif has text/uri-list; then printf U; \(get) text/uri-list | base64 -w0; echo
        elif has 'text/plain.*' || has UTF8_STRING; then printf T; \(get) \(text) | base64 -w0; echo
        elif has image/png; then printf P; \(get) image/png | base64 -w0; echo
        elif has image/jpeg; then printf J; \(get) image/jpeg | base64 -w0; echo
        else echo; fi
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = x11
            // xclip cannot watch: every 0.5 s, compare the owner's TARGETS and TIMESTAMP, which change with each copy.
            // Owners without TIMESTAMP (xclip, which answers any target with its whole data) are compared by their text,
            // or by their image unless the owner is our own xclip, which would mean re-reading the phone's image forever.
            // shortcut: another owner of an image without TIMESTAMP is re-read every 0.5 s; use XFixes events if that costs.
            ? ["sh", "-c", """
              command -v xclip >/dev/null || { echo "xclip non disponibile: gli appunti vanno solo dal telefono al computer." >&2; exit 1; }
              while sleep 0.5; do
              kill -0 "$GALAXY_PID" 2>/dev/null || exit
              now=$(t=$(\(list) 2>/dev/null); echo "$t"; case "$t" in
              *TIMESTAMP*) \(get) TIMESTAMP;; *UTF8_STRING*) \(get) UTF8_STRING;;
              *image/png*) pgrep -xP "$GALAXY_PID" xclip >/dev/null || \(get) image/png;;
              *image/jpeg*) pgrep -xP "$GALAXY_PID" xclip >/dev/null || \(get) image/jpeg;; esac 2>/dev/null | cksum)
              [ "$now" = "$last" ] && continue; last=$now
              \(read)
              done
              """]
            // A watcher left behind (we crashed) ends itself at the next copy.
            : ["wl-paste", "--watch", "sh", "-c", """
              kill -0 "$GALAXY_PID" 2>/dev/null || { kill -KILL $PPID; exit; }
              cat >/dev/null
              \(read)
              """]
        process.environment = ProcessInfo.processInfo.environment.merging(["GALAXY_PID": String(getpid())]) { $1 }
        let output = Pipe()
        process.standardOutput = output
        var pending = Data()
        output.fileHandleForReading.readabilityHandler = { handle in
            pending.append(handle.availableData)
            while let end = pending.firstIndex(of: 0x0A) {
                let line = pending[pending.startIndex..<end]
                pending = Data(pending[(end + 1)...])
                guard let tag = line.first, let decoded = Data(base64Encoded: Data(line.dropFirst())), !decoded.isEmpty else { continue }
                let copy: Copy? = switch tag {
                case UInt8(ascii: "T"): String(data: decoded, encoding: .utf8).map(Copy.text)
                case UInt8(ascii: "P"): .image(decoded, name: "image.png")
                case UInt8(ascii: "J"): .image(decoded, name: "image.jpg")
                case UInt8(ascii: "U"): String(data: decoded, encoding: .utf8).flatMap(image(fromURIList:))
                default: nil
                }
                guard let copy else { continue }
                DispatchQueue.main.async {
                    // Skip the phone's own image coming back, and the repeats KDE fires for one file copy.
                    if case .image(let data, _) = copy {
                        guard data != written, data.count <= ClipboardData.imageLimit else { return }
                        written = data
                    } else {
                        written = nil
                    }
                    onCopy(copy)
                }
            }
        }
        do { try process.run() } catch {
            log("wl-paste non disponibile: gli appunti vanno solo dal telefono al computer.")
            return nil
        }
        return process
    }
}
