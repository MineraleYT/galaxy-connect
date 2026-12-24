import Testing
@testable import GalaxyCore

@Suite struct InboundAdmissionTests {
    @Test func acceptsWhileBelowBothLimits() {
        #expect(InboundAdmission.decide(authenticated: 0, pending: 0, limit: 4) == .accept)
        #expect(InboundAdmission.decide(authenticated: 3, pending: 3, limit: 4) == .accept)
    }

    /// #111: four idle sockets on the advertised listener no longer keep the phone out.
    @Test func idleSocketsDoNotCountTowardTheLimit() {
        #expect(InboundAdmission.decide(authenticated: 0, pending: 4, limit: 4) == .acceptClosingOldestPending)
        #expect(InboundAdmission.decide(authenticated: 2, pending: 10, limit: 3) == .acceptClosingOldestPending)
    }

    @Test func refusesOnceAuthenticatedPeersFillTheLimit() {
        #expect(InboundAdmission.decide(authenticated: 3, pending: 0, limit: 3) == .refuse)
        #expect(InboundAdmission.decide(authenticated: 4, pending: 0, limit: 4) == .refuse)
    }

    @Test func noRoomForHandshakesRefuses() {
        #expect(InboundAdmission.decide(authenticated: 0, pending: 0, limit: 3, pendingLimit: 0) == .refuse)
    }

}
