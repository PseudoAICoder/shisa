import Dispatch

/// Runs the calls of `ShisaClient`, which block until the daemon answers, away from the main actor. A call can wait for
/// a Touch ID prompt for a minute, so it gets a thread of a Dispatch queue and not one of the Swift concurrency pool.
public enum OffMain {
    public static func run<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result(catching: work)) }
        }
    }

    public static func value<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }
}
