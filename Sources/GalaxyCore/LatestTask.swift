import Foundation

/// Runs one piece of work at a time. Starting new work cancels the old one,
/// and only the newest may report back: a cancelled task often still finishes
/// (with `CancellationError`, or with a result it had already got), and must
/// not overwrite the state the newer work has set.
@MainActor
public final class LatestTask {
    private var task: Task<Void, Never>?
    private var generation: UInt64 = 0

    public init() {}

    /// Cancels the current work, if any, and starts `body`. `isCurrent()` stays
    /// true until other work starts or `cancel()` is called; check it before
    /// writing any result.
    public func run(_ body: @escaping @MainActor (_ isCurrent: @escaping @MainActor () -> Bool) async -> Void) {
        task?.cancel()
        generation &+= 1
        let mine = generation
        let isCurrent: @MainActor () -> Bool = { [weak self] in self?.generation == mine }
        task = Task { @MainActor in await body(isCurrent) }
    }

    /// Cancels the current work; it can no longer report back.
    public func cancel() {
        task?.cancel()
        task = nil
        generation &+= 1
    }
}
