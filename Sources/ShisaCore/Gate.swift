import Darwin
import Dispatch
import Foundation
import Synchronization

/// The gate's timing, taken from `Config` at start and on reload.
public struct GateSettings: Equatable, Sendable {
    public var mode: GateMode
    public var hold: TimeInterval
    public var window: TimeInterval
    public private(set) var maxApproveSeconds = Config().maxApproveSeconds
    public var queueWait: TimeInterval

    public init(mode: GateMode, hold: TimeInterval, window: TimeInterval, queueWait: TimeInterval = TimeInterval(Config().openQueueSeconds)) {
        self.mode = mode
        self.hold = hold
        self.window = window
        self.queueWait = queueWait
    }

    public init(config: Config) {
        self.init(mode: config.gateMode, hold: TimeInterval(config.holdSeconds), window: TimeInterval(config.windowSeconds),
                  queueWait: TimeInterval(config.openQueueSeconds))
        maxApproveSeconds = min(Config.maxCapSeconds, max(1, config.maxApproveSeconds))
    }

    var defaultAccessSeconds: Int {
        Int(min(TimeInterval(maxApproveSeconds), max(1, window.rounded(.up))))
    }
}

public enum GateRefusal: Equatable, Sendable {
    case foreignUID
    case coolOff
    case denied
    case timedOut
    case failed
    case awaitingApproval
    case shuttingDown
}

public enum GateDecision: Equatable, Sendable {
    case granted
    case refused(GateRefusal)
}

/// The gate of spec 4.7: decides an `open` of a protected file, raising at most one prompt at a time. One prompt also
/// unlocks the companions of the file (the active files of its marked groups), read when the prompt starts.
/// `open` blocks its calling thread (one that serves a module request) in `hold` mode but never holds a lock while waiting,
/// so other callbacks keep answering.
public final class Gate: Sendable {
    enum Authorization {
        case granted(UUID)
        case refused(GateRefusal)
    }

    enum PromptResult: Sendable {
        case approved(UUID)
        case denied
        case timedOut
        case failed
        case shutDown
    }

    final class Waiter: Sendable {
        struct Status {
            var started = false
            var result: PromptResult?
        }

        let canPrompt: @Sendable () -> Bool
        let deadline: DispatchTime
        let semaphore = DispatchSemaphore(value: 0)
        let status = Mutex(Status())

        init(deadline: DispatchTime, canPrompt: @escaping @Sendable () -> Bool) {
            self.canPrompt = canPrompt
            self.deadline = deadline
        }

        func update(_ change: (inout Status) -> Void) {
            status.withLock { change(&$0) }
            semaphore.signal()
        }
    }

    struct Pending: Sendable {
        let id = UUID()
        let epoch: GrantTable.ApprovalEpoch
        let file: FileRef
        let companions: @Sendable () -> Companions
        private final class Demand: Sendable {
            let waiters = Mutex<[Waiter]>([])
            let retry = Mutex(false)
        }

        private let demand = Demand()
        var waiters: [Waiter] {
            get { demand.waiters.withLock { $0 } }
            nonmutating set { demand.waiters.withLock { $0 = newValue } }
        }
        var retry: Bool {
            get { demand.retry.withLock { $0 } }
            nonmutating set { demand.retry.withLock { $0 = newValue } }
        }
        var hasDemand: Bool { retry || waiters.contains { $0.canPrompt() } }
        var started = false
    }

    struct State {
        var settings: GateSettings
        var pending: [String: Pending] = [:]
        var queue: [String] = []
        var active: String?
        var activeTask: Task<Void, Never>?
        var shuttingDown = false
    }

    private let grants: GrantTable
    private let unlocker: any Unlocker
    private let audit: AuditLog?
    private let ownerUID: uid_t
    private let events: (any EventReporter)?
    private let clock: any TimeSource
    private let loadDocument: @Sendable (String) throws -> StoreDocument
    private let state: Mutex<State>

    public init(
        grants: GrantTable,
        unlocker: any Unlocker,
        audit: AuditLog?,
        ownerUID: uid_t,
        settings: GateSettings,
        events: (any EventReporter)? = nil,
        clock: any TimeSource = SystemTimeSource(),
        loadDocument: @escaping @Sendable (String) throws -> StoreDocument
    ) {
        self.grants = grants
        self.unlocker = unlocker
        self.audit = audit
        self.ownerUID = ownerUID
        self.events = events
        self.clock = clock
        self.loadDocument = loadDocument
        self.state = Mutex(State(settings: settings))
    }

    var screenLocked: Bool { unlocker.screenLocked }

    public var settings: GateSettings {
        state.withLock { $0.settings }
    }

    public func updateSettings(_ settings: GateSettings) {
        state.withLock { $0.settings = settings }
    }

    var queuedFileIDs: [String] {
        state.withLock { $0.queue }
    }

    /// Decides an `open` of `file` by `callerUID`. Blocks in `hold` mode until the file's prompt is answered,
    /// times out, or `queueWait` seconds pass before the prompt starts. `companions` is read when the
    /// prompt starts: the files that the same approval unlocks with `file`.
    public func open(_ file: FileRef, callerUID: uid_t, companions: @escaping @Sendable () -> Companions = { .none }) -> GateDecision {
        switch authorize(file, callerUID: callerUID, epoch: grants.approvalEpoch, companions: companions) {
        case .granted: .granted
        case .refused(let reason): .refused(reason)
        }
    }

    func authorize(_ file: FileRef, callerUID: uid_t, epoch: GrantTable.ApprovalEpoch,
                   canPrompt: @escaping @Sendable () -> Bool = { true },
                   companions: @escaping @Sendable () -> Companions) -> Authorization {
        guard callerUID == ownerUID else {
            audit?.record(.foreignUIDReject, file: file.path, ["uid": .number(Double(callerUID))])
            return .refused(.foreignUID)
        }
        if state.withLock({ $0.shuttingDown }) {
            return .refused(.shuttingDown)
        }
        let grant = grants.liveEntry(file.id)
        if grant?.endOnLock != false && unlocker.screenLocked {
            audit?.record(.denied, file: file.path, ["result": .string("screen_lock")])
            return .refused(.denied)
        }
        if let grant {
            audit?.record(.openServed, file: file.path)
            return .granted(grant.generation)
        }
        if grants.inCoolOff(file.id) {
            audit?.record(.cooloffReject, file: file.path)
            return .refused(.coolOff)
        }
        let arrival = DispatchTime.now()
        let enqueued = state.withLock { state -> (waiter: Waiter?, refused: Bool) in
            guard !state.shuttingDown else { return (nil, true) }
            guard canPrompt() else { return (nil, true) }
            if state.pending[file.id]?.hasDemand == false { cancelAbandoned(file.id, in: &state) }
            if state.pending[file.id] == nil {
                state.pending[file.id] = Pending(epoch: epoch, file: file, companions: companions)
                state.queue.append(file.id)
            }
            var waiter: Waiter?
            if state.settings.mode == .hold {
                let created = Waiter(deadline: arrival + state.settings.queueWait, canPrompt: canPrompt)
                if state.pending[file.id]?.started == true {
                    created.update { $0.started = true }
                }
                state.pending[file.id]?.waiters.append(created)
                waiter = created
            } else {
                state.pending[file.id]?.retry = true
            }
            startNextIfIdle(&state)
            return (waiter, false)
        }
        if enqueued.refused { return .refused(.shuttingDown) }
        guard let waiter = enqueued.waiter else { return .refused(.awaitingApproval) }
        return wait(waiter, for: file)
    }

    func cancelAbandonedOpens() {
        state.withLock { state in
            for id in state.pending.keys { cancelAbandoned(id, in: &state) }
        }
    }

    private func cancelAbandoned(_ id: String, in state: inout State) {
        guard let pending = state.pending[id] else { return }
        pending.waiters.removeAll { waiter in
            guard !waiter.canPrompt() else { return false }
            waiter.update { $0.result = .denied }
            return true
        }
        if pending.waiters.isEmpty && !pending.retry {
            state.pending[id] = nil
            state.queue.removeAll { $0 == id }
            if state.active == id { state.activeTask?.cancel() }
        }
    }

    /// Wakes every waiting `open` with a refusal, cancels the prompt on screen and drops queued prompts.
    @discardableResult
    public func shutdown() -> [EndedGrant] {
        let waiters = state.withLock { state -> [Waiter] in
            grants.stopApprovals()
            state.shuttingDown = true
            state.activeTask?.cancel()
            let waiters = state.pending.values.flatMap(\.waiters)
            state.queue = []
            state.pending = [:]
            return waiters
        }
        for waiter in waiters {
            waiter.update { $0.result = .shutDown }
        }
        return grants.endAll(reason: .daemonStop)
    }

    private func wait(_ waiter: Waiter, for file: FileRef) -> Authorization {
        while true {
            let status = waiter.status.withLock { $0 }
            if let result = status.result {
                return decision(for: result, file: file)
            }
            if status.started {
                waiter.semaphore.wait()
                continue
            }
            if waiter.semaphore.wait(timeout: waiter.deadline) == .success {
                continue
            }
            if giveUp(waiter, fileID: file.id) {
                audit?.record(.timeout, file: file.path, ["queued": .bool(true)])
                return .refused(.timedOut)
            }
        }
    }

    private func giveUp(_ waiter: Waiter, fileID: String) -> Bool {
        state.withLock { state in
            let status = waiter.status.withLock { $0 }
            guard status.result == nil, !status.started else { return false }
            guard let pending = state.pending[fileID] else { return true }
            pending.waiters.removeAll { $0 === waiter }
            if pending.waiters.isEmpty && !pending.started && !pending.retry {
                state.pending[fileID] = nil
                state.queue.removeAll { $0 == fileID }
                if state.active == fileID { state.activeTask?.cancel() }
            }
            return true
        }
    }

    private func decision(for result: PromptResult, file: FileRef) -> Authorization {
        switch result {
        case .approved(let generation):
            audit?.record(.openServed, file: file.path)
            return .granted(generation)
        case .denied: return .refused(.denied)
        case .timedOut: return .refused(.timedOut)
        case .failed: return .refused(.failed)
        case .shutDown: return .refused(.shuttingDown)
        }
    }

    private func startNextIfIdle(_ state: inout State) {
        guard state.active == nil, !state.shuttingDown else { return }
        serveApprovedOpens(&state)
        guard !state.queue.isEmpty else { return }
        let fileID = state.queue.removeFirst()
        guard let pending = state.pending[fileID] else { return }
        state.active = fileID
        let settings = state.settings
        state.activeTask = Task.detached { [self] in
            await runPrompt(pending, settings: settings)
        }
    }

    private func serveApprovedOpens(_ state: inout State) {
        let now = DispatchTime.now()
        state.queue.removeAll { fileID in
            guard let grant = grants.liveEntry(fileID), let pending = state.pending.removeValue(forKey: fileID) else { return false }
            for waiter in pending.waiters {
                if waiter.deadline <= now {
                    audit?.record(.timeout, file: pending.file.path, ["queued": .bool(true)])
                    waiter.update { $0.result = .timedOut }
                } else {
                    waiter.update { $0.result = .approved(grant.generation) }
                }
            }
            return true
        }
    }

    private func markStarted(_ request: Pending) -> Bool {
        let fileID = request.file.id
        let (started, expired) = state.withLock { state -> (Bool, [Waiter]) in
            guard var pending = state.pending[fileID], pending.id == request.id else { return (false, []) }
            let now = DispatchTime.now()
            let expired = pending.waiters.filter { $0.deadline <= now }
            pending.waiters.removeAll { $0.deadline <= now }
            for waiter in expired { waiter.update { $0.result = .timedOut } }
            guard pending.hasDemand else {
                for waiter in pending.waiters { waiter.update { $0.result = .denied } }
                state.pending[fileID] = nil
                state.activeTask?.cancel()
                return (false, expired)
            }
            pending.started = true
            state.pending[fileID] = pending
            for waiter in pending.waiters { waiter.update { $0.started = true } }
            return (true, expired)
        }
        for _ in expired { audit?.record(.timeout, file: request.file.path, ["queued": .bool(true)]) }
        return started
    }

    private func runPrompt(_ pending: Pending, settings: GateSettings) async {
        let file = pending.file
        let result: PromptResult
        if let grant = grants.liveEntry(file.id) {
            result = markStarted(pending) ? .approved(grant.generation) : .timedOut
        } else {
            let all = pending.companions()
            let companions = all.removing(Set(all.files.map(\.id).filter { grants.liveGrant($0) != nil }))
            let request = ApprovalRequest(files: [file], companions: companions, reason: .open,
                                          requestedSeconds: settings.defaultAccessSeconds, created: clock.now(),
                                          maximumSeconds: settings.maxApproveSeconds)
            let outcome = await TimedUnlock.run(unlocker, request, timeout: settings.hold,
                                                queueTimeout: pending.retry ? settings.queueWait : nil) {
                guard self.markStarted(pending) else { return }
                self.audit?.record(.prompt, file: file.path)
                for companion in companions.files {
                    self.audit?.record(.prompt, file: companion.path, ["with": .string(file.path)])
                }
            }
            let started = state.withLock { state in
                state.pending[file.id]?.id == pending.id && state.pending[file.id]?.started == true
            }
            if started {
                result = finish(outcome, request: pending, companions: companions.files, settings: settings)
            } else if case .refused(.screenLocked) = outcome {
                audit?.record(.denied, file: file.path, ["result": .string("screen_lock")])
                result = .denied
            } else {
                if pending.retry && !Task.isCancelled {
                    audit?.record(.timeout, file: file.path, ["queued": .bool(true)])
                }
                result = .timedOut
            }
        }
        let waiters = state.withLock { state -> [Waiter] in
            let waiters = state.pending[file.id]?.id == pending.id ? state.pending.removeValue(forKey: file.id)?.waiters ?? [] : []
            state.active = nil
            state.activeTask = nil
            startNextIfIdle(&state)
            return waiters
        }
        for waiter in waiters {
            waiter.update { $0.result = result }
        }
    }

    private func finish(_ outcome: UnlockOutcome, request: Pending,
                        companions: [FileRef], settings: GateSettings) -> PromptResult {
        if state.withLock({ $0.shuttingDown }) { return .shutDown }
        let file = request.file
        let epoch = request.epoch
        guard request.hasDemand else { return .denied }
        let with: [String: JSONValue] = ["with": .string(file.path)]
        switch outcome {
        case .approved(let session):
            let requested = session.accessSeconds ?? settings.defaultAccessSeconds
            let seconds = Double(min(settings.maxApproveSeconds, max(1, requested)))
            let until = clock.now().addingTimeInterval(seconds)
            let ids = [file.id] + companions.map(\.id)
            func checkAccess() throws {
                guard !Task.isCancelled, request.hasDemand, clock.now() < until,
                      !screenLocked, grants.isCurrent(epoch, fileIDs: ids, endOnLock: true) else {
                    throw CancellationError()
                }
            }
            func decrypt(_ id: String) throws -> SecureBytes {
                try checkAccess()
                return try session.decrypt(loadDocument(id), expectedID: id, checkAccess: checkAccess)
            }
            var unlocked: [NewGrant] = []
            do {
                let plaintext = try decrypt(file.id)
                unlocked.append(NewGrant(fileID: file.id, plaintext: plaintext, source: .open, expiry: .at(until)))
            } catch is CancellationError {
                return clock.now() >= until ? .timedOut : .denied
            } catch {
                grants.recordDenial(file.id)
                audit?.record(.denied, file: file.path, ["result": .string("failed"), "error": .string(Self.describe(error))])
                return .failed
            }
            var added: [FileRef] = []
            for companion in companions where grants.liveGrant(companion.id) == nil {
                do {
                    let plaintext = try decrypt(companion.id)
                    unlocked.append(NewGrant(fileID: companion.id, plaintext: plaintext, source: .open, expiry: .at(until)))
                    added.append(companion)
                } catch is CancellationError {
                    for grant in unlocked { grant.plaintext.wipe() }
                    return clock.now() >= until ? .timedOut : .denied
                } catch {
                    audit?.record(.denied, file: companion.path,
                                  with.merging(["result": .string("failed"), "error": .string(Self.describe(error))]) { $1 })
                }
            }
            let generation = UUID()
            let locked = unlocker.screenLocked
            guard grants.install(unlocked, epoch: epoch, firstGeneration: generation, cancelled: {
                locked || clock.now() >= until || !request.hasDemand
            }) != nil else {
                if state.withLock({ $0.shuttingDown }) { return .shutDown }
                if clock.now() >= until { return .timedOut }
                audit?.record(.denied, file: file.path, ["result": .string("cancelled")])
                return .denied
            }
            audit?.record(.approved, file: file.path, ["seconds": .number(seconds)])
            for companion in added {
                audit?.record(.approved, file: companion.path, with.merging(["seconds": .number(seconds)]) { $1 })
            }
            if request.retry {
                events?.report(.approvedForRetry(file, windowSeconds: Int(seconds.rounded())))
            }
            return .approved(generation)
        case .refused(.screenLocked):
            audit?.record(.denied, file: file.path, ["result": .string("screen_lock")])
            return .denied
        case .refused(.timedOut):
            grants.recordDenial(file.id)
            audit?.record(.timeout, file: file.path)
            for companion in companions {
                grants.recordDenial(companion.id)
                audit?.record(.timeout, file: companion.path, with)
            }
            return .timedOut
        case .refused(let result):
            let fields: [String: JSONValue] = ["result": .string(Self.describe(result))]
            grants.recordDenial(file.id)
            audit?.record(.denied, file: file.path, fields)
            for companion in companions {
                grants.recordDenial(companion.id)
                audit?.record(.denied, file: companion.path, fields.merging(with) { $1 })
            }
            return result == .denied || result == .cancelled ? .denied : .failed
        }
    }

    private static func describe(_ result: ApprovalResult) -> String {
        switch result {
        case .approved: "approved"
        case .denied: "denied"
        case .screenLocked: "screen_lock"
        case .cancelled: "cancelled"
        case .timedOut: "timed_out"
        case .failed: "failed"
        }
    }

    private static func describe(_ error: any Error) -> String {
        switch error {
        case let error as StoreCryptoError: "\(error)"
        case let error as FileIOError: "\(error)"
        default: String(describing: type(of: error))
        }
    }
}
