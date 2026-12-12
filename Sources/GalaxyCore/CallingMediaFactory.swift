#if canImport(Darwin)
import Foundation

/// The audio of one call, as the app drives it.
public protocol CallMediaControl: AnyObject {
    func start() throws
    func stop(closeSocket: Bool)
    /// Applies a renegotiated plan to the running audio, keeping the SRTP context while the keys are the same.
    func update(_ plan: CallMediaPlan) throws
    func setMuted(_ value: Bool)
    func setSendEnabled(_ value: Bool)
    /// Hold or resume: the direction our answer to a re-INVITE gave. Sending and receiving both follow it.
    func setDirection(_ direction: String)
    func sendDTMF(_ digit: Character)
}

public enum CallMedia {
    /// False when this copy was built without the call audio libraries (scripts/build-calling-libs.py).
    public static var isAvailable: Bool {
        #if canImport(CallingMediaC)
        return true
        #else
        return false
        #endif
    }

    public static func session(plan: CallMediaPlan, socket: UDPSocket, audio: CallAudioIO, queue: DispatchQueue) throws -> CallMediaControl {
        #if canImport(CallingMediaC)
        return try CallMediaSession(plan: plan, socket: socket, audio: audio, queue: queue)
        #else
        throw GalaxyError.rejected("Questa copia dell'app è stata compilata senza l'audio delle chiamate.")
        #endif
    }
}

#if canImport(CallingMediaC)
extension CallMediaSession: CallMediaControl {}
#endif
#endif
