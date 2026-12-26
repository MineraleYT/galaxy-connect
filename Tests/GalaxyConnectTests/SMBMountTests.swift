import Foundation
import Testing
@testable import GalaxyConnect

/// Always on a file and defaults of its own: the real nsmb.conf is the user's.
@Suite final class SMBMountTests {
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent("nsmb-\(UUID().uuidString).conf")
    private let defaults = MemoryDefaults()
    private static let block = "\n# BEGIN Galaxy Connect\n[10.0.0.2]\nprotocol_vers_map=2\n# END Galaxy Connect\n"

    deinit { try? FileManager.default.removeItem(at: file) }

    private var contents: Data? { try? Data(contentsOf: file) }
    private func configure(_ protocolMap: String?) throws -> Bool {
        try SMBMount.configure(host: "10.0.0.2", protocolMap: protocolMap, file: file, defaults: defaults)
    }

    /// No file, the user's own settings, and a file that isn't UTF-8.
    @Test(arguments: [nil, Data("[default]\nsigning_required=yes\n".utf8), Data([0x5B, 0xFF, 0xFE, 0x0A])])
    func blockIsAddedThenTakenOut(original: Data?) throws {
        try original?.write(to: file)
        #expect(try configure("2"))
        let text = original.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        #expect(contents == Data((text + Self.block).utf8))
        SMBMount.recover(file: file, defaults: defaults)
        #expect(contents == original)
        #expect(defaults.dictionary(forKey: SMBMount.journalKey) == nil)
    }

    @Test func hostTheUserConfiguredIsLeftAlone() throws {
        let original = Data("  [10.0.0.2] \nprotocol_vers_map=6\n".utf8)
        try original.write(to: file)
        #expect(try !configure("2"))
        #expect(contents == original)
        #expect(defaults.dictionary(forKey: SMBMount.journalKey) == nil)
    }

    /// The automatic attempt writes nothing, but still clears what an interrupted mount left.
    @Test func automaticAttemptOnlyRecovers() throws {
        #expect(try configure("2"))
        #expect(try !configure(nil))
        #expect(contents == nil)
        #expect(defaults.dictionary(forKey: SMBMount.journalKey) == nil)
    }
}

/// In memory: a suite of its own would leave an empty plist in ~/Library/Preferences.
private final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func dictionary(forKey key: String) -> [String: Any]? { values[key] as? [String: Any] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }
}
