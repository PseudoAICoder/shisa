import Foundation
import Synchronization

public protocol TimeSource: Sendable {
    func now() -> Date
}

public struct SystemTimeSource: TimeSource {
    public init() {}
    public func now() -> Date { Date() }
}

public enum GrantSource: String, Codable, Sendable {
    case open
    case approve
    case run
}

public enum GrantExpiry: Equatable, Sendable {
    case at(Date)
    case lease(id: UUID, cap: Date)

    public var deadline: Date {
        switch self {
        case .at(let date): date
        case .lease(_, let cap): cap
        }
    }

    public var leaseID: UUID? {
        if case .lease(let id, _) = self { return id }
        return nil
    }
}

public enum GrantEndReason: String, Codable, Sendable {
    case expired
    case lock
    case screenLock = "screen_lock"
    case sleep
    case userSwitch = "user_switch"
    case leaseEnded = "lease_end"
    case updated
    case unprotected
    case deleted
    case replaced
    case daemonStop = "daemon_stop"
}

public struct GrantInfo: Codable, Equatable, Sendable {
    public var fileID: String
    public var source: GrantSource
    public var until: Date
    public var leaseID: UUID?
    public var endOnLock: Bool

    public init(fileID: String, source: GrantSource, until: Date, leaseID: UUID?, endOnLock: Bool) {
        self.fileID = fileID
        self.source = source
        self.until = until
        self.leaseID = leaseID
        self.endOnLock = endOnLock
    }
}

public struct EndedGrant: Equatable, Sendable {
    public var fileID: String
    public var source: GrantSource
    public var leaseID: UUID?
    public var reason: GrantEndReason
}

/// A grant to store: the content that one approval unlocked for one file. `endOnLock` only matters for `run` grants;
/// `open` and `approve` grants always end on screen lock.
public struct NewGrant: Sendable {
    public var fileID: String
    public var plaintext: SecureBytes
    public var source: GrantSource
    public var expiry: GrantExpiry
    public var endOnLock: Bool

    public init(fileID: String, plaintext: SecureBytes, source: GrantSource, expiry: GrantExpiry, endOnLock: Bool = false) {
        self.fileID = fileID
        self.plaintext = plaintext
        self.source = source
        self.expiry = expiry
        self.endOnLock = endOnLock
    }
}

/// Live grants and the denial cool-off table. Thread-safe; callable from any thread.
public final class GrantTable: Sendable {
    struct Grant {
        let plaintext: SecureBytes
        let source: GrantSource
        let expiry: GrantExpiry
        let endOnLock: Bool
    }

    struct State {
        var grants: [String: Grant] = [:]
        var coolOff: [String: Date] = [:]
        var expired: [EndedGrant] = []
        var leaseEnds: [UUID: GrantEndReason] = [:]
        var coolOffSeconds: Int

        mutating func finish(fileID: String, grant: Grant, reason: GrantEndReason) -> EndedGrant {
            grant.plaintext.wipe()
            let leaseID = grant.expiry.leaseID
            if let leaseID, leaseEnds[leaseID] == nil { leaseEnds[leaseID] = reason }
            return EndedGrant(fileID: fileID, source: grant.source, leaseID: leaseID, reason: reason)
        }

        func isLive(lease leaseID: UUID) -> Bool {
            grants.values.contains { $0.expiry.leaseID == leaseID }
        }
    }

    private let clock: any TimeSource
    private let state: Mutex<State>
    private let endObserver = Mutex<(@Sendable ([EndedGrant]) -> Void)?>(nil)
    private let startObserver = Mutex<(@Sendable ([GrantInfo]) -> Void)?>(nil)

    /// Calls `observer` once for the new grants of each approval, outside the table's lock.
    public func observeStarts(_ observer: @escaping @Sendable ([GrantInfo]) -> Void) {
        startObserver.withLock { $0 = observer }
    }

    /// Calls `observer` after grants end for any reason, outside the table's lock. Expired grants are reported when
    /// `takeExpired()` collects them.
    public func observeEnds(_ observer: @escaping @Sendable ([EndedGrant]) -> Void) {
        endObserver.withLock { $0 = observer }
    }

    private func reported(_ ended: [EndedGrant]) -> [EndedGrant] {
        if !ended.isEmpty, let observer = endObserver.withLock({ $0 }) {
            observer(ended)
        }
        return ended
    }

    public init(clock: any TimeSource = SystemTimeSource(), coolOffSeconds: Int = Config().denyCooloffSeconds) {
        self.clock = clock
        self.state = Mutex(State(coolOffSeconds: min(max(coolOffSeconds, 1), Config.maxDenyCooloffSeconds)))
    }

    public func setCoolOffSeconds(_ seconds: Int) {
        state.withLock { $0.coolOffSeconds = min(max(seconds, 1), Config.maxDenyCooloffSeconds) }
    }

    /// Stores the grants of one approval, ending any grants that they replace.
    @discardableResult
    public func add(_ new: [NewGrant]) -> [EndedGrant] {
        let ended = reported(state.withLock { state in
            var ended: [EndedGrant] = []
            for grant in new {
                if let old = state.grants[grant.fileID], old.plaintext !== grant.plaintext {
                    ended.append(state.finish(fileID: grant.fileID, grant: old, reason: .replaced))
                }
                state.grants[grant.fileID] = Grant(plaintext: grant.plaintext, source: grant.source, expiry: grant.expiry,
                                                   endOnLock: grant.source == .run ? grant.endOnLock : true)
                state.coolOff[grant.fileID] = nil
            }
            return ended
        })
        if !new.isEmpty, let observer = startObserver.withLock({ $0 }) {
            observer(new.map { GrantInfo(fileID: $0.fileID, source: $0.source, until: $0.expiry.deadline, leaseID: $0.expiry.leaseID,
                                         endOnLock: $0.source == .run ? $0.endOnLock : true) })
        }
        return ended
    }

    @discardableResult
    public func add(fileID: String, plaintext: SecureBytes, source: GrantSource, expiry: GrantExpiry, endOnLock: Bool = false) -> [EndedGrant] {
        add([NewGrant(fileID: fileID, plaintext: plaintext, source: source, expiry: expiry, endOnLock: endOnLock)])
    }

    /// The plaintext for `fileID` if a grant is live. Expired grants are wiped; collect them with `takeExpired()`.
    public func liveGrant(_ fileID: String) -> SecureBytes? {
        let now = clock.now()
        return state.withLock { state in
            Self.prune(&state, now: now)
            return state.grants[fileID]?.plaintext
        }
    }

    public func info(_ fileID: String) -> GrantInfo? {
        let now = clock.now()
        return state.withLock { state in
            Self.prune(&state, now: now)
            return state.grants[fileID].map { Self.info(fileID: fileID, grant: $0) }
        }
    }

    public func liveGrants() -> [GrantInfo] {
        let now = clock.now()
        return state.withLock { state in
            Self.prune(&state, now: now)
            return state.grants.map { Self.info(fileID: $0.key, grant: $0.value) }.sorted { $0.fileID < $1.fileID }
        }
    }

    /// Wipes every expired grant and returns all grants that have expired since the last call.
    public func takeExpired() -> [EndedGrant] {
        let now = clock.now()
        return reported(state.withLock { state in
            Self.prune(&state, now: now)
            defer { state.expired = [] }
            return state.expired
        })
    }

    @discardableResult
    public func end(_ fileID: String, reason: GrantEndReason) -> [EndedGrant] {
        endWhere(reason: reason) { id, _ in id == fileID }
    }

    @discardableResult
    public func endAll(reason: GrantEndReason) -> [EndedGrant] {
        endWhere(reason: reason) { _, _ in true }
    }

    /// Ends the grants of a lease whose command is done, and forgets the lease.
    @discardableResult
    public func endLease(_ leaseID: UUID) -> [EndedGrant] {
        let ended = endWhere(reason: .leaseEnded) { _, grant in grant.expiry.leaseID == leaseID }
        state.withLock { _ = $0.leaseEnds.removeValue(forKey: leaseID) }
        return ended
    }

    /// Why a lease ended: the reason of the first of its grants to end. Nil while a grant of the lease is live.
    /// A returned reason is forgotten, so each ended lease is reported once.
    public func takeLeaseEnd(_ leaseID: UUID) -> GrantEndReason? {
        let now = clock.now()
        return state.withLock { state in
            Self.prune(&state, now: now)
            guard !state.isLive(lease: leaseID) else { return nil }
            return state.leaseEnds.removeValue(forKey: leaseID) ?? .expired
        }
    }

    /// Ends `open` and `approve` grants, and `run` grants whose lease asked to end on lock.
    @discardableResult
    public func endForScreenLock(reason: GrantEndReason = .screenLock) -> [EndedGrant] {
        endWhere(reason: reason) { _, grant in grant.endOnLock }
    }

    public func recordDenial(_ fileID: String) {
        let now = clock.now()
        state.withLock { state in
            state.coolOff[fileID] = now.addingTimeInterval(TimeInterval(state.coolOffSeconds))
        }
    }

    public func inCoolOff(_ fileID: String) -> Bool {
        let now = clock.now()
        return state.withLock { state in
            guard let until = state.coolOff[fileID] else { return false }
            if now < until { return true }
            state.coolOff[fileID] = nil
            return false
        }
    }

    private func endWhere(reason: GrantEndReason, _ matches: (String, Grant) -> Bool) -> [EndedGrant] {
        let now = clock.now()
        return reported(state.withLock { state in
            Self.prune(&state, now: now)
            var ended: [EndedGrant] = []
            for (fileID, grant) in state.grants where matches(fileID, grant) {
                state.grants[fileID] = nil
                ended.append(state.finish(fileID: fileID, grant: grant, reason: reason))
            }
            return ended.sorted { $0.fileID < $1.fileID }
        })
    }

    private static func prune(_ state: inout State, now: Date) {
        for (fileID, grant) in state.grants where grant.expiry.deadline <= now {
            state.grants[fileID] = nil
            state.expired.append(state.finish(fileID: fileID, grant: grant, reason: .expired))
        }
    }

    private static func info(fileID: String, grant: Grant) -> GrantInfo {
        GrantInfo(fileID: fileID, source: grant.source, until: grant.expiry.deadline,
                  leaseID: grant.expiry.leaseID, endOnLock: grant.endOnLock)
    }
}
