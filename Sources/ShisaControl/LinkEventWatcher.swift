import Darwin
import Dispatch
import Foundation
import ShisaCore
import Synchronization

/// Watches each placed link of an active file with a kqueue vnode event on the symlink itself (`O_EVTONLY |
/// O_SYMLINK`, so the watch never resolves into the mount and never blocks an unlink or an unmount). After an event the
/// link is classified by `settle` `settleDelay` after the first event of a batch; later events join that batch and do not
/// postpone it, so steady events (a periodic check, a tool that writes every second) cannot starve the settle. `settle`
/// itself waits for quiet content and for the removal grace. The periodic link check calls
/// `enqueueUnsettled` as a fallback for missed events and for links past `LinkRules.maxWatches`.
package final class LinkEventWatcher: Sendable {
    private struct Watch {
        let device: Int64
        let inode: Int64
        let source: any DispatchSourceFileSystemObject
    }

    private let queue = DispatchQueue(label: "shisad.links")
    private let paths: VaultPaths
    private let catalog: @Sendable () -> VaultCatalog
    private let settle: @Sendable (Set<String>, Bool) -> LinkSettlement
    private let confirm: @Sendable ([ReplacedLink]) -> LinkSettlement
    private let notify: @Sendable ([LinkNotice]) -> Void
    private let settleDelay: TimeInterval
    private let watches = Mutex<[String: Watch]>([:])
    private let pending = Mutex<Set<String>>([])
    private let startupLinks = Mutex<Set<String>?>(nil)
    private let settleArmed = Mutex(false)
    private let timer: any DispatchSourceTimer

    package init(
        paths: VaultPaths, settleDelay: TimeInterval = LinkRules.settleSeconds, catalog: @escaping @Sendable () -> VaultCatalog,
        settle: @escaping @Sendable (Set<String>, Bool) -> LinkSettlement,
        confirm: @escaping @Sendable ([ReplacedLink]) -> LinkSettlement, notify: @escaping @Sendable ([LinkNotice]) -> Void
    ) {
        self.paths = paths
        self.settleDelay = settleDelay
        self.catalog = catalog
        self.settle = settle
        self.confirm = confirm
        self.notify = notify
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.runSettle() }
        timer.schedule(deadline: .distantFuture, repeating: .never)
        timer.resume()
    }

    /// Opens the watches and classifies every active link once, as changes found at daemon start. A link protected after
    /// the start is never part of that pass, even when its event comes before the first settle.
    package func start() {
        queue.async { [self] in
            refreshWatches()
            let atStart = Set(catalog().activeLinks.map(\.id))
            startupLinks.withLock { $0 = atStart }
            pending.withLock { $0.formUnion(atStart) }
            scheduleSettle()
        }
    }

    package func stop() {
        queue.sync {
            timer.cancel()
            for watch in watches.withLock({ $0.values }) { watch.source.cancel() }
            watches.withLock { $0.removeAll() }
        }
    }

    package func linksChanged() {
        queue.async { [self] in refreshWatches() }
    }

    package func enqueueUnsettled() {
        queue.async { [self] in
            let unsettled = LinkCheck.scan(catalog(), paths: paths).unsettled
            guard !unsettled.isEmpty else { return }
            pending.withLock { $0.formUnion(unsettled) }
            scheduleSettle()
        }
    }

    /// Settles `linkIDs` after the settle delay, also links of deleted files.
    package func review(_ linkIDs: [String]) {
        queue.async { [self] in
            pending.withLock { $0.formUnion(linkIDs) }
            scheduleSettle()
        }
    }

    package var watchedLinkIDs: Set<String> {
        queue.sync { Set(watches.withLock { $0.keys }) }
    }

    private func scheduleSettle() {
        guard settleArmed.withLock({ armed in defer { armed = true }; return !armed }) else { return }
        timer.schedule(deadline: .now() + settleDelay, repeating: .never)
    }

    private func runSettle() {
        settleArmed.withLock { $0 = false }
        let ids = pending.withLock { taken in defer { taken.removeAll() }; return taken }
        let atStart: Set<String> = startupLinks.withLock { links in defer { links = nil }; return links ?? [] }
        let found = ids.intersection(atStart)
        let live = ids.subtracting(atStart)
        if !found.isEmpty { finish(settle(found, true), startup: true) }
        if !live.isEmpty { finish(settle(live, false), startup: false) }
    }

    private func finish(_ result: LinkSettlement, startup: Bool) {
        let notices = LinkNotice.notices(for: result.settled, startup: startup)
        if !notices.isEmpty { notify(notices) }
        refreshWatches()
        if !result.retry.isEmpty {
            pending.withLock { $0.formUnion(result.retry) }
            scheduleSettle()
        }
        guard !result.replaced.isEmpty else { return }
        let replaced = result.replaced
        DispatchQueue.global(qos: .utility).async { [self] in
            let confirmed = confirm(replaced)
            queue.async { [self] in finish(confirmed, startup: false) }
        }
    }

    private func refreshWatches() {
        let wanted = Dictionary(catalog().activeLinks.filter(\.isPlaced).prefix(LinkRules.maxWatches).map { ($0.id, $0) }) { first, _ in first }
        var current = watches.withLock { $0 }
        for (id, watch) in current {
            guard let link = wanted[id], link.device == watch.device, link.inode == watch.inode, !watch.source.isCancelled else {
                watch.source.cancel()
                current[id] = nil
                continue
            }
        }
        for (id, link) in wanted where current[id] == nil {
            current[id] = open(link)
        }
        watches.withLock { $0 = current }
    }

    private func open(_ link: VaultLink) -> Watch? {
        guard let device = link.device, let inode = link.inode else { return nil }
        let path = paths.expand(link.path).path(percentEncoded: false)
        let descriptor = Darwin.open(path, O_EVTONLY | O_SYMLINK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFLNK, Int64(info.st_dev) == device,
              Int64(bitPattern: info.st_ino) == inode
        else {
            close(descriptor)
            return nil
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.delete, .rename, .link, .revoke], queue: queue
        )
        let linkID = link.id
        source.setEventHandler { [self, unowned source] in
            if !source.data.isDisjoint(with: [.delete, .revoke]) { source.cancel() }
            pending.withLock { _ = $0.insert(linkID) }
            scheduleSettle()
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return Watch(device: device, inode: inode, source: source)
    }
}
