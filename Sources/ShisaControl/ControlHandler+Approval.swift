import Dispatch
import Foundation
import ShisaCore
import Synchronization

private final class UnlockBox: Sendable {
    let outcome = Mutex<UnlockOutcome?>(nil)
    let done = DispatchSemaphore(value: 0)
}

extension ControlHandler {
    func checkAccess(_ epoch: GrantTable.ApprovalEpoch, fileIDs: [String], endOnLock: Bool, peer: any ControlPeer) throws {
        guard !Task.isCancelled, !peer.waitForClosure(timeout: 0), !endOnLock || !unlocker.screenLocked,
              grants.isCurrent(epoch, fileIDs: fileIDs, endOnLock: endOnLock) else {
            throw ControlFailure(.denied, "approval cancelled")
        }
    }

    private func publish(_ new: [NewGrant], epoch: GrantTable.ApprovalEpoch, peer: any ControlPeer) throws {
        let locked = new.contains(where: { $0.endOnLock }) && unlocker.screenLocked
        guard let ended = grants.install(new, epoch: epoch, cancelled: { locked || peer.waitForClosure(timeout: 0) }) else {
            throw ControlFailure(.denied, "approval cancelled")
        }
        ended.forEach(recordEnd)
    }

    func approve(_ selection: FileSelection, seconds: Int?, endOnLock: Bool, peer: any ControlPeer) throws -> ControlResponse {
        let epoch = grants.approvalEpoch
        let targets = try resolve(selection)
        let settings = currentConfig
        let requested = seconds ?? settings.windowSeconds
        guard requested > 0 else { throw ControlFailure(.usage, "the duration must be positive") }
        let initial = min(requested, settings.maxApproveSeconds)
        let expansion = expand(targets)
        let session = try requireApproval(targets, companions: expansion, reason: .approve(endOnLock: endOnLock),
                                          seconds: initial, source: "approve", maximumSeconds: settings.maxApproveSeconds, peer: peer)
        let lifetime = session.accessSeconds.map { min(settings.maxApproveSeconds, Config.maxWindowSeconds, max(1, $0)) } ?? initial
        let decrypted = try decryptAll(session, Unlocking.all(targets, expansion), source: "approve",
                                       epoch: epoch, endOnLock: endOnLock, peer: peer)
        let until = Date().addingTimeInterval(TimeInterval(lifetime))
        try publish(decrypted.map { unlocking, plaintext in
            NewGrant(fileID: unlocking.target.file.id, plaintext: plaintext, source: .approve, expiry: .at(until), endOnLock: endOnLock)
        }, epoch: epoch, peer: peer)
        for (unlocking, _) in decrypted {
            audit.record(.approved, file: unlocking.target.path,
                         unlocking.fields(["source": .string("approve"), "seconds": .number(Double(lifetime))]))
        }
        return .granted(decrypted.compactMap { grants.info($0.0.target.file.id) })
    }

    func lease(_ selection: FileSelection, seconds: Int?, endOnLock: Bool, command: [String], peer: any ControlPeer) {
        let leaseID = UUID()
        let granted: [GrantInfo]
        do {
            guard !command.isEmpty else { throw ControlFailure(.usage, "a lease needs a command") }
            let epoch = grants.approvalEpoch
            let targets = try resolve(selection)
            let settings = currentConfig
            let requested = seconds ?? settings.maxLeaseSeconds
            guard requested > 0 else { throw ControlFailure(.usage, "the duration must be positive") }
            let lifetime = min(requested, settings.maxLeaseSeconds)
            let expansion = expand(targets)
            let session = try requireApproval(targets, companions: expansion, reason: .run(commandLine: command, endOnLock: endOnLock),
                                              seconds: lifetime,
                                              source: "run", peer: peer)
            let decrypted = try decryptAll(session, Unlocking.all(targets, expansion), source: "run",
                                           epoch: epoch, endOnLock: endOnLock, peer: peer)
            let cap = Date().addingTimeInterval(TimeInterval(lifetime))
            try publish(decrypted.map { unlocking, plaintext in
                NewGrant(fileID: unlocking.target.file.id, plaintext: plaintext, source: .run, expiry: .lease(id: leaseID, cap: cap), endOnLock: endOnLock)
            }, epoch: epoch, peer: peer)
            for (unlocking, _) in decrypted {
                audit.record(.approved, file: unlocking.target.path,
                             unlocking.fields(["source": .string("run"), "seconds": .number(Double(lifetime))]))
            }
            granted = decrypted.compactMap { grants.info($0.0.target.file.id) }
            audit.record(.leaseStart, ["command": .array(command.map(JSONValue.string)), "files": .number(Double(decrypted.count))])
        } catch {
            peer.send(errorResponse(error))
            return
        }
        guard peer.send(.granted(granted)) else {
            endLease(leaseID, reason: "closed")
            return
        }
        while true {
            if peer.waitForClosure(timeout: Self.leasePollInterval) {
                endLease(leaseID, reason: "closed")
                return
            }
            if let reason = grants.takeLeaseEnd(leaseID) {
                peer.send(.leaseEnded(reason: reason))
                audit.record(.leaseEnd, ["reason": .string(reason.rawValue)])
                return
            }
        }
    }

    private func endLease(_ leaseID: UUID, reason: String) {
        grants.endLease(leaseID).forEach(recordEnd)
        audit.record(.leaseEnd, ["reason": .string(reason)])
    }

    /// Asks for an approval of `reason` for `targets` and their companions. A request may name no file (a group change
    /// that no file has yet); its audit entries then carry `subject` as the file, if any. `context` goes in every audit entry.
    @discardableResult
    func requireApproval(
        _ targets: [Target], companions expansion: Expansion = .none, reason: Reason, seconds: Int, source: String,
        maximumSeconds: Int? = nil, subject: String? = nil, context: [String: JSONValue] = [:], foldersToUnwatch: [String]? = nil, peer: (any ControlPeer)?
    ) throws -> any UnlockSession {
        let audited = Unlocking.all(targets, expansion)
        @Sendable func record(_ event: AuditEvent, _ fields: [String: JSONValue]) {
            let fields = fields.merging(context) { $1 }
            guard !audited.isEmpty else {
                audit.record(event, file: subject, fields)
                return
            }
            for unlocking in audited { audit.record(event, file: unlocking.target.path, unlocking.fields(fields)) }
        }
        let request = ApprovalRequest(files: targets.map(\.reference), companions: expansion.companions, reason: reason,
                                      requestedSeconds: seconds, created: Date(), maximumSeconds: maximumSeconds, foldersToUnwatch: foldersToUnwatch)
        let outcome: UnlockOutcome = unlocker.screenLocked ? .refused(.screenLocked) : awaitUnlock(request, peer: peer) {
            record(.prompt, ["source": .string(source)])
        }
        switch outcome {
        case .refused(.screenLocked):
            record(.denied, ["source": .string(source), "result": .string("screen_lock")])
            throw ScreenLocked()
        case .approved(let session):
            return session
        case .refused(.timedOut):
            record(.timeout, ["source": .string(source)])
            throw ControlFailure(.denied, "the approval prompt timed out")
        case .refused(.failed(let message)):
            record(.denied, ["source": .string(source), "result": .string("failed")])
            throw ControlFailure(.failure, "approval failed: \(message)")
        case .refused(let result):
            let text = result == .cancelled ? "cancelled" : "denied"
            record(.denied, ["source": .string(source), "result": .string(text)])
            throw ControlFailure(.denied, "approval \(text)")
        }
    }

    private func decryptAll(_ session: any UnlockSession, _ all: [Unlocking], source: String,
                            epoch: GrantTable.ApprovalEpoch, endOnLock: Bool, peer: any ControlPeer) throws -> [(Unlocking, SecureBytes)] {
        let fileIDs = all.map(\.target.file.id)
        func check() throws {
            try checkAccess(epoch, fileIDs: fileIDs, endOnLock: endOnLock, peer: peer)
        }
        var done: [(Unlocking, SecureBytes)] = []
        do {
            for unlocking in all {
                let id = unlocking.target.file.id
                try check()
                done.append((unlocking, try session.decrypt(loadDocument(id), expectedID: id, checkAccess: check)))
            }
        } catch {
            done.forEach { $0.1.wipe() }
            let failure = controlFailure(error)
            let cancelled = failure.code == .denied || error is CancellationError
            for unlocking in all {
                audit.record(.denied, file: unlocking.target.path,
                             unlocking.fields(["source": .string(source), "result": .string(cancelled ? "cancelled" : "failed")]))
            }
            if cancelled { throw ControlFailure(.denied, "approval cancelled") }
            throw ControlFailure(.failure, "could not decrypt: \(failure.message)", check: failure.check)
        }
        return done
    }

    private func awaitUnlock(_ request: ApprovalRequest, peer: (any ControlPeer)?, onStart: @escaping @Sendable () -> Void) -> UnlockOutcome {
        let box = UnlockBox()
        let unlocker = unlocker
        let task = Task.detached {
            let outcome = await TimedUnlock.run(unlocker, request, timeout: Self.promptTimeout, onStart: onStart)
            box.outcome.withLock { $0 = outcome }
            box.done.signal()
        }
        var peerGone = false
        while box.done.wait(timeout: .now()) == .timedOut {
            guard let peer else {
                box.done.wait()
                break
            }
            if peer.waitForClosure(timeout: 0.2) {
                peerGone = true
                task.cancel()
                box.done.wait()
                break
            }
        }
        let outcome = box.outcome.withLock { $0 } ?? .refused(.failed(message: "no result"))
        return peerGone ? .refused(.cancelled) : outcome
    }
}
