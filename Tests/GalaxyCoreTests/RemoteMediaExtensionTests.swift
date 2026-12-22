import Foundation
import Testing
@testable import GalaxyCore

/// Security finding S06: the name a remote-media file gets in ~/Downloads must not keep the
/// extension the device announced (S06) whenever the bytes are not a known image or PDF.
/// These tests feed a hostile device's file through the same path
/// the app uses (`RemoteMediaDownload` -> `RemoteMedia.fileName`) and expect only
/// media extensions to come out.
@Suite struct RemoteMediaExtensionTests {
    /// What the device may legitimately send (photo, scan as image/PDF, scan as text).
    static let allowed: Set<String> = ["jpg", "png", "heic", "pdf", "txt"]

    /// A `.terminal` profile whose CommandString runs as soon as the file is opened.
    static let terminalProfile = Data("""
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict>
    <key>CommandString</key><string>echo S06-poc</string>
    <key>RunCommandAsShell</key><false/>
    <key>type</key><string>Window Settings</string>
    </dict></plist>
    """.utf8)

    /// Runs one file through the download state machine and returns the name the app saves it under.
    private func savedName(announced: String, bytes: Data) throws -> String {
        var download = RemoteMediaDownload()
        let header = #"{"fileName":"\#(announced)","fileSize":\#(bytes.count),"returnType":1}"#
        _ = try download.receive(.command(Command(id: 3, kind: .request, payload: Data(header.utf8))))
        let outputs = try download.receive(.chunk(bytes))
        guard case .file(let data, let original) = try #require(outputs.last) else {
            Issue.record("no file delivered")
            return ""
        }
        return RemoteMedia.fileName(for: data, original: original, kind: .photo, date: Date(timeIntervalSince1970: 0))
    }

    @Test(arguments: ["terminal", "webloc", "inetloc", "fileloc", "dmg", "pkg", "command", "app", "scpt", "jar", "html"])
    func peerChosenExtensionReachesDownloads(ext: String) throws {
        let name = try savedName(announced: "TEMP1796767968344.\(ext)", bytes: Self.terminalProfile)
        let saved = (name as NSString).pathExtension.lowercased()
        #expect(saved.isEmpty || Self.allowed.contains(saved), "S06: saved to Downloads as \"\(name)\"")
    }

    @Test func realPhotoKeepsItsExtension() throws {
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE1, 0, 0, 0, 0, 0, 0, 0, 0])
        #expect(try savedName(announced: "TEMP1.terminal", bytes: jpeg).hasSuffix(".jpg"))
    }
}
