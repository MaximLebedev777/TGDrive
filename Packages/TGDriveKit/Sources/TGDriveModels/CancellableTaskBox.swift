import Foundation

/// Thread-safe, `Sendable` box holding a `Task` handle so `@MainActor` classes can safely
/// cancel background tasks inside Swift 6 `nonisolated deinit` without actor-isolation errors.
public final class CancellableTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    public init() {}

    public func replace(with newTask: Task<Void, Never>?) {
        lock.lock()
        let previous = task
        task = newTask
        lock.unlock()
        previous?.cancel()
    }

    public func cancel() {
        replace(with: nil)
    }
}
