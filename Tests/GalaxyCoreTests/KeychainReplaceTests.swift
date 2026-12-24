import Foundation
import Testing
@testable import GalaxyCore

/// A Keychain whose removes and adds can be made to fail.
private final class FakeStore: ReplaceableStore {
    var items: [String: Data] = [:]
    /// Keys macOS would ask about before giving their data.
    var asks: Set<String> = []
    var removeFails: Int32?
    /// Adds that fail, in order; nil lets an add through.
    var addResults: [Int32?] = []
    private(set) var adds: [Data] = []

    func readWithoutAsking(_ key: String) -> Data? { asks.contains(key) ? nil : items[key] }

    func remove(_ key: String) -> Int32? {
        if let removeFails { return removeFails }
        items[key] = nil
        return nil
    }

    func add(_ key: String, _ data: Data) -> Int32? {
        adds.append(data)
        let result = addResults.isEmpty ? nil : addResults.removeFirst()
        if result == nil { items[key] = data }
        return result
    }
}

@Suite struct KeychainReplaceTests {
    private let old = Data("old tokens".utf8)
    private let new = Data("refreshed tokens".utf8)
    private let ioError: Int32 = -36

    @Test func replacesTheItem() {
        let store = FakeStore()
        store.items["samsung-account"] = old
        #expect(KeychainReplace.replace("samsung-account", with: new, in: store) == .stored)
        #expect(store.items["samsung-account"] == new)
    }

    @Test func storesWhenThereWasNoItem() {
        let store = FakeStore()
        #expect(KeychainReplace.replace("samsung-account", with: new, in: store) == .stored)
        #expect(store.items["samsung-account"] == new)
    }

    /// The case of #108: the old tokens were deleted, the add failed, and nothing was left.
    @Test func putsTheOldDataBackWhenTheAddFails() {
        let store = FakeStore()
        store.items["samsung-account"] = old
        store.addResults = [ioError]
        #expect(KeychainReplace.replace("samsung-account", with: new, in: store) == .notAdded(ioError, restored: true))
        #expect(store.items["samsung-account"] == old)
        #expect(store.adds == [new, old])
    }

    @Test func saysWhenTheOldDataCouldNotGoBack() {
        let store = FakeStore()
        store.items["samsung-account"] = old
        store.addResults = [ioError, ioError]
        #expect(KeychainReplace.replace("samsung-account", with: new, in: store) == .notAdded(ioError, restored: false))
        #expect(store.items["samsung-account"] == nil)
    }

    @Test func nothingToPutBackWithoutAnOldItem() {
        let store = FakeStore()
        store.addResults = [ioError]
        #expect(KeychainReplace.replace("samsung-account", with: new, in: store) == .notAdded(ioError, restored: false))
        #expect(store.adds == [new])
    }

    /// Another build's item: removing it fails, so it stays as it was and nothing is added.
    @Test func leavesTheItemWhenItCannotBeRemoved() {
        let store = FakeStore()
        store.items["samsung-account"] = old
        store.asks = ["samsung-account"]
        store.removeFails = -25244 // errSecInvalidOwnerEdit
        #expect(KeychainReplace.replace("samsung-account", with: new, in: store) == .notRemoved(-25244))
        #expect(store.items["samsung-account"] == old)
        #expect(store.adds.isEmpty)
    }
}
