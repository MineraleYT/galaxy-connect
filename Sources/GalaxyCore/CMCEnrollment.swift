import Foundation

/// This Mac's one device on the phone line, shared by calls and texts. Like a Galaxy Tab, the phone lists
/// it once, with a switch for each. Turning a feature on adds its service to the device (enrolling it the
/// first time); turning it off takes the service away, and the last one off removes the device.
/// Changes run one at a time, in order, so two features never change the enrollment at once.
@MainActor
public final class CMCEnrollment {
    /// Waits before each new try after Samsung did not confirm a change. Then the next change, or the next
    /// start of the app, sets it right.
    public nonisolated static let retries: [Duration] = [.seconds(30), .seconds(60), .seconds(120), .seconds(300), .seconds(600)]

    private let account: SamsungAccount
    /// Records the enrolled device until it is removed, so a later run can remove it after a crash.
    private let journal: CallingJournal
    private let retries: [Duration]
    private let log: (String) -> Void
    /// The features that are on.
    public private(set) var services: Set<CMCService> = []
    /// What Samsung last confirmed the device for. Nil when a change failed and it can't be known.
    private var confirmed: Set<CMCService>? = []
    /// The context of the last enrollment or update; its tokens let the device be removed even after
    /// the Keychain is cleared (sign out).
    private var context: CallingAccountContext?
    private var tail: Task<Void, Never>?
    private var retry: Task<Void, Never>?

    /// `log` gets the outcome of what runs in the background (no private data).
    public init(account: SamsungAccount, journal: CallingJournal, retries: [Duration] = CMCEnrollment.retries,
                log: @escaping (String) -> Void = { _ in }) {
        self.account = account
        self.journal = journal
        self.retries = retries
        self.log = log
    }

    /// An enrollment from an earlier run is still recorded, and nothing is on now.
    public var hasLeftover: Bool { services.isEmpty && (try? journal.load()) != nil }

    /// Samsung has exactly the services that are on, as far as this Mac knows.
    private var isSettled: Bool { services.isEmpty ? !hasLeftover : confirmed == services }

    /// Runs `body` after every change queued before it. Not cancelled with the caller: a change
    /// that was sent must be recorded.
    private func serialized<T: Sendable>(_ body: @escaping @MainActor () async throws -> T) async throws -> T {
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            return try await body()
        }
        tail = Task { _ = await task.result }
        return try await task.value
    }

    /// Adds `service` to the device and returns the context it was enrolled with.
    public func enable(_ service: CMCService, status: @escaping SamsungAccount.Status = { _ in }) async throws -> CallingAccountContext {
        try await serialized { [self] in
            let wanted = services.union([service])
            let enrolled = try await declare(wanted, status: status)
            services = wanted
            return enrolled
        }
    }

    /// Takes `service` away. The device stays for the others; with none left it is removed.
    /// Throws if Samsung did not confirm: it is then tried again in the background, and at the next start.
    public func disable(_ service: CMCService, status: @escaping SamsungAccount.Status = { _ in }) async throws {
        try await serialized { [self] in
            guard services.contains(service), let context else { return }
            services.remove(service)
            guard services.isEmpty else {
                _ = try await declare(services, status: status)
                return
            }
            self.context = nil
            confirmed = nil
            do {
                try await account.releaseCallingLease(context, journal: journal)
                confirmed = []
            } catch {
                retryLater()
                throw error
            }
        }
    }

    /// Enrolls the device for exactly `wanted`, or updates it.
    private func declare(_ wanted: Set<CMCService>, status: @escaping SamsungAccount.Status) async throws -> CallingAccountContext {
        confirmed = nil
        do {
            // The first enrollment of a run replaces one an earlier run left behind.
            let enrolled = try await account.enrollDevice(for: wanted, journal: journal, replacingLeftover: context == nil,
                                                          onlyFor: context?.userID, status: status)
            context = enrolled
            confirmed = wanted
            return enrolled
        } catch {
            retryLater()
            throw error
        }
    }

    /// A newer context (a new token) for the enrolled device, so that turning a feature off days later
    /// does not start from an expired one.
    public func adopt(_ fresh: CallingAccountContext) {
        guard let context, context.deviceID == fresh.deviceID else { return }
        self.context = fresh
    }

    /// Removes an enrollment an earlier run left behind. Does nothing while a feature is on.
    /// Returns whether something was removed.
    public func recoverLeftover() async throws -> Bool {
        try await serialized { [self] in
            guard services.isEmpty else { return false }
            return try await account.recoverCallingLease(journal: journal)
        }
    }

    /// Same, in the background and with new tries: for the start of the app, often before the network is up.
    public func recoverLeftoverInBackground() {
        guard hasLeftover else { return }
        retryLater(startingNow: true)
    }

    private func retryLater(startingNow: Bool = false) {
        retry?.cancel()
        let pauses = (startingNow ? [.zero] : []) + retries
        retry = Task { [weak self] in
            for pause in pauses {
                try? await Task.sleep(for: pause)
                guard !Task.isCancelled, let self else { return }
                if await self.settle() { return }
            }
        }
    }

    /// Brings Samsung's side to the services that are on. Returns whether nothing is left to do.
    private func settle() async -> Bool {
        do {
            try await serialized { [self] in
                guard !isSettled else { return }
                if services.isEmpty {
                    _ = try await account.recoverCallingLease(journal: journal)
                    confirmed = []
                } else {
                    let wanted = services
                    context = try await account.enrollDevice(for: wanted, journal: journal, replacingLeftover: false,
                                                             onlyFor: context?.userID)
                    confirmed = wanted
                }
                log("Device on the line set right after an earlier failure")
            }
            return true
        } catch {
            log("Setting the device on the line right failed: \(LoggableError.describe(error))")
            return false
        }
    }
}
