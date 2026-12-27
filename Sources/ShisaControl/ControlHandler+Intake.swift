import Foundation
import ShisaCore

/// The result of one `confirmIntake`.
package struct IntakeOutcome: Equatable, Sendable {
    package struct Refusal: Equatable, Sendable {
        package var folder: String
        package var paths: [String]
    }

    package var protected: [FileEntry] = []
    package var newSkips: [FolderSkip] = []
    /// The files of a refused, timed-out or failed prompt: they stay plain.
    package var notProtected: Refusal?
    /// When the next intake prompt may start, or nil when no file waits.
    package var nextAsk: Date?

    package init() {}
}

extension ControlHandler {
    /// Spec 4.4a, watched folders: asks once for the next batch of new files of one folder, with no lock held while the
    /// prompt waits. Before the prompt it drops each file that is gone, protected, or changed (a changed file waits again).
    /// After an approval it takes the lock and protects each file whose stamp (size, modification time, inode) is still the
    /// one shown, with the groups of its folder; a file that changed waits for the next prompt. A refusal leaves the files
    /// plain and starts the folder's wait (`IntakeLimit`).
    package func confirmIntake(now: Date = Date()) -> IntakeOutcome {
        var outcome = IntakeOutcome()
        guard !unlocker.screenLocked else { return outcome }
        if let (folder, batch) = startIntakeBatch(now: now, into: &outcome) {
            askIntake(folder, batch, now: now, into: &outcome)
        }
        outcome.nextAsk = nextIntakeAsk()
        return outcome
    }

    /// When the next intake prompt may start, or nil when no file waits or a prompt is open.
    package func nextIntakeAsk() -> Date? {
        unlocker.screenLocked ? nil : intakeState.withLock { $0.queue.nextAsk() }
    }

    private func startIntakeBatch(now: Date, into outcome: inout IntakeOutcome) -> (VaultFolder, [IntakeFile])? {
        mutation.lock()
        defer { mutation.unlock() }
        guard let batch = intakeState.withLock({ $0.queue.startBatch(now: now) }), let first = batch.first else { return nil }
        guard let folder = volume.catalog.folder(path: first.folder) else {
            intakeState.withLock { $0.queue.dropped() }
            return nil
        }
        let current = batch.filter { isStillNew($0) }
        let currentPaths = Set(current.map(\.path))
        intakeState.withLock { $0.queue.retainBatch(currentPaths) }
        for file in batch where !currentPaths.contains(file.path) {
            reofferChanged(file, now: now, into: &outcome)
        }
        return current.isEmpty ? nil : (folder, current)
    }

    private func askIntake(_ folder: VaultFolder, _ batch: [IntakeFile], now: Date, into outcome: inout IntakeOutcome) {
        let paths = batch.map(\.path)
        var context: [String: JSONValue] = ["files": .array(paths.map(JSONValue.string))]
        if !folder.groups.isEmpty { context["groups"] = .array(folder.groups.map(JSONValue.string)) }
        do {
            try requireApproval([], reason: .protectNewFiles(folder: folder.path, paths: paths, groups: folder.groups), seconds: 0,
                                source: "intake", subject: folder.path, context: context, peer: nil)
        } catch is ScreenLocked {
            intakeState.withLock { state in
                state.queue.dropped()
                for file in batch { state.queue.offer(file, now: now) }
            }
            return
        } catch {
            mutation.lock()
            defer { mutation.unlock() }
            intakeState.withLock { $0.queue.refused(now: Date()) }
            outcome.notProtected = IntakeOutcome.Refusal(folder: folder.path, paths: paths)
            return
        }
        mutation.lock()
        defer { mutation.unlock() }
        intakeState.withLock { $0.queue.approved() }
        guard let watched = volume.catalog.folder(path: folder.path) else { return }
        for file in batch {
            guard isStillNew(file) else {
                reofferChanged(file, now: now, into: &outcome)
                continue
            }
            let url = url(of: file)
            do {
                outcome.protected.append(try protect(url, tilde: file.path, folder: watched, expected: file.stamp))
                intakeState.withLock { $0.taken(file.path) }
            } catch VaultStoreError.fileChanged, VaultStoreError.tooLarge {
                reofferChanged(file, now: now, into: &outcome)
            } catch {
                let skip = recordIntakeSkip(error, file: file, reason: .failed)
                if skip.isNew { outcome.newSkips.append(skip.value) }
            }
        }
    }

    private func url(of file: IntakeFile) -> URL {
        paths.expand(file.path)
    }

    private func isStillNew(_ file: IntakeFile) -> Bool {
        volume.catalog.folder(path: file.folder) != nil && volume.catalog.activeLink(path: file.path) == nil
            && FileStamp.of(url(of: file)) == file.stamp
    }

    private func reofferChanged(_ file: IntakeFile, now: Date, into outcome: inout IntakeOutcome) {
        guard volume.catalog.folder(path: file.folder) != nil, volume.catalog.activeLink(path: file.path) == nil else { return }
        let url = url(of: file)
        guard let stamp = FileStamp.of(url) else {
            intakeState.withLock { $0.taken(file.path) }
            return
        }
        let updated = IntakeFile(path: file.path, folder: file.folder, stamp: stamp)
        do {
            try checkIntake(url, stamp, tilde: file.path)
            intakeState.withLock { state in
                state.clearSkip(file.path)
                state.queue.offer(updated, now: now)
            }
        } catch {
            let skip = recordIntakeSkip(error, file: updated)
            if skip.isNew { outcome.newSkips.append(skip.value) }
        }
    }
}
