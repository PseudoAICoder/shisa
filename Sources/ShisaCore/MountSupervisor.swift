import Darwin
import Foundation
import Synchronization

/// Whether macOS knows our FSKit module and selected the right copy of it (`ModuleRegistration`). The election marks
/// of `pluginkit` do not show whether the user turned the module on in System Settings, and `FSClient` does not list a
/// module outside the system folders, so only a mount attempt shows whether the module is on.
public enum FileSystemModuleState: String, Equatable, Sendable {
    case registered
    case notRegistered = "not_registered"
    case wrongCopy = "wrong_copy"

    /// What it means that the module is off, with the vault still mounted or not.
    public static func offEffect(mounted: Bool) -> String {
        mounted ? "Protected files still open now, but not after the next restart of Shisa or of this Mac." : "Protected files cannot be read."
    }

    public static var offTitle: String { "\(BuildIdentity.current.fileSystemDisplayName) is off" }

    public static var turnOnAdvice: String {
        "Turn on \(settingsPath)"
    }

    /// Where the user turns the module on, as a path through System Settings.
    public static var settingsPath: String {
        settingsPath(for: .current)
    }

    private static func settingsPath(for identity: BuildIdentity) -> String {
        "\"\(identity.fileSystemDisplayName)\" in System Settings > General > Login Items & Extensions > File System Extensions"
    }

    static func registrationAdvice(for identity: BuildIdentity) -> String {
        "Restart the Shisa daemon with `launchctl kickstart -k gui/\(getuid())/\(identity.daemon)`. Then turn on " + settingsPath(for: identity)
    }

    public var advice: String {
        switch self {
        case .registered:
            return Self.turnOnAdvice
        case .notRegistered:
            return Self.registrationAdvice(for: .current)
        case .wrongCopy:
            return "FSKit runs a copy of the module outside the daemon's own bundle; `shisa doctor` names the copy and how to remove it"
        }
    }
}

public enum MountAttempt: Equatable, Sendable {
    case mounted
    case failed(String, fileSystemOff: Bool = false)
}

public enum SwitchCheck: Equatable, Sendable {
    case on
    case off(String)
    /// The volume went away just before the check, and the check mounted it.
    case mountedAgain
    /// The check itself failed, so it says nothing about the switch.
    case unknown
}

/// The system calls that `MountSupervisor` needs, so tests can use a fake.
public protocol VolumeMounter: Sendable {
    var mountPath: String { get }
    func isMounted() -> Bool
    func mount() -> MountAttempt
    func unmount() -> Int32
    func moduleState() -> FileSystemModuleState
    /// While the volume is mounted: whether macOS would mount it again. macOS keeps the volume mounted when the user
    /// turns the module off, and tells nobody.
    func checkSwitch() -> SwitchCheck
    /// Why `moduleState()` gave `.wrongCopy`: the module copy check with its detail and fix.
    func moduleCopyCheck() -> RuntimeCheck?
    /// The hold folder of an update (`InstallLayout.holdFolder`) when it exists, else nil.
    func updateHold() -> String?
}

extension VolumeMounter {
    public func moduleCopyCheck() -> RuntimeCheck? { nil }
    public func checkSwitch() -> SwitchCheck { .on }
    public func updateHold() -> String? { nil }
}

public enum VolumeState: Equatable, Sendable {
    case idle
    case mounted
    case moduleOff(FileSystemModuleState)
    case waitingForUpdate
    case mountFailed(String)
    case stopped
}

/// Keeps the vault volume mounted (install spec 6.5, 6.6): unmounts a stale volume at start, mounts only while
/// the module is registered, tries a failed mount again with backoff, and mounts again when the module process stops and macOS removes the volume.
/// While the volume is mounted, it asks every `switchCheckTicks` if the user turned the module off.
/// While an update holds a second copy of the module, it does not mount, so FSKit never runs the hold copy for the
/// vault; after `holdWaitLimitTicks` it mounts anyway, and the daemon refuses the hold copy if FSKit runs it.
/// `tick()` runs once a second on one queue.
public final class MountSupervisor: Sendable {
    public static let moduleCheckTicks = 10
    public static let switchCheckTicks = 5
    public static let maxRetryTicks = 30
    public static let holdWaitLimitTicks = 600
    public static let moduleOffFailures = 3

    enum OffReport {
        case stillMounted
        case notMounted
    }

    struct Progress {
        var state: VolumeState = .idle
        var waitTicks = 0
        var failures = 0
        var everMounted = false
        var moduleRefused = false
        var holdTicks = 0
        var offFailures = 0
        var offReport: OffReport?
        var switchTicks = 0
    }

    private let mounter: any VolumeMounter
    private let audit: AuditLog?
    private let log: @Sendable (String) -> Void
    private let moduleOff: @Sendable (_ mounted: Bool) -> Void
    private let moduleOn: @Sendable () -> Void
    private let progress = Mutex(Progress())

    public init(mounter: any VolumeMounter, audit: AuditLog?, log: @escaping @Sendable (String) -> Void = { _ in },
                moduleOff: @escaping @Sendable (_ mounted: Bool) -> Void = { _ in }, moduleOn: @escaping @Sendable () -> Void = {}) {
        self.mounter = mounter
        self.audit = audit
        self.log = log
        self.moduleOff = moduleOff
        self.moduleOn = moduleOn
    }

    public var state: VolumeState {
        progress.withLock { $0.state }
    }

    /// The user turned the module off in System Settings. The volume can still be mounted.
    public var isModuleOff: Bool {
        progress.withLock { $0.offReport != nil }
    }

    /// Removes a volume left at the mount point by an earlier daemon. Returns false when it does not go away.
    public func removeStale(timeout: TimeInterval) -> Bool {
        guard mounter.isMounted() else { return true }
        log("unmounting a stale volume at \(mounter.mountPath)")
        let result = mounter.unmount()
        let deadline = Date().addingTimeInterval(timeout)
        while mounter.isMounted() {
            if Date() >= deadline {
                log("the stale volume did not go away (errno \(result))")
                return false
            }
            usleep(20_000)
        }
        return true
    }

    /// The daemon refused the module process that FSKit runs (install spec 6.7): the next tick unmounts the
    /// volume and checks the module state before it mounts again.
    public func moduleRefused() {
        progress.withLock { $0.moduleRefused = true }
    }

    public func tick() {
        let refused = progress.withLock { progress -> Bool in
            defer { progress.moduleRefused = false }
            return progress.moduleRefused && progress.state != .stopped
        }
        if refused {
            unmountRefusedModule()
            return
        }
        let current = progress.withLock { progress -> Progress? in
            guard progress.state != .stopped else { return nil }
            if progress.waitTicks > 0 {
                progress.waitTicks -= 1
                if progress.state != .mounted { return nil }
            }
            return progress
        }
        guard let current else { return }
        if mounter.isMounted() {
            if current.state != .mounted { settle(.mounted) }
            checkSwitch()
            return
        }
        if current.state == .mounted {
            noteLost()
        }
        if waitForUpdate() { return }
        let module = mounter.moduleState()
        guard module == .registered else {
            if current.state != .moduleOff(module) {
                var fields: [String: JSONValue] = ["state": .string(module.rawValue)]
                let check = module == .wrongCopy ? mounter.moduleCopyCheck() : nil
                if let check { fields["detail"] = .string(check.detail) }
                audit?.record(.moduleOff, fields)
                log("not mounting: the file system module is \(module.rawValue). \(check?.summary ?? module.advice)")
            }
            settle(.moduleOff(module), waitTicks: Self.moduleCheckTicks)
            return
        }
        switch mounter.mount() {
        case .mounted:
            noteMounted(again: current.everMounted)
        case .failed(let reason, let fileSystemOff):
            let failures = progress.withLock { progress -> Int in
                progress.failures += 1
                return progress.failures
            }
            noteModule(offReason: fileSystemOff ? reason : nil, mounted: false)
            if failures == 1 {
                audit?.record(.mountFailed, ["mount": .string(mounter.mountPath), "reason": .string(reason)])
            }
            log("mount failed (\(failures)): \(reason). If the file system module is off: \(FileSystemModuleState.turnOnAdvice)")
            settle(.mountFailed(reason), waitTicks: min(1 << min(failures - 1, 5), Self.maxRetryTicks))
        }
    }

    /// Stops mounting again and unmounts the volume. Returns the unmount errno, or 0.
    @discardableResult
    public func stop() -> Int32 {
        progress.withLock { $0.state = .stopped }
        guard mounter.isMounted() else { return 0 }
        return mounter.unmount()
    }

    private func checkSwitch() {
        let due = progress.withLock { progress -> Bool in
            progress.switchTicks += 1
            guard progress.switchTicks >= Self.switchCheckTicks || progress.offFailures > 0 && progress.offReport == nil else { return false }
            progress.switchTicks = 0
            return true
        }
        guard due else { return }
        switch mounter.checkSwitch() {
        case .on:
            noteModule(offReason: nil, mounted: true)
        case .off(let reason):
            noteModule(offReason: reason, mounted: true)
        case .mountedAgain:
            noteLost()
            noteMounted(again: true)
        case .unknown:
            break
        }
    }

    private func noteLost() {
        audit?.record(.volumeLost, ["mount": .string(mounter.mountPath)])
        log("the volume at \(mounter.mountPath) went away; mounting again")
    }

    private func noteMounted(again: Bool) {
        audit?.record(.volumeMount, ["mount": .string(mounter.mountPath), "again": .bool(again)])
        log("mounted at \(mounter.mountPath)")
        settle(.mounted)
        noteModuleOn()
    }

    private func noteModule(offReason: String?, mounted: Bool) {
        guard let offReason else {
            progress.withLock { $0.offFailures = 0 }
            noteModuleOn()
            return
        }
        let report: OffReport = mounted ? .stillMounted : .notMounted
        let notify = progress.withLock { progress -> Bool in
            progress.offFailures += 1
            guard progress.offFailures >= Self.moduleOffFailures, progress.offReport != report else { return false }
            progress.offReport = report
            return true
        }
        guard notify else { return }
        audit?.record(.moduleTurnedOff, ["mount": .string(mounter.mountPath), "mounted": .bool(mounted), "reason": .string(offReason)])
        log("the user or macOS turned the file system module off" + (mounted ? "; the volume stays mounted until it is unmounted" : ""))
        moduleOff(mounted)
    }

    private func noteModuleOn() {
        let wasOff = progress.withLock { progress -> Bool in
            defer { progress.offReport = nil }
            return progress.offReport != nil
        }
        guard wasOff else { return }
        audit?.record(.moduleTurnedOn, ["mount": .string(mounter.mountPath)])
        log("the file system module is on again")
        moduleOn()
    }

    private func waitForUpdate() -> Bool {
        let hold = mounter.updateHold()
        let ticks = progress.withLock { progress -> Int in
            if hold == nil {
                defer { progress.holdTicks = 0 }
                return -progress.holdTicks
            }
            progress.holdTicks += 1
            return progress.holdTicks
        }
        guard let hold else {
            if ticks < 0 { log("the update removed its hold copy after \(-ticks) s; mounting") }
            return false
        }
        if ticks == 1 {
            audit?.record(.updateHoldWait, ["hold": .string(hold)])
            log("not mounting while an update holds a copy of the file system module at \(hold); waiting until the update removes it")
        }
        if ticks <= Self.holdWaitLimitTicks {
            settle(.waitingForUpdate)
            return true
        }
        if ticks == Self.holdWaitLimitTicks + 1 {
            audit?.record(.updateHoldTimeout, ["hold": .string(hold), "seconds": .number(Double(Self.holdWaitLimitTicks))])
            log("the hold copy at \(hold) is still there after \(Self.holdWaitLimitTicks) s; mounting anyway. "
                + "If FSKit runs the hold copy, the daemon refuses it; `shisa doctor` shows how to remove it")
        }
        return false
    }

    private func unmountRefusedModule() {
        settle(.moduleOff(.wrongCopy), waitTicks: Self.moduleCheckTicks)
        guard mounter.isMounted() else { return }
        let result = mounter.unmount()
        log("unmounted \(mounter.mountPath): the daemon refused the module copy that FSKit runs" + (result == 0 ? "" : " (errno \(result))"))
    }

    private func settle(_ state: VolumeState, waitTicks: Int = 0) {
        progress.withLock { progress in
            guard progress.state != .stopped else { return }
            progress.state = state
            progress.waitTicks = waitTicks
            if state == .mounted {
                progress.everMounted = true
                progress.failures = 0
                progress.offFailures = 0
                progress.switchTicks = 0
            }
        }
    }
}
