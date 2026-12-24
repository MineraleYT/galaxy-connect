import Foundation

/// Decides whether a listener takes a new inbound socket from the LAN.
///
/// Anyone on the network can open a socket to our listeners, so only peers that completed the
/// account handshake count toward a listener's limit. Sockets still in the handshake have a cap
/// of their own; when it is reached the oldest of them makes room, so idle sockets can't keep
/// the device's real connection out. A handshake that takes longer than `handshakeTimeout` is
/// closed anyway.
public enum InboundAdmission {
    /// How long a peer has to connect and complete the handshake. Galaxy devices finish in well
    /// under a second on a LAN.
    public static let handshakeTimeout: TimeInterval = 10
    /// Inbound sockets allowed in the handshake at once, per listener group.
    public static let pendingLimit = 4

    public enum Decision: Equatable, Sendable {
        case accept
        /// Accept, after closing the inbound socket that has been in the handshake the longest.
        case acceptClosingOldestPending
        case refuse
    }

    public static func decide(authenticated: Int, pending: Int, limit: Int, pendingLimit: Int = pendingLimit) -> Decision {
        guard authenticated < limit else { return .refuse }
        guard pendingLimit > 0 else { return .refuse }
        return pending < pendingLimit ? .accept : .acceptClosingOldestPending
    }
}
