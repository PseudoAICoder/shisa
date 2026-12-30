import CryptoKit
import Darwin
import Dispatch
import Foundation
import ShisaApple
import ShisaControl
import os
import ShisaCore
import ShisaXPC
import Synchronization

struct StartupError: Error, CustomStringConvertible {
    let description: String
}

let daemonLogger = Logger(subsystem: BuildIdentity.current.daemon, category: "daemon")

func daemonLog(_ message: String) {
    FileHandle.standardError.write(Data("shisad: \(message)\n".utf8))
    daemonLogger.notice("\(message, privacy: .public)")
}

public enum Daemon {
    static let unmountTimeout: TimeInterval = 60

    static let lockedRetrySeconds: TimeInterval = 60

    public static func run() -> Int32 {
        do {
            try MemoryStartup.prepareForDaemon()
            #if DEBUG
            if let status = TestKeychainItems.run(CommandLine.arguments) { return status }
            #endif
            let environment = ProcessInfo.processInfo.environment
            guard let home = environment["HOME"], home.hasPrefix("/") else {
                throw StartupError(description: "HOME must be an absolute path")
            }
            let paths = VaultPaths(home: URL(filePath: home, directoryHint: .isDirectory))
            let audit = AuditLog(url: paths.auditLog)
            let checks = StartupChecks().run(home: paths.home)
            if checks.contains(where: { $0.outcome == .exit }) {
                StartupChecks.report(checks, audit: audit) { Presenters.showBeforeExit($0, environment: environment) }
                daemonLog("stopping: the daemon's own code check failed")
                return 1
            }
            let context = try DaemonContext.start(paths: paths, environment: environment, audit: audit, checks: checks.map(\.result))
            defer { context.stop() }
            StartupChecks.report(checks, audit: audit, show: context.events.report)
            if let blocking = checks.first(where: \.blocksMount) { failClosed(blocking, context) }
            return try serve(context)
        } catch {
            daemonLog("refusing to start: \(describeVaultError(error))")
            return 1
        }
    }

    /// Opens the vault and serves it. Starts again when a vault was made, when it was replaced, and when the keychain was
    /// locked.
    static func serve(_ context: DaemonContext) throws -> Int32 {
        let paths = context.paths
        let module = FSKitModule(paths: paths)
        var reason = VaultOpenReason.start
        while true {
            if !FileManager.default.fileExists(atPath: paths.databaseFile.path(percentEncoded: false)) {
                waitForNewVault(context, module: module)
                reason = .created
            }
            do {
                try EpochSetup.prepare(context)
                let running = try Running(context, module: module)
                do {
                    try VaultInitializer.creationFinished(paths)
                } catch {
                    daemonLog("cannot remove the mark of a vault creation: \(describeVaultError(error))")
                }
                switch running.serve(opened: reason) {
                case .stopped(let status):
                    return status
                case .vaultReplaced:
                    reason = .replaced
                }
            } catch SecretItemError.lockedRetryAfterUnlock {
                context.close(.locked, reason: .locked)
                daemonLog("the keychain is locked; not mounting until the screen is unlocked")
                ScreenUnlock.wait(timeout: lockedRetrySeconds)
            } catch let failure as RuntimeCheckFailure {
                StartupChecks.report([failure.check], audit: context.audit, show: context.events.report)
                failClosed(failure.check, context)
            }
        }
    }

    static func waitForNewVault(_ context: DaemonContext, module: FSKitModule) {
        let setup = VaultSetupHandler(paths: context.paths, factory: DeviceKeyFactories.current(environment: context.environment),
                                      audit: context.audit, checks: context.handler.checks, vaultCreated: context.handler.vaultChanged)
        context.handler.replace(setup)
        context.events.report(.vaultClosed(.noVault))
        daemonLog("no vault yet; waiting for `shisa init`")
        MainRunLoop.run {
            let moduleQueue = DispatchQueue(label: "shisad.module-registration")
            let watch = DispatchSource.makeTimerSource(queue: moduleQueue)
            watch.schedule(deadline: .now(), repeating: .seconds(MountSupervisor.moduleCheckTicks), leeway: .milliseconds(100))
            watch.setEventHandler {
                if module.updateHold() == nil { _ = module.registration() }
            }
            watch.resume()
            setup.waitUntilCreated()
            watch.cancel()
            moduleQueue.sync {}
        }
        daemonLog("created the vault")
    }

    /// Keeps the vault closed after a failed check (install spec 11): no volume, so each link resolves to
    /// nothing, and each request gets the reason and the fix. Waits until launchd stops the daemon.
    static func failClosed(_ check: RuntimeCheck, _ context: DaemonContext) -> Never {
        let retryable = check == RuntimeChecks.integrityKeyUnavailable || check == RuntimeChecks.keychainUnavailable
        let nativeCheck = check.id == .vaultEpoch || retryable ? check : nil
        context.handler.replace(UnavailableHandler(.closed(check), checks: context.handler.checks, nativeCheck: nativeCheck))
        context.events.report(.vaultClosed(.checkFailed, check: check))
        let paths = context.paths
        if let parent = MountTable.resolvedPath(paths.mountPoint.deletingLastPathComponent()) {
            let mountPath = parent + "/" + paths.mountPoint.lastPathComponent
            if MountTable.isMounted(mountPath) {
                daemonLog("unmounting the volume at \(mountPath): the vault stays closed")
                _ = MountTable.unmountForcingIfBusy(mountPath)
            }
        }
        daemonLog("the vault stays closed until the failed check passes at the next start")
        while true { MainRunLoop.run { _ = pause() } }
    }
}

/// What the daemon has from its start to its end, whatever the state of the vault.
struct DaemonContext: Sendable {
    let paths: VaultPaths
    let environment: [String: String]
    let audit: AuditLog
    let events: EventHub
    let handler: DaemonHandler
    let control: XPCControlListener

    static func start(paths: VaultPaths, environment: [String: String], audit: AuditLog, checks: [CheckResult]) throws -> DaemonContext {
        let events = try EventHub(paths: paths, reservationFailed: {
            daemonLog("no event IDs are available")
        }) { event in
            daemonLog("the event \(event.id) (\(event.kind.rawValue)) was not shown to the user")
        }
        events.setPresenters(Presenters.current(app: events.app, environment: environment))
        ScreenLockWatch.start { events.screenLocked($0) }
        let handler = DaemonHandler(events: events, UnavailableHandler(.starting, checks: checks), checks: checks)
        let endpoint = try ControlEndpoint.forDaemon(environment: environment)
        let control = XPCControlListener(service: .machService(endpoint.serviceName), admission: endpoint.admission, handler: handler, report: { event in
            daemonLog(event.description)
            if case .listenerFailed = event { kill(getpid(), SIGTERM) }
        })
        control.start()
        return DaemonContext(paths: paths, environment: environment, audit: audit, events: events, handler: handler, control: control)
    }

    /// Answers requests with the state `vault` while the vault is closed.
    func close(_ vault: VaultStatus, reason: VaultCloseReason) {
        handler.replace(UnavailableHandler(vault, checks: handler.checks))
        events.report(.vaultClosed(reason))
    }

    func stop() {
        events.flush()
        control.stop()
    }
}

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

final class Running: Sendable {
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
        let (secrets, database, integrityKey) = try Self.checkedSecrets {
            let secrets = VaultSecretsSetup.make(environment: environment)
            let integrityKey = try secrets.integrityKey()
            let database = try VaultDatabase.open(at: paths.databaseFile, integrityKey: integrityKey) { failure in
                audit.record(.integrityFailure, ["table": .string(failure.table), "key": .string(failure.key)])
                daemonLog("integrity failure: \(failure.table) row \(failure.key) is treated as absent")
            }
            return (secrets, database, integrityKey)
        }
        let epoch = RuntimeChecks.storeEpoch(bundle: KeychainConfiguration.securityEpoch, store: database.epoch)
        guard !epoch.blocksMount else { throw RuntimeCheckFailure(check: epoch) }
        let recipients = database.recipients
        let approval = try Self.checkedSecrets {
            try ApprovalSetup.make(environment: environment, secrets: secrets, recipients: recipients)
        }
        try Self.checkedSecrets { try secrets.upgradeIntegrityKey(matching: integrityKey) }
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

    /// Runs `body`, which reads the keychain items or checks the store's MACs; a failure other than a locked
    /// keychain keeps the vault closed (install spec 7.3, 11).
    static func checkedSecrets<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch SecretItemError.lockedRetryAfterUnlock {
            throw SecretItemError.lockedRetryAfterUnlock
        } catch SecretItemError.unexpected {
            throw RuntimeCheckFailure(check: RuntimeChecks.keychainUnavailable)
        } catch let error as SecretItemError {
            throw RuntimeCheckFailure(check: RuntimeChecks.secrets(failure: describeVaultError(error)))
        } catch DeviceKeyError.integrityKeyUnavailable {
            throw RuntimeCheckFailure(check: RuntimeChecks.integrityKeyUnavailable)
        } catch let error as DeviceKeyError where error == .publicKeyMismatch || error.isUnreadableBlob {
            throw RuntimeCheckFailure(check: RuntimeChecks.secrets(failure: describeVaultError(error)))
        } catch let error as VaultDatabaseError where error.isIntegrityFailure {
            throw RuntimeCheckFailure(check: RuntimeChecks.secrets(failure: describeVaultError(error)))
        }
    }

    func serve(opened reason: VaultOpenReason) -> ServeResult {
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
        gate.shutdown()
        for ended in grants.endAll(reason: .daemonStop) {
            recordEnd(ended)
        }
        controlHandler.backups.stop()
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
