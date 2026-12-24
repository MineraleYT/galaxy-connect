import Foundation

/// Runs blocking work that cannot be interrupted half way, such as joining a Wi-Fi network.
/// If the caller is cancelled meanwhile, what the work did is undone once it is over.
/// One piece runs at a time: newer work waits for a cancelled one to be undone, so the
/// older one's undo can't take away what the newer one has just done.
@MainActor
public final class UndoableWork {
    private var running = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    /// Waits until earlier work, and its undo, is over.
    public func settled() async {
        while running { await withCheckedContinuation { waiters.append($0) } }
    }

    /// `operation` runs off the main actor; it may check `Task.isCancelled` to stop early.
    /// `undo` is called only after a cancellation, also when `operation` failed: it must check
    /// for itself whether there is anything to undo.
    public func run(_ operation: @escaping @Sendable () throws -> Void, undo: () -> Void) async throws {
        while running { await withCheckedContinuation { waiters.append($0) } }
        try Task.checkCancellation()
        running = true
        defer {
            running = false
            let waiting = waiters
            waiters = []
            waiting.forEach { $0.resume() }
        }
        let work = Task.detached(priority: .userInitiated) { try operation() }
        let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
        if Task.isCancelled {
            undo()
            throw CancellationError()
        }
        try result.get()
    }
}
