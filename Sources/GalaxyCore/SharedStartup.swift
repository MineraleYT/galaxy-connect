import Foundation

/// Runs an async startup (such as opening a listener) once and hands its result to every
/// caller, including the ones that arrive while it is still running.
///
/// A startup that fails is forgotten, so the next caller tries again. `reset()` forgets one
/// that succeeded (the resource it made has gone away); a startup still running when `reset()`
/// is called finishes for the callers already waiting on it but is not reused.
@MainActor
public final class SharedStartup<Value: Sendable> {
    private var task: Task<Value, Error>?
    private var generation = 0

    public init() {}

    public func value(_ start: @escaping @MainActor @Sendable () async throws -> Value) async throws -> Value {
        if let task { return try await task.value }
        generation += 1
        let current = generation
        let task = Task { try await start() }
        self.task = task
        do {
            return try await task.value
        } catch {
            if generation == current { self.task = nil }
            throw error
        }
    }

    public func reset() {
        generation += 1
        task = nil
    }
}
