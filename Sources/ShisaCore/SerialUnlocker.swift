import Foundation
import Synchronization

/// Lets one `unlock` run at a time, in arrival order, so only one prompt is ever on screen.
/// A waiting call whose task is cancelled gives up with `.cancelled`.
public final class SerialUnlocker: QueuingUnlocker {
    struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }

    struct State {
        var busy = false
        var waiters: [Waiter] = []
    }

    private let base: any Unlocker
    private let state = Mutex(State())

    private let isScreenLocked: @Sendable () -> Bool

    public var screenLocked: Bool { isScreenLocked() || base.screenLocked }

    public init(_ base: any Unlocker, isScreenLocked: @escaping @Sendable () -> Bool = { false }) {
        self.isScreenLocked = isScreenLocked
        self.base = base
    }

    public func unlock(_ request: ApprovalRequest) async -> UnlockOutcome {
        await unlock(request) {}
    }

    public func unlock(_ request: ApprovalRequest, onStart: @Sendable () -> Void) async -> UnlockOutcome {
        guard !screenLocked else { return .refused(.screenLocked) }
        guard await acquire() else { return .refused(.cancelled) }
        defer { release() }
        guard !Task.isCancelled else { return .refused(.cancelled) }
        guard !screenLocked else { return .refused(.screenLocked) }
        if let queuing = base as? any QueuingUnlocker {
            return await queuing.unlock(request, onStart: onStart)
        }
        onStart()
        guard !Task.isCancelled else { return .refused(.cancelled) }
        return await base.unlock(request)
    }

    private func acquire() async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate = state.withLock { state -> Bool? in
                    if Task.isCancelled { return false }
                    if !state.busy {
                        state.busy = true
                        return true
                    }
                    state.waiters.append(Waiter(id: id, continuation: continuation))
                    return nil
                }
                if let immediate { continuation.resume(returning: immediate) }
            }
        } onCancel: {
            let waiter = state.withLock { state -> Waiter? in
                guard let position = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return state.waiters.remove(at: position)
            }
            waiter?.continuation.resume(returning: false)
        }
    }

    private func release() {
        let next = state.withLock { state -> Waiter? in
            if state.waiters.isEmpty {
                state.busy = false
                return nil
            }
            return state.waiters.removeFirst()
        }
        next?.continuation.resume(returning: true)
    }
}

/// An `Unlocker` that can keep a request waiting before its prompt shows, and says when the prompt starts.
public protocol QueuingUnlocker: Unlocker {
    func unlock(_ request: ApprovalRequest, onStart: @Sendable () -> Void) async -> UnlockOutcome
}

/// Asks an `Unlocker` with a time limit that starts when the prompt shows, so time in the queue of a `QueuingUnlocker`
/// behind other prompts does not count. Gives `.refused(.timedOut)` when the limit passes.
public enum TimedUnlock {
    @TaskLocal private static var activeCountdown: PromptCountdown?

    package static var countdown: PromptCountdown? { activeCountdown }

    public static func run(_ unlocker: any Unlocker, _ request: ApprovalRequest, timeout: TimeInterval,
                           poll: Duration = .milliseconds(100), onStart: @escaping @Sendable () -> Void = {}) async -> UnlockOutcome {
        await run(unlocker, request, timeout: timeout, queueTimeout: nil, poll: poll, onStart: onStart)
    }

    static func run(_ unlocker: any Unlocker, _ request: ApprovalRequest, timeout: TimeInterval,
                    queueTimeout: TimeInterval?, poll: Duration = .milliseconds(100),
                    onStart: @escaping @Sendable () -> Void) async -> UnlockOutcome {
        let start = PromptCountdown(timeout: timeout)
        let queued = ContinuousClock.now
        let begin: @Sendable () -> Void = {
            start.mark()
            onStart()
        }
        return await withTaskGroup(of: UnlockOutcome?.self) { group in
            group.addTask {
                let outcome: UnlockOutcome = await $activeCountdown.withValue(start) {
                    if let queuing = unlocker as? any QueuingUnlocker {
                        return await queuing.unlock(request, onStart: begin)
                    }
                    guard !Task.isCancelled else { return .refused(.cancelled) }
                    begin()
                    guard !Task.isCancelled else { return .refused(.cancelled) }
                    return await unlocker.unlock(request)
                }
                if let started = start.time, ContinuousClock.now - started >= .seconds(timeout) { return nil }
                return outcome
            }
            group.addTask {
                while !Task.isCancelled {
                    let now = ContinuousClock.now
                    if let started = start.time {
                        try? await Task.sleep(until: started + .seconds(timeout), clock: .continuous)
                        return nil
                    } else if let queueTimeout, now - queued >= .seconds(queueTimeout) {
                        return nil
                    }
                    try? await Task.sleep(for: poll)
                }
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? .refused(.timedOut)
        }
    }
}

package final class PromptCountdown: Sendable {
    package let timeout: TimeInterval

    package init(timeout: TimeInterval) {
        self.timeout = timeout
    }

    package func remaining(at now: ContinuousClock.Instant = .now) -> TimeInterval {
        guard let time else { return timeout }
        let elapsed = (now - time) / .seconds(1)
        return min(timeout, max(0, timeout - elapsed))
    }

    private let started = Mutex<ContinuousClock.Instant?>(nil)

    var time: ContinuousClock.Instant? { started.withLock { $0 } }

    package func mark() {
        started.withLock { $0 = ContinuousClock.now }
    }
}
