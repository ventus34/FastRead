import Foundation

public enum BackgroundWork {
    /// Runs blocking work off the caller's actor while propagating structured task cancellation.
    public static func runCancellable<T: Sendable>(
        priority: TaskPriority = .userInitiated,
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let task = Task.detached(priority: priority) { () throws -> T in
            try Task.checkCancellation()
            return try operation()
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}
