import Foundation
import Testing
@testable import GalaxyCore

/// Waits until `condition` holds or the time is up. It never fails by itself: check the outcome afterwards.
@MainActor func waitFor(_ condition: @MainActor () -> Bool, seconds: Double = 2) async {
    let end = Date().addingTimeInterval(seconds)
    while !condition(), Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
}

/// Waits at least 5 seconds for `condition`, and fails the test if it still doesn't hold.
@MainActor func eventually(_ condition: @MainActor () -> Bool, at location: SourceLocation = #_sourceLocation) async throws {
    for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition(), sourceLocation: location)
}

/// The bytes written as hex digits; spaces and line breaks between them are skipped. Anything else stops the test.
func hex(_ text: String) -> Data {
    let digits = Array(text.filter { !$0.isWhitespace })
    return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...$0 + 1]), radix: 16)! })
}

func profile(local: String, peers: [String], key: Data = Data(repeating: 7, count: 32)) throws -> AccountProfile {
    AccountProfile(
        accountKey: key,
        localAddress: try BluetoothAddress(local),
        peers: try peers.enumerated().map { try .init(address: BluetoothAddress($1), name: "Device \($0)") },
        expiresAt: Int64(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000)
    )
}

extension MemoryStore {
    /// A store with the account `FakeCallServices` knows.
    static func signedIn() -> MemoryStore {
        let store = MemoryStore()
        try! store.save(SamsungCredentials(authServer: "https://eu-auth2.samsungosp.com", masterToken: "MASTER",
                                           userID: "user1", loginID: "me@example.invalid", deviceID: "install-1"))
        return store
    }
}
