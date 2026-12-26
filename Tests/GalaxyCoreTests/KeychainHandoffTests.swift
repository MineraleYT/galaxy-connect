import Foundation
import Testing
@testable import GalaxyCore

/// A Keychain where each item belongs to the build that wrote it, as an ad-hoc signed one does.
private final class FakeKeychain: HandoffStore {
    var build: String
    var items: [String: (owner: String, data: Data)] = [:]
    /// Builds whose items this build may use without asking ("Consenti sempre").
    var allowed: Set<String> = []
    var failWrites = false
    var failListing = false
    private(set) var listings = 0

    init(build: String) { self.build = build }

    private func mayUse(_ key: String) -> Bool {
        guard let item = items[key] else { return true }
        return item.owner == build || allowed.contains(item.owner)
    }

    func keys() -> [String]? {
        listings += 1
        return failListing ? nil : Array(items.keys)
    }

    func readWithoutAsking(_ key: String) -> Data? {
        guard let item = items[key], mayUse(key) else { return nil }
        return item.data
    }

    func write(_ key: String, _ data: Data?) -> Bool {
        guard !failWrites, mayUse(key) else { return false }
        items[key] = data.map { (build, $0) }
        return true
    }
}

@Suite struct KeychainHandoffTests {
    private let file = FileManager.default.temporaryDirectory
        .appendingPathComponent("handoff-\(UUID().uuidString)/keychain-handoff.json")
    private let a = Data("credentials".utf8)
    private let b = Data("profile".utf8)

    @Test func carriesItemsToTheNextBuild() throws {
        let keychain = FakeKeychain(build: "old")
        _ = keychain.write("samsung-account", a)
        _ = keychain.write("account-profile", b)

        #expect(KeychainHandoff.handOver(keychain, file: file) == 2)
        #expect(keychain.items.isEmpty)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        #if canImport(Darwin)
        #expect(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #endif

        keychain.build = "new"
        #expect(KeychainHandoff.takeBack(keychain, file: file) == 2)
        #expect(keychain.readWithoutAsking("samsung-account") == a)
        #expect(keychain.readWithoutAsking("account-profile") == b)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func leavesItemsItCannotReadWithoutAsking() {
        let keychain = FakeKeychain(build: "older")
        _ = keychain.write("samsung-account", a)
        keychain.build = "old" // never allowed to read the older build's item
        #expect(KeychainHandoff.handOver(keychain, file: file) == 0)
        #expect(keychain.items["samsung-account"]?.owner == "older")
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func anItemStoredSinceWins() {
        let keychain = FakeKeychain(build: "old")
        _ = keychain.write("samsung-account", a)
        KeychainHandoff.handOver(keychain, file: file)
        keychain.build = "new"
        let typedAgain = Data("newer".utf8)
        _ = keychain.write("samsung-account", typedAgain)
        #expect(KeychainHandoff.takeBack(keychain, file: file) == 0)
        #expect(keychain.readWithoutAsking("samsung-account") == typedAgain)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func keepsTheFileUntilItsItemsAreStored() {
        let keychain = FakeKeychain(build: "old")
        _ = keychain.write("samsung-account", a)
        KeychainHandoff.handOver(keychain, file: file)
        keychain.build = "new"
        keychain.failWrites = true // a locked Keychain at the first start
        #expect(KeychainHandoff.takeBack(keychain, file: file) == 0)
        #expect(KeychainHandoff.read(file) == ["samsung-account": a])
        keychain.failWrites = false
        #expect(KeychainHandoff.takeBack(keychain, file: file) == 1)
        #expect(keychain.readWithoutAsking("samsung-account") == a)
    }

    @Test func dropsAnEntryWhoseOldItemIsInTheWay() {
        let keychain = FakeKeychain(build: "old")
        _ = keychain.write("samsung-account", a)
        KeychainHandoff.handOver(keychain, file: file)
        // The old build could not delete it: put it back as the old build's.
        keychain.items["samsung-account"] = ("old", a)
        keychain.build = "new"
        #expect(KeychainHandoff.takeBack(keychain, file: file) == 0)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    /// Nearly every launch: nothing was handed over.
    @Test func withoutAFileNothingHappens() throws {
        let keychain = FakeKeychain(build: "new")
        let folder = file.deletingLastPathComponent()
        #expect(KeychainHandoff.takeBack(keychain, file: file) == 0)
        #expect(!FileManager.default.fileExists(atPath: folder.path))

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(KeychainHandoff.takeBack(keychain, file: file) == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        #expect(keychain.items.isEmpty)
        #expect(keychain.listings == 0)
    }

    @Test func removesAFileWithoutItems() {
        let keychain = FakeKeychain(build: "new")
        #expect(KeychainHandoff.write([:], to: file))
        #expect(KeychainHandoff.takeBack(keychain, file: file) == 0)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(keychain.items.isEmpty)
        #expect(keychain.listings == 0)
    }

    @Test(arguments: [false, true]) func listsTheKeychainOnceWhenWritesFail(failListing: Bool) {
        let keychain = FakeKeychain(build: "new")
        let waiting = ["account-profile": b, "phone-book-key": a, "samsung-account": a]
        #expect(KeychainHandoff.write(waiting, to: file))
        keychain.failWrites = true
        keychain.failListing = failListing // no answer is not asked again either
        #expect(KeychainHandoff.takeBack(keychain, file: file) == 0)
        #expect(keychain.listings == 1)
        #expect(KeychainHandoff.read(file) == waiting)

        keychain.failWrites = false
        #expect(KeychainHandoff.takeBack(keychain, file: file) == 3)
        #expect(keychain.listings == 1) // not needed when every write succeeds
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func mergesWithItemsStillWaiting() {
        let keychain = FakeKeychain(build: "old")
        _ = keychain.write("samsung-account", a)
        KeychainHandoff.handOver(keychain, file: file)
        _ = keychain.write("account-profile", b)
        #expect(KeychainHandoff.handOver(keychain, file: file) == 1)
        #expect(KeychainHandoff.read(file) == ["samsung-account": a, "account-profile": b])
    }

    @Test func neverReplacesAFileItCannotRead() throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: file)
        let keychain = FakeKeychain(build: "old")
        _ = keychain.write("samsung-account", a)
        #expect(KeychainHandoff.handOver(keychain, file: file) == 0)
        #expect(keychain.items["samsung-account"] != nil)
        #expect(KeychainHandoff.takeBack(keychain, file: file) == 0)
        #expect(try Data(contentsOf: file) == Data("not json".utf8))
    }
}
