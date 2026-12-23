import Foundation
import Testing
@testable import GalaxyCore

/// When the Mac may connect again to a phone it hears.
@Suite struct ConnectBackoffTests {
    private let start = ContinuousClock.now
    private func at(_ seconds: Double) -> ContinuousClock.Instant { start + .seconds(seconds) }

    @Test func firstConnectIsImmediate() {
        #expect(ConnectBackoff().allows(psm: 0xa0, now: start))
    }

    @Test func aLinkThatWorkedIsTakenUpAgainAlmostAtOnce() {
        var backoff = ConnectBackoff()
        backoff.started(psm: 0xa0)
        backoff.ended(now: at(0)) // an earlier failure
        backoff.authenticated(now: at(10))
        backoff.ended(now: at(41))
        // Its own channel may be a leftover advertisement; a new one can't be.
        #expect(!backoff.allows(psm: 0xa0, now: at(41.1)))
        #expect(backoff.allows(psm: 0xa0, now: at(42)))
        #expect(backoff.allows(psm: 0xa3, now: at(41)))
        // The count of failures starts over too.
        backoff.ended(now: at(50))
        #expect(!backoff.allows(psm: 0xa0, now: at(50.9)))
        #expect(backoff.allows(psm: 0xa0, now: at(51)))
    }

    /// Bluetooth turned off and on again and again on the phone: short links, a new PSM each time.
    @Test func aNewPSMIsNotHeldBackForShortLinksOnTheOldOne() {
        var backoff = ConnectBackoff()
        for n in 0..<5 {
            backoff.started(psm: 0xa3)
            backoff.authenticated(now: at(Double(n) * 100 - 5))
            backoff.ended(now: at(Double(n) * 100))
        }
        #expect(!backoff.allows(psm: 0xa3, now: at(429)))
        #expect(backoff.allows(psm: 0xa6, now: at(401)))
    }

    @Test func aLinkThatDropsRightAwayCountsAsAFailure() {
        var backoff = ConnectBackoff()
        backoff.started(psm: 0xa0)
        for (n, wait) in [1.0, 2, 5, 10, 30, 30].enumerated() {
            let end = Double(n) * 100
            backoff.authenticated(now: at(end - 2))
            backoff.ended(now: at(end))
            #expect(!backoff.allows(psm: 0xa0, now: at(end + wait - 0.1)))
            #expect(backoff.allows(psm: 0xa0, now: at(end + wait)))
        }
    }

    @Test func aRefusedPSMWaitsAndANewOneDoesNot() {
        var backoff = ConnectBackoff()
        backoff.started(psm: 0x9b)
        backoff.refused()
        backoff.ended(now: at(0))
        #expect(!backoff.allows(psm: 0x9b, now: at(4.9)))
        #expect(backoff.allows(psm: 0x9b, now: at(5)))
        #expect(!backoff.allows(psm: 0x9d, now: at(0.9)))
        #expect(backoff.allows(psm: 0x9d, now: at(1)))
    }

    /// The phone is always audible and never lets us in; each attempt takes 2 s.
    private func attempts(in seconds: Double, refusing: Bool, psm: (Int) -> UInt16) -> Int {
        var backoff = ConnectBackoff(), now = 0.0, count = 0
        while now < seconds {
            let next = psm(count)
            guard backoff.allows(psm: next, now: at(now)) else { now += 0.1; continue }
            count += 1
            backoff.started(psm: next)
            now += 2
            if refusing { backoff.refused() }
            backoff.ended(now: at(now))
        }
        return count
    }

    /// The fixed 5 s wait made 86 attempts in 10 minutes.
    @Test func aPhoneThatKeepsFailingIsAskedLessThanBefore() {
        #expect(attempts(in: 600, refusing: false) { _ in 0xa0 } <= 24)
        #expect(attempts(in: 600, refusing: true) { _ in 0xa0 } <= 24)
        // A made-up PSM in every advertisement still can't remove the pause.
        #expect(attempts(in: 600, refusing: true) { UInt16(0x80 + $0) } <= 200)
    }

    /// A tablet just back changes its address: an attempt gives up early, the one after it is patient.
    @Test func givesUpEarlyUnlessTheLastAttemptWentUnanswered() {
        var backoff = ConnectBackoff()
        #expect(backoff.connectTimeout == .seconds(4))
        backoff.started(psm: 0x91)
        backoff.ended(now: at(4))
        #expect(backoff.connectTimeout == nil)
        #expect(backoff.allows(psm: 0x91, now: at(5)))
        // The device answered: even after a short link it may be back with another address.
        backoff.authenticated(now: at(6))
        backoff.ended(now: at(16))
        #expect(backoff.connectTimeout == .seconds(4))
        // So did a refusal: the channel was old, the address was not.
        backoff.refused()
        backoff.ended(now: at(30))
        #expect(backoff.connectTimeout == .seconds(4))
    }
}
