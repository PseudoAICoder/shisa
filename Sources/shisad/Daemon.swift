import Darwin
import Dispatch
import Foundation
import ShisaApple
import ShisaControl
import os
import ShisaCore
import ShisaXPC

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
                let running = try VaultSession(context, module: module)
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
        let nativeCheck = VaultStartup.nativeEvidence(for: check)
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
