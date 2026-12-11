import Foundation

/// Waits for an answer that arrives later through a callback, such as a system
/// permission prompt. At most one wait is held: a newer wait ends the older one
/// with `CancellationError`, and so does cancelling the waiting task, so no
/// continuation is ever left without a resume.
@MainActor
public final class PendingAnswer {
    private var pending: (id: UInt64, continuation: CheckedContinuation<Void, Error>)?
    private var lastID: UInt64 = 0

    public init() {}

    public var isWaiting: Bool { pending != nil }

    /// Registers the wait, then calls `ask` (e.g. to show the prompt), and
    /// returns once `answer(_:)` is called.
    public func wait(ask: () -> Void) async throws {
        lastID &+= 1
        let id = lastID
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                finish(pending?.id, with: .failure(CancellationError()))
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pending = (id, continuation)
                ask()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(id, with: .failure(CancellationError())) }
        }
    }

    /// Ends the current wait, if any, with `result`.
    public func answer(_ result: Result<Void, Error>) {
        finish(pending?.id, with: result)
    }

    private func finish(_ id: UInt64?, with result: Result<Void, Error>) {
        guard let id, let current = pending, current.id == id else { return }
        pending = nil
        current.continuation.resume(with: result)
    }
}
