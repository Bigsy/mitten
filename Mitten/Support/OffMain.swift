import Foundation

/// Runs `operation` in a detached, user-initiated task and waits for its value. Cancelling the waiting task
/// cancels the detached one, which stops at its next cancellation check.
func offMain<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
    let work = Task.detached(priority: .userInitiated, operation: operation)
    return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
}

/// `offMain` for work that can't fail.
func offMain<T: Sendable>(_ operation: @escaping @Sendable () -> T) async -> T {
    let work = Task.detached(priority: .userInitiated, operation: operation)
    return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
}

/// `offMain`, with the outcome as a Result rather than a throw.
func offMainResult<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async -> Result<T, any Error> {
    let work = Task.detached(priority: .userInitiated, operation: operation)
    return await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
}
