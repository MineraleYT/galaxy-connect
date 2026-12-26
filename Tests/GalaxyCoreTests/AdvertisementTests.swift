import Foundation
import Testing
import Crypto
@testable import GalaxyCore

/// Fixtures are synthetic and follow the format documented by galaxy-continuity-mac.
@Suite struct AdvertisementTests {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let fingerprint = Data(0..<32)
    let phone = try! BluetoothAddress("01:02:03:04:05:06")
    let tablet = try! BluetoothAddress("11:22:33:44:55:66")

    /// Extended frame: CoC PSM 128, address hint 04:05.
    func extended() -> Data {
        let table = [UInt8](SHA256.hash(data: fingerprint))
        let rotation = Int(now.timeIntervalSince1970 * 1000) / 43_200_000
        let check = (0..<10).reduce(UInt8(0)) { $0 ^ table[(($1 - rotation) % 32 + 32) % 32] }
        var raw: [UInt8] = [2, 24, check, 0, 0x61] + [UInt8](repeating: 0, count: 8)
            + [0x21, 16, 11, 0x61, 0, 128, 10, 7, 5, 0, 0x34, 1, 4, 5]
        for i in 16..<raw.count { raw[i] ^= table[i % 32] }
        return Data([0x75, 0] + raw)
    }

    let legacy = Data(hex: "7500021861b1701bfdd35f29e6ce34639126554cbe")

    @Test func decodesExtendedFrame() throws {
        let context = try #require(Advertisement.decode(extended(), fingerprint: fingerprint, now: now))
        #expect(context.cocPSM == 128)
        #expect(context.matches(phone))
        #expect(!context.matches(tablet))
    }

    @Test func targetFilter() {
        #expect(Advertisement.decode(extended(), fingerprint: fingerprint, target: phone, now: now) != nil)
        #expect(Advertisement.decode(extended(), fingerprint: fingerprint, target: tablet, now: now) == nil)
    }

    @Test func rejectsOtherAccountsAndTruncation() {
        #expect(Advertisement.decode(extended(), fingerprint: Data(repeating: 0xAA, count: 32), now: now) == nil)
        #expect(Advertisement.decode(extended().prefix(18), fingerprint: fingerprint, now: now) == nil)
        #expect(Advertisement.decode(Data([0x4C, 0x00]) + extended().dropFirst(2), fingerprint: fingerprint, now: now) == nil)
    }

    @Test func acceptsPreviousRotationWindow() {
        let later = now.addingTimeInterval(12 * 3600)
        #expect(Advertisement.decode(extended(), fingerprint: fingerprint, now: later) != nil)
        #expect(Advertisement.decode(extended(), fingerprint: fingerprint, now: later.addingTimeInterval(12 * 3600)) == nil)
    }

    @Test func decodesLegacyBloomFrame() throws {
        let context = try #require(Advertisement.decode(legacy, fingerprint: fingerprint, target: phone, now: now))
        #expect(context.cocPSM == 128)
        #expect(Advertisement.decode(legacy, fingerprint: Data(repeating: 0xFF, count: 32), target: phone, now: now) == nil)
        #expect(Advertisement.decode(legacy, fingerprint: fingerprint, target: tablet, now: now) == nil)
        #expect(Advertisement.decode(legacy.prefix(8), fingerprint: fingerprint, now: now) == nil)
    }

    /// This frame's filter holds the bits of the window of `now` and of the next one, so 24 hours later
    /// only the previous window matches.
    @Test func acceptsLegacyFrameInPreviousRotationWindow() {
        let later = now.addingTimeInterval(24 * 3600)
        #expect(Advertisement.decode(legacy, fingerprint: fingerprint, target: phone, now: later) != nil)
        #expect(Advertisement.decode(legacy, fingerprint: fingerprint, target: phone, now: later.addingTimeInterval(12 * 3600)) == nil)
    }

    /// Asked directly: a changed filter also changes the obfuscation seed, so `decode` would refuse the frame anyway.
    @Test func legacyFilterNeedsEveryAccountBit() {
        let frame = [UInt8](legacy.dropFirst(2))
        let rotation = Int(now.timeIntervalSince1970 * 1000) / 43_200_000
        #expect(Advertisement.legacyAccountMatches(frame, fingerprint: [UInt8](fingerprint), rotation: rotation))
        let needed = (0..<40).filter { bit in
            var changed = frame
            changed[8 - bit / 8] ^= UInt8(1 << (bit % 8))
            return !Advertisement.legacyAccountMatches(changed, fingerprint: [UInt8](fingerprint), rotation: rotation)
        }
        #expect(needed == [5, 7, 12, 14, 15, 18, 30, 33])
    }

    @Test func decodesConcatenatedFrames() throws {
        let joined = legacy + extended().dropFirst(2)
        let context = try #require(Advertisement.decode(joined, fingerprint: fingerprint, target: phone, now: now))
        #expect(context.cocPSM == 128)
    }
}
