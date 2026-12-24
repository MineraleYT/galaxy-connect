import Foundation
import Testing
@testable import GalaxyCore

/// The account key expires while the app stays open.
@Suite struct KeyRenewalTests {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private func expiry(in seconds: Int64) -> Int64 { (1_000_000 + seconds) * 1000 }

    @Test func asksRightAfterTheKeyExpires() {
        #expect(KeyRenewal.wait(expiresAt: expiry(in: 3_600), now: now, failures: 0) == 3_605)
        // Expired while the Mac slept, or before the app was opened.
        #expect(KeyRenewal.wait(expiresAt: expiry(in: -60), now: now, failures: 0) == 0)
    }

    @Test func retriesSoonThenLessOften() {
        let waits = (1...8).map { KeyRenewal.wait(expiresAt: expiry(in: -60), now: now, failures: $0) }
        #expect(waits == [5, 15, 30, 60, 300, 900, 900, 900])
    }

    @Test func onlyAKeyChangeKeepsTheLinks() throws {
        let mac = try BluetoothAddress("02:00:00:00:00:01"), phone = try BluetoothAddress("02:00:00:00:00:02")
        let old = AccountProfile(accountKey: Data(repeating: 1, count: 32), localAddress: mac,
                                 peers: [.init(address: phone, name: "Galaxy")], expiresAt: expiry(in: 0))
        var new = old
        new.accountKey = Data(repeating: 2, count: 32)
        new.expiresAt = expiry(in: 3_600)
        new.revision += 1
        #expect(new.sameDevices(as: old))
        new.peers = []
        #expect(!new.sameDevices(as: old))
    }
}
