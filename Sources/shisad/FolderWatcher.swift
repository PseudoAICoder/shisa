import Darwin
import Dispatch
import Foundation
import ShisaControl
import ShisaCore
import Synchronization

/// Watches the directory of each watched folder for new, removed and renamed entries, and scans the folders after
/// `FolderRules.quietSeconds` without events. A folder that is missing is watched again when it comes back; the
/// periodic link check calls `rescan` as a fallback. New files wait for the Touch ID prompt of `confirm`, which runs at the
/// time `FolderIntake.nextAsk` gives, one prompt at a time.
final class FolderWatcher: Sendable {
    private struct AskState {
        var armedAt: Date?
        var asking = false
    }

    private struct Watch {
        let device: dev_t
        let inode: ino_t
        let source: any DispatchSourceFileSystemObject
    }

    private let queue = DispatchQueue(label: "shisad.folders")
    private let paths: VaultPaths
    private let folders: @Sendable () -> [VaultFolder]
    private let scan: @Sendable () -> FolderIntake
    private let review: @Sendable ([String]) -> Void
    private let confirm: @Sendable () -> IntakeOutcome
    private let nextAsk: @Sendable () -> Date?
    private let events: any EventReporter
    private let watches = Mutex<[String: Watch]>([:])
    private let ask = Mutex(AskState())
    private let timer: any DispatchSourceTimer
    private let askTimer: any DispatchSourceTimer

    init(paths: VaultPaths, events: any EventReporter, folders: @escaping @Sendable () -> [VaultFolder],
         scan: @escaping @Sendable () -> FolderIntake, review: @escaping @Sendable ([String]) -> Void,
         confirm: @escaping @Sendable () -> IntakeOutcome, nextAsk: @escaping @Sendable () -> Date?) {
        self.paths = paths
        self.events = events
        self.folders = folders
        self.scan = scan
        self.review = review
        self.confirm = confirm
        self.nextAsk = nextAsk
        timer = DispatchSource.makeTimerSource(queue: queue)
        askTimer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.runScan() }
        timer.schedule(deadline: .distantFuture, repeating: .never)
        timer.resume()
        askTimer.setEventHandler { [weak self] in self?.runAsk() }
        askTimer.schedule(deadline: .distantFuture, repeating: .never)
        askTimer.resume()
    }

    func start() {
        rescan()
    }

    func stop() {
        queue.sync {
            timer.cancel()
            askTimer.cancel()
            for watch in watches.withLock({ $0.values }) { watch.source.cancel() }
            watches.withLock { $0.removeAll() }
        }
    }

    func foldersChanged() {
        queue.async { [self] in
            refreshWatches()
            scheduleScan()
        }
    }

    func rescan() {
        queue.async { [self] in
            refreshWatches()
            runScan()
        }
    }

    private func scheduleAsk(at date: Date) {
        let arm = ask.withLock { state in
            guard !state.asking, state.armedAt.map({ date < $0 }) ?? true else { return false }
            state.armedAt = date
            return true
        }
        if arm { askTimer.schedule(wallDeadline: .now() + max(date.timeIntervalSinceNow, 0), repeating: .never) }
    }

    private func runAsk() {
        ask.withLock { state in
            state.armedAt = nil
            state.asking = true
        }
        DispatchQueue.global(qos: .utility).async { [self] in
            let outcome = confirm()
            for entry in outcome.protected { events.report(.folderProtected(path: entry.displayPath)) }
            for skip in outcome.newSkips { events.report(.folderSkipped(skip)) }
            if let refusal = outcome.notProtected { events.report(.folderFilesNotProtected(refusal.paths, in: refusal.folder)) }
            queue.async { [self] in
                ask.withLock { $0.asking = false }
                if let next = nextAsk() { scheduleAsk(at: next) }
            }
        }
    }

    private func scheduleScan() {
        timer.schedule(deadline: .now() + FolderRules.quietSeconds, repeating: .never)
    }

    private func runScan() {
        let intake = scan()
        for entry in intake.protected { events.report(.folderProtected(path: entry.displayPath)) }
        for skip in intake.newSkips { events.report(.folderSkipped(skip)) }
        if !intake.revivals.isEmpty { review(intake.revivals) }
        if !intake.waiting.isEmpty { scheduleScan() }
        if let next = intake.nextAsk { scheduleAsk(at: next) }
    }

    private func refreshWatches() {
        let wanted = Set(folders().map(\.path))
        var current = watches.withLock { $0 }
        for (path, watch) in current where !wanted.contains(path) {
            watch.source.cancel()
            current[path] = nil
        }
        for path in wanted {
            var info = stat()
            let directory = paths.expand(path).path(percentEncoded: false)
            let present = lstat(directory, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
            if let watch = current[path], present, watch.device == info.st_dev, watch.inode == info.st_ino, !watch.source.isCancelled {
                continue
            }
            current[path]?.source.cancel()
            current[path] = present ? open(directory) : nil
        }
        watches.withLock { $0 = current }
    }

    private func open(_ directory: String) -> Watch? {
        let descriptor = Darwin.open(directory, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            close(descriptor)
            return nil
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .delete, .rename, .revoke], queue: queue
        )
        source.setEventHandler { [self] in
            refreshWatches()
            scheduleScan()
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return Watch(device: info.st_dev, inode: info.st_ino, source: source)
    }
}
