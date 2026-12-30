import Darwin
import Dispatch
import Foundation
import ShisaApple
import ShisaControl
import ShisaCore
import ShisaXPC
import Synchronization

enum ServeResult: Sendable, Equatable {
    case stopped(Int32)
    /// The vault had no entry and got new keys. The daemon must open the new one.
    case vaultReplaced
}

/// Why the daemon must stop serving the vault that it has open. A stop of the daemon wins over a new vault.
final class ServeEnd: Sendable {
    enum Cause: Sendable {
        case stop
        case vaultReplaced
    }

    private let causes = Mutex<[Cause]>([])
    private let ended = DispatchSemaphore(value: 0)

    func end(_ cause: Cause) {
        causes.withLock { $0.append(cause) }
        ended.signal()
    }

    var cause: Cause { causes.withLock { $0.contains(.stop) || $0.isEmpty ? .stop : .vaultReplaced } }

    func wait() {
        ended.wait()
    }
}

final class VaultSession: Sendable {
    let paths: VaultPaths
    let store: VaultStore
    let mountPath: String
    let audit: AuditLog
    let grants: GrantTable
    let gate: Gate
    let volume: VaultVolume
    let context: DaemonContext
    let events: EventHub
    let controlHandler: ControlHandler
    let watchedParent: pid_t?
    let approvalMode: String
    let sessionEvents: SessionEventHandler
    let linkEventWatcher: LinkEventWatcher
    let folderWatcher: FolderWatcher
    let secondsSinceLinkCheck = Mutex(Int.max)
    let moduleService: ModuleService
    let moduleChannel: ModuleChannel
    let supervisor: MountSupervisor
    let end: ServeEnd
    private let stopped = Mutex(false)

    init(_ context: DaemonContext, module: FSKitModule) throws {
        self.context = context
        let paths = context.paths
        let environment = context.environment
        let audit = context.audit
        let events = context.events
        self.paths = paths
        self.events = events
        let end = ServeEnd()
        self.end = end
        let config = try Config.load(from: paths.configFile)
        self.audit = audit
        let (database, approval) = try VaultStartup.open(context)
        watchedParent = approval.watchedParent
        approvalMode = approval.modeName
        let store = VaultStore(paths: paths, database: database)
        self.store = store
        let repaired = try store.repair()
        if !repaired.isEmpty {
            daemonLog("startup repair: completed \(repaired.completed.count) links, discarded \(repaired.discarded.count) files, "
                + "removed \(repaired.removedFiles.count) temporary files")
        }
        let catalog = try database.catalog()

        try FileIO.ensureDirectory(paths.mountPoint.deletingLastPathComponent())
        guard let parent = MountTable.resolvedPath(paths.mountPoint.deletingLastPathComponent()) else {
            throw StartupError(description: "cannot resolve the mount point's parent")
        }
        mountPath = parent + "/" + paths.mountPoint.lastPathComponent

        grants = GrantTable(coolOffSeconds: config.denyCooloffSeconds)
        let unlocker = SerialUnlocker(approval.unlocker) { ScreenSession.isLocked }
        gate = Gate(
            grants: grants,
            unlocker: unlocker,
            audit: audit,
            ownerUID: getuid(),
            settings: GateSettings(config: config),
            events: events
        ) { id in
            try database.document(fileID: id)
        }
        volume = VaultVolume(paths: paths, catalog: catalog, grants: grants, gate: gate)
        let volume = volume
        sessionEvents = SessionEventHandler(grants: grants, audit: audit) { id in
            volume.catalog.displayPath(fileID: id)
        }
        let mountedPath = mountPath
        let moduleCopies = ModuleCopyGuard()
        let supervisor = MountSupervisor(
            mounter: FSKitMounter(mountPath: mountPath, vaultFolder: paths.supportDirectory.path(percentEncoded: false),
                                  copies: moduleCopies, module: module),
            audit: audit,
            log: { daemonLog($0) },
            moduleOff: { events.report(.fileSystemOff(mounted: $0)) },
            moduleOn: { events.report(.fileSystemOn()) }
        )
        self.supervisor = supervisor
        controlHandler = ControlHandler(
            paths: paths, store: store, volume: volume, grants: grants, gate: gate, unlocker: unlocker,
            audit: audit, config: config, mounted: { MountTable.isMounted(mountedPath) },
            fileSystemOff: { supervisor.isModuleOff }, log: { daemonLog($0) },
            checks: { [checks = context.handler.checks] in checks }, moduleCopyCheck: { moduleCopies.statusCheck },
            initializer: VaultInitializer(paths: paths, factory: DeviceKeyFactories.current(environment: environment)),
            vaultClosed: context.handler.vaultChanged, vaultReplaced: { end.end(.vaultReplaced) }
        )
        let controlHandler = controlHandler
        try controlHandler.recordMovedLinks()
        controlHandler.backups.start()
        let linkEventWatcher = LinkEventWatcher(paths: paths, catalog: { volume.catalog }, settle: { ids, startup in
            controlHandler.settleLinks(ids, startup: startup)
        }, confirm: { controlHandler.confirmReplacements($0) }, notify: { $0.forEach { events.report(.linksSettled($0)) } })
        self.linkEventWatcher = linkEventWatcher
        controlHandler.observeLinkChanges { [weak linkEventWatcher] in linkEventWatcher?.linksChanged() }
        let folderWatcher = FolderWatcher(paths: paths, events: events, folders: { volume.catalog.folders },
                                          scan: { controlHandler.scanWatchedFolders() }, review: { linkEventWatcher.review($0) },
                                          confirm: { controlHandler.confirmIntake() }, nextAsk: { controlHandler.nextIntakeAsk() })
        self.folderWatcher = folderWatcher
        controlHandler.observeFolderChanges { [weak folderWatcher] in folderWatcher?.foldersChanged() }
        moduleService = ModuleService(volume: volume, audit: audit, ownerUID: getuid())
        let moduleChannel = ModuleChannel(
            module: moduleService, daemonApp: module.ownApp,
            copies: moduleCopies, audit: audit, refused: { supervisor.moduleRefused() }
        )
        self.moduleChannel = moduleChannel
        grants.observeEnds { [weak moduleChannel, weak volume] ended in
            guard let volume else { return }
            moduleChannel?.broadcast(.grantsEnded(fileIDs: ended.map(\.fileID), generations: ended.map(\.generation)))
            events.report(ended: ended, path: { volume.catalog.displayPath(fileID: $0) })
        }
        grants.observeStarts { [weak volume] started in
            guard let volume else { return }
            events.report(started: started, path: { volume.catalog.displayPath(fileID: $0) })
        }
        for problem in LinkCheck.problems(volume.catalog, paths: paths) {
            daemonLog("link problem: \(problem.path) \(problem.kind.rawValue)")
        }
    }

    func serve(opened reason: VaultOpenReason) -> ServeResult {
        defer { beginShutdown() }
        for handled in [SIGHUP, SIGTERM, SIGINT] { signal(handled, SIG_IGN) }
        let queue = DispatchQueue(label: "shisad.control")
        var sources: [any DispatchSourceProtocol] = []
        sources.append(signalSource(SIGHUP, queue: queue) { [controlHandler] in try? controlHandler.reload() })
        for stop in [SIGTERM, SIGINT] {
            sources.append(signalSource(stop, queue: queue) { [self] in stopServing() })
        }
        sources.append(expiryTimer(queue: queue))
        let session = SessionMonitor(queue: queue) { [self] event in
            let ended = sessionEvents.handle(event)
            daemonLog("\(event.rawValue): ended \(ended.count) grants")
        }
        if let watchedParent {
            let parent = DispatchSource.makeProcessSource(identifier: watchedParent, eventMask: .exit, queue: queue)
            parent.setEventHandler { kill(getpid(), SIGTERM) }
            parent.resume()
            sources.append(parent)
            if watchedParent == 1 || kill(watchedParent, 0) != 0 { kill(getpid(), SIGTERM) }
        }
        defer {
            for handled in [SIGHUP, SIGTERM, SIGINT] { signal(handled, SIG_DFL) }
            session.cancel()
            sources.forEach { $0.cancel() }
        }

        guard supervisor.removeStale(timeout: Daemon.unmountTimeout) else { return .stopped(1) }
        do {
            try FileIO.ensureDirectory(paths.mountPoint)
        } catch {
            daemonLog("cannot prepare the mount point: \(error)")
            return .stopped(1)
        }
        context.control.replaceSideChannel(moduleChannel)
        defer { context.control.replaceSideChannel(nil) }
        context.handler.replace(controlHandler)
        defer { context.handler.vaultChanged() }
        events.report(.vaultOpened(reason))
        folderWatcher.start()
        defer { folderWatcher.stop() }
        linkEventWatcher.start()
        defer { linkEventWatcher.stop() }
        let center = DistributedNotificationCenter.default()
        let unlock = center.addObserver(forName: ScreenUnlock.unlockedNotification, object: nil, queue: nil) { [self] _ in
            folderWatcher.rescan()
            linkEventWatcher.enqueueUnsettled()
        }
        defer { center.removeObserver(unlock) }
        return MainRunLoop.run { [self] in mountAndServe() }
    }

    func mountAndServe() -> ServeResult {
        audit.record(.daemonStart, ["pid": .number(Double(getpid())), "mode": .string(approvalMode),
                                    "gate_mode": .string(gate.settings.mode.rawValue)])
        daemonLog("serving \(mountPath), gate mode \(gate.settings.mode.rawValue), \(volume.catalog.activeLinks.count) links")
        let mountQueue = DispatchQueue(label: "shisad.mount")
        let watch = DispatchSource.makeTimerSource(queue: mountQueue)
        watch.schedule(deadline: .now(), repeating: 1, leeway: .milliseconds(100))
        watch.setEventHandler { [self] in supervisor.tick() }
        watch.resume()
        end.wait()
        if end.cause == .vaultReplaced { beginShutdown() }
        mountQueue.sync { watch.cancel() }
        supervisor.stop()

        var clean = true
        if !MountTable.waitUntilUnmounted(mountPath, timeout: Daemon.unmountTimeout) {
            daemonLog("the mount at \(mountPath) did not go away")
            clean = false
        } else {
            chmod(paths.mountPoint.path(percentEncoded: false), 0o500)
        }
        guard end.cause == .stop else {
            events.report(.vaultClosed(.replaced))
            daemonLog("closed the replaced vault")
            return .vaultReplaced
        }
        audit.record(.daemonStop, ["pid": .number(Double(getpid()))])
        events.report(.vaultClosed(.daemonStop))
        daemonLog("stopped")
        return .stopped(clean ? 0 : 1)
    }

    func stopServing() {
        beginShutdown()
        let result = supervisor.stop()
        if result != 0 && MountTable.isMounted(mountPath) { daemonLog("unmount on stop: errno \(result)") }
        end.end(.stop)
    }

    func beginShutdown() {
        stopped.withLock { stopped in
            guard !stopped else { return }
            gate.shutdown().forEach(recordEnd)
            controlHandler.backups.stop()
            stopped = true
        }
    }

    func recordEnd(_ ended: EndedGrant) {
        audit.record(.grantEnd, file: volume.catalog.displayPath(fileID: ended.fileID), ["reason": .string(ended.reason.rawValue), "source": .string(ended.source.rawValue)])
    }

    private func dueForLinkCheck() -> Bool {
        let interval = controlHandler.linkCheckSeconds
        return secondsSinceLinkCheck.withLock { elapsed in
            elapsed = elapsed == Int.max ? interval : elapsed + 1
            guard elapsed >= interval else { return false }
            elapsed = 0
            return true
        }
    }

    private func signalSource(_ number: Int32, queue: DispatchQueue, handler: @escaping @Sendable () -> Void) -> any DispatchSourceSignal {
        let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
        source.setEventHandler(handler: handler)
        source.resume()
        return source
    }

    private func expiryTimer(queue: DispatchQueue) -> any DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        timer.setEventHandler { [self] in
            for ended in grants.takeExpired() { recordEnd(ended) }
            if dueForLinkCheck() {
                folderWatcher.rescan()
                linkEventWatcher.enqueueUnsettled()
            }
        }
        timer.resume()
        return timer
    }
}
