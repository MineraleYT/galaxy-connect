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

    @Test func closesOnlyTheOldestHandshakeToMakeRoom() {
        let handshakes = [Socket(1, authenticated: true)] + (2...5).map { Socket($0) }
        #expect(admit(limit: 2, among: handshakes) == (true, closed: [2]))
        #expect(admit(limit: 2, among: Array(handshakes.dropLast())) == (true, closed: []))
    }

    @Test func refusingClosesNothing() {
        let sockets = (1...4).map { Socket($0) } + (5...6).map { Socket($0, authenticated: true) }
        #expect(admit(limit: 2, among: sockets) == (false, closed: []))
    }

    /// A link the Mac opened takes no handshake place, but fills the limit once authenticated.
    @Test func outboundSocketsCountOnlyOnceAuthenticated() {
        let connecting = (1...4).map { Socket($0, inbound: false) }
        #expect(admit(limit: 1, among: connecting + (5...7).map { Socket($0) }) == (true, closed: []))
        #expect(admit(limit: 1, among: connecting + (5...8).map { Socket($0) }) == (true, closed: [5]))
        #expect(admit(limit: 1, among: [Socket(1, authenticated: true, inbound: false)]) == (false, closed: []))
    }

    private struct Socket {
        let id: Int, authenticated: Bool, inbound: Bool
        init(_ id: Int, authenticated: Bool = false, inbound: Bool = true) {
            (self.id, self.authenticated, self.inbound) = (id, authenticated, inbound)
        }
    }

    private func admit(limit: Int, among sockets: [Socket]) -> (Bool, closed: [Int]) {
        var closed: [Int] = []
        let admitted = InboundAdmission.admit(limit: limit, among: sockets, isInbound: \.inbound, isAuthenticated: \.authenticated) {
            closed.append($0.id)
        }
        return (admitted, closed)
    }
}
