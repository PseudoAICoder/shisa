import Darwin
import Foundation
import ShisaCore

/// Mounts the vault volume with our FSKit module (`MountCommand`).
struct FSKitMounter: VolumeMounter {
    let mountPath: String
    let vaultFolder: String
    let copies: ModuleCopyGuard
    let module: FSKitModule

    func isMounted() -> Bool {
        MountTable.isMounted(mountPath)
    }

    func mount() -> MountAttempt {
        let result = runMount()
        guard result.status == 0 else {
            let output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failed("mount exited with \(result.status): \(output)", fileSystemOff: MountCommand.showsModuleOff(output))
        }
        return isMounted() ? .mounted : .failed("mount returned 0 but nothing is mounted at \(mountPath)")
    }

    /// macOS checks the switch before it looks at the folder. With the module on, it refuses a second mount of the vault
    /// folder as busy, and nothing changes.
    func checkSwitch() -> SwitchCheck {
        let result = runMount()
        if result.status == 0 { return .mountedAgain }
        if [LimitedCommand.timedOut, LimitedCommand.notStarted].contains(result.status) { return .unknown }
        guard result.output.contains(MountCommand.moduleDisabledSign) else { return .on }
        return .off(result.output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func runMount() -> (status: Int32, output: String) {
        let command = MountCommand(source: vaultFolder, mountPoint: mountPath, fileSystem: module.layout.identity.fileSystemShortName)
        return runFSKitCommand(MountCommand.executable, command.arguments)
    }

    func unmount() -> Int32 {
        MountTable.unmountForcingIfBusy(mountPath)
    }

    func moduleState() -> FileSystemModuleState {
        module.registration().state(refused: copies.blocking())
    }

    func moduleCopyCheck() -> RuntimeCheck? {
        copies.blocking()?.check
    }

    func updateHold() -> String? {
        module.updateHold()
    }
}

struct FSKitModule: Sendable {
    let layout: InstallLayout
    let ownApp: String?
    let holdFolder: String
    private let release = HoldReleaseState()

    init(paths: VaultPaths) {
        layout = InstallLayout(flavor: paths.flavor)
        ownApp = InstallPlacement.current(layout: layout).app
        holdFolder = layout.holdFolder(home: paths.home.path(percentEncoded: false))
    }

    func updateHold() -> String? {
        if Self.exists(layout.legacyHoldFolder) { return layout.legacyHoldFolder }
        guard Self.exists(holdFolder) else { return nil }
        guard case .current(let started) = UpdateHoldMarker.verdict(layout: layout, hold: holdFolder) else {
            return release.removeWithoutMarker(registerInstalled: { _ = registration() }, remove: removeHold) ? holdFolder : nil
        }
        guard let ownApp else { return holdFolder }
        let installerRunning = InstallerProcesses.running(layout: layout, holdStarted: started)
        let step = release.step(installerRunning: installerRunning, installed: query().copy(app: ownApp),
                                now: ProcessInfo.processInfo.systemUptime)
        switch step {
        case .wait:
            return holdFolder
        case .registerInstalled:
            _ = registration()
            return holdFolder
        case .remove:
            removeHold()
            return holdFolder
        }
    }

    private func removeHold() {
        for command in ModuleRegistration.unregistrationCommands(app: holdFolder + "/" + InstallLayout.holdAppName) {
            _ = runFSKitCommand(command.executable, command.arguments)
        }
        try? FileManager.default.removeItem(atPath: holdFolder)
    }

    private static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    func registration() -> ModuleRegistration {
        guard let ownApp, FileManager.default.fileExists(atPath: ModuleRegistration.modulePath(app: ownApp)) else { return query() }
        return ModuleRegistration.ensure(app: ownApp, query: query) { _ = runFSKitCommand($0, $1) }.registration
    }

    private func query() -> ModuleRegistration {
        ModuleRegistration.query(bundleID: layout.identity.fileSystemModule) { runFSKitCommand(ModuleRegistration.pluginkit, $0).output }
    }
}

private func runFSKitCommand(_ executable: String, _ arguments: [String]) -> (status: Int32, output: String) {
    let result = LimitedCommand(executable: executable, arguments: arguments).run()
    return (result.status, result.output)
}

final class HoldReleaseState: @unchecked Sendable {
    private let lock = NSLock()
    private var release = HoldRelease()

    func removeWithoutMarker(registerInstalled: () -> Void, remove: () -> Void) -> Bool {
        lock.withLock { release.removeWithoutMarker(registerInstalled: registerInstalled, remove: remove) }
    }

    func step(installerRunning: Bool, installed: ModuleCopy?, now: TimeInterval) -> HoldRelease.Step {
        lock.withLock { release.step(installerRunning: installerRunning, installed: installed, now: now) }
    }
}
