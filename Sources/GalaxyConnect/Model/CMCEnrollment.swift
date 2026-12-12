import Foundation
import GalaxyCore

/// This Mac's one device on the phone line, shared by calls and texts. Like a Galaxy Tab, the phone lists
/// it once, with a switch for each. Turning a feature on adds its service to the device (enrolling it the
/// first time); turning it off takes the service away, and the last one off removes the device.
/// Changes run one at a time, in order, so two features never change the enrollment at once.
@MainActor
final class CMCEnrollment {
    private let account: SamsungAccount
    /// Records the enrolled device until it is removed, so a later run can remove it after a crash.
    private let journal: FileCallingJournal
    /// What this run enrolled the device for.
    private(set) var services: Set<CMCService> = []
    /// The context of the last enrollment or update; its tokens let the device be removed even after
    /// the Keychain is cleared (sign out).
    private var context: CallingAccountContext?
    private var tail: Task<Void, Never>?

    init(account: SamsungAccount) {
        self.account = account
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        journal = FileCallingJournal(url: support.appendingPathComponent("Galaxy Connect/cmc-pending-cleanup.json"))
    }

    /// An enrollment from an earlier run is still recorded, and nothing is on now.
    var hasLeftover: Bool { services.isEmpty && (try? journal.load()) != nil }

    /// Runs `body` after every change queued before it.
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
    func enable(_ service: CMCService, status: @escaping SamsungAccount.Status) async throws -> CallingAccountContext {
        try await serialized { [self] in
            let wanted = services.union([service])
            // The first enrollment of a run replaces one an earlier run left behind.
            let enrolled = try await account.enrollDevice(for: wanted, journal: journal, replacingLeftover: context == nil,
                                                          status: status)
            context = enrolled
            services = wanted
            return enrolled
        }
    }

    /// Takes `service` away. The device stays for the others; with none left it is removed.
    /// Throws if Samsung did not confirm: a removal is then retried at the next start (journal).
    func disable(_ service: CMCService, status: @escaping SamsungAccount.Status = { _ in }) async throws {
        try await serialized { [self] in
            guard services.contains(service), let context else { return }
            let remaining = services.subtracting([service])
            services = remaining
            if remaining.isEmpty {
                self.context = nil
                try await account.releaseCallingLease(context, journal: journal)
            } else {
                self.context = try await account.enrollDevice(for: remaining, journal: journal, replacingLeftover: false,
                                                              status: status)
            }
        }
    }

    /// Removes an enrollment an earlier run left behind. Does nothing while a feature is on.
    /// Returns whether something was removed.
    func recoverLeftover() async throws -> Bool {
        try await serialized { [self] in
            guard services.isEmpty else { return false }
            return try await account.recoverCallingLease(journal: journal)
        }
    }
}
