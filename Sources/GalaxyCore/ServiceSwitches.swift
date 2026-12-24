import Foundation

/// Which of calls and texts the user turned on, kept across launches. Only the user changes it (the switch, signing
/// out, resetting the preferences): quitting, a crash or an error leaves it alone, and the next start turns them on again.
@MainActor
public final class ServiceSwitches {
    private var on: Set<CMCService>
    private let save: (CMCService, Bool) -> Void

    /// Everything is off when `load` finds nothing saved.
    public init(load: (CMCService) -> Bool, save: @escaping (CMCService, Bool) -> Void) {
        on = Set(CMCService.allCases.filter(load))
        self.save = save
    }

    /// Switches that forget: demo mode neither reads nor writes the user's.
    public convenience init() { self.init(load: { _ in false }, save: { _, _ in }) }

    public var isAnyOn: Bool { !on.isEmpty }

    public subscript(service: CMCService) -> Bool {
        get { on.contains(service) }
        set {
            if newValue { on.insert(service) } else { on.remove(service) }
            save(service, newValue)
        }
    }
}

/// Which failures of calls and texts are worth waiting out.
public enum ServiceFailure {
    /// Trying again would give the same answer: the sign-in expired, or Samsung refuses this Mac or this line.
    /// No network, a server in trouble or a locked Keychain pass by themselves.
    public static func isPermanent(_ error: Error) -> Bool {
        switch error {
        case GalaxyError.rejected, SIPRegistrar.RegistrarError.tokenRejected: true
        case let error as SamsungHTTPError: isRefusal(error.status)
        default: false
        }
    }

    /// The same for the first registration with the calls server, where `GalaxyError.rejected` also stands for
    /// a server that does not answer.
    public static func isPermanentRegistration(_ error: Error) -> Bool {
        switch error {
        case SIPRegistrar.RegistrarError.tokenRejected: true
        case SIPRegistrar.RegistrarError.rejected(let code): isRefusal(code) || (600..<700).contains(code)
        default: false
        }
    }

    /// A 4xx, except those that say to try later.
    private static func isRefusal(_ status: Int) -> Bool {
        (400..<500).contains(status) && ![408, 425, 429, 480].contains(status)
    }
}
