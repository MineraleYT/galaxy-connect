import Foundation
import Testing
@testable import GalaxyConnect

/// The new version shows its window only at the first start after an update.
@MainActor @Test func windowIsShownOnceAfterAnUpdate() throws {
    let name = "galaxy-test-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    #expect(!Updater.takeRestarted(from: defaults))
    Updater.markRestarted(in: defaults)
    #expect(Updater.takeRestarted(from: defaults))
    #expect(!Updater.takeRestarted(from: defaults))
}
