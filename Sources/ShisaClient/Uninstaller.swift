import Darwin
import Foundation
import ShisaCore

/// The part of an uninstall that runs as the user.
struct Uninstaller {
    static let stopWaitSeconds = 15.0
    static let recordAttempts = 20

    let paths: VaultPaths
    let item: BackgroundItem
    let mountedPaths: () -> [String]
    let connect: VaultClient.Connector
    var skillEnvironment = ProcessInfo.processInfo.environment
    let out: (String) -> Void

    func run() throws {
        try unprotectAll()
        unregister()
        try confirmThatNothingIsProtected()
        removeMountPoint()
        removeHoldCopy()
        removeUserFolder()
        removeOldPlist()
        removeSkills()
    }

    func unprotectAll() throws {
        guard RestoredRecord.hasVault(paths) else {
            out("No vault: nothing to unprotect.")
            return
        }
        let client: any ControlClient
        do {
            client = try connect()
        } catch ClientError.daemonNotRunning where RestoredRecord.provesThatNothingIsProtected(paths) {
            out("An earlier uninstall made the protected files normal files again. The vault did not change after that.")
            return
        }
        defer { client.close() }
        try unprotectAll(client)
        try recordRestoredStore(client)
    }

    private func unprotectAll(_ client: any ControlClient) throws {
        let catalog = try client.catalog()
        guard Self.protectsFiles(catalog) else {
            out("No protected files to unprotect.")
            return
        }
        guard case .unprotected(let entries) = try client.call(.unprotect(selection: FileSelection(all: true))) else {
            throw ClientError.failure("unexpected reply to unprotect")
        }
        for folder in catalog.folders { out("Stopped watching \(folder.path)") }
        for entry in entries { out("Unprotected \(entry.displayPath)") }
    }

    private static func protectsFiles(_ catalog: Catalog) -> Bool {
        !catalog.folders.isEmpty || catalog.items.contains { $0.entry.file.state == .active && !$0.entry.links.isEmpty }
    }

    private func recordRestoredStore(_ client: any ControlClient) throws {
        for _ in 0..<Self.recordAttempts {
            let storeBeforeTheAnswer = RestoredRecord(store: paths.databaseFile)
            guard try !Self.protectsFiles(client.catalog()) else {
                throw ClientError.failure("a file or folder was protected during the uninstall. Nothing was removed. Uninstall again")
            }
            if let storeBeforeTheAnswer, storeBeforeTheAnswer == RestoredRecord(store: paths.databaseFile) {
                do {
                    return try storeBeforeTheAnswer.write(paths)
                } catch {
                    throw ClientError.failure("cannot record that the files are restored: \(describeVaultError(error)). Nothing was removed")
                }
            }
            usleep(100_000)
        }
        throw ClientError.failure("the vault changes all the time, so Shisa cannot confirm that all files are restored. Nothing was removed. Uninstall again")
    }

    private func confirmThatNothingIsProtected() throws {
        guard !RestoredRecord.provesThatNothingIsProtected(paths) else { return }
        let app = (item.app ?? item.layout.appPath) + "/" + AppBundle.appSuffix
        throw ClientError.failure("the vault changed while the daemon stopped, so a file can be protected again. The app was not removed. "
            + "Start the daemon with `\(ShellText.quoted(app)) --register`, then uninstall again")
    }

    func unregister() {
        guard item.app != nil else {
            out("This shisa is not in an app bundle: no background item to unregister.")
            return
        }
        switch item.unregister() {
        case .failure(let error):
            out("Warning: \(error.message)")
            return
        case .success:
            out("Unregistered the background item \(item.layout.agentLabel); the daemon stopped.")
        }
        let mountPath = MountInfo.resolvedPath(paths.mountPoint.deletingLastPathComponent()).map { $0 + "/" + paths.mountPoint.lastPathComponent }
        let deadline = Date().addingTimeInterval(Self.stopWaitSeconds)
        while item.isLoaded() || mountPath.map(mountedPaths().contains) == true, Date() < deadline { usleep(100_000) }
        guard let mountPath else { return }
        if mountedPaths().contains(mountPath) && Darwin.unmount(mountPath, 0) != 0 {
            out("Warning: the vault volume is still mounted at \(paths.tildePath(paths.mountPoint)); run `\(ShellText.command("umount", [mountPath]))`")
        } else {
            out("The vault volume is unmounted.")
        }
    }

    func removeMountPoint() {
        let folders = [paths.mountPoint, paths.mountPoint.deletingLastPathComponent()]
        guard folders.allSatisfy({ rmdir($0.path(percentEncoded: false)) == 0 }) else { return }
        out("Removed the empty folder \(paths.tildePath(folders[1])).")
    }

    func removeHoldCopy() {
        let folder = item.layout.holdFolder(home: paths.home.path(percentEncoded: false))
        guard FileStatusReader().status(folder) != nil else { return }
        for command in ModuleRegistration.unregistrationCommands(app: folder + "/" + InstallLayout.holdAppName) {
            _ = item.runner.run(command.executable, command.arguments)
        }
        do {
            try FileManager.default.removeItem(atPath: folder)
            out("Removed the hold copy of an update at \(ShellText.printable(folder)).")
        } catch {
            out("Warning: cannot remove the hold copy at \(ShellText.printable(folder)): \(error.localizedDescription)")
        }
    }

    func removeUserFolder() {
        let folder = item.layout.userFolder(home: paths.home.path(percentEncoded: false))
        let appDirectory = URL(filePath: folder, directoryHint: .isDirectory).standardizedFileURL
        if appDirectory == paths.supportDirectory.standardizedFileURL {
            removeAppState(in: folder)
            return
        }
        guard FileStatusReader().status(folder) != nil else { return }
        do {
            try FileManager.default.removeItem(atPath: folder)
            out("Removed the files of the app at \(ShellText.printable(folder)).")
        } catch {
            out("Warning: cannot remove the files of the app at \(ShellText.printable(folder)): \(error.localizedDescription)")
        }
    }

    private func removeAppState(in folder: String) {
        for name in ["app.lock", "last-accepted-manifest.json", "pending-manifest.json"] {
            let path = folder + "/" + name
            if unlink(path) == 0 {
                out("Removed the app state at \(ShellText.printable(path)).")
            } else if errno != ENOENT {
                let error = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                out("Warning: cannot remove the app state at \(ShellText.printable(path)): \(error.localizedDescription)")
            }
        }
    }

    func removeSkills() {
        for result in AgentSkills.current(paths: paths, environment: skillEnvironment).remove(agents: [], dryRun: false) {
            let folder = paths.tildePath(URL(filePath: result.target.folder))
            switch result.action {
            case .removed: out("Removed the agent skill \(folder).")
            case .failed: out("Warning: cannot remove the agent skill \(folder): \(result.message ?? "")")
            default: break
            }
        }
    }

    func removeOldPlist() {
        let plist = item.layout.oldAgentPlist(home: paths.home)
        guard FileManager.default.fileExists(atPath: plist.path(percentEncoded: false)) else { return }
        if item.isLoaded() { _ = item.bootOut() }
        if unlink(plist.path(percentEncoded: false)) == 0 {
            out("Removed the old LaunchAgent \(paths.tildePath(plist)).")
        } else {
            out("Warning: cannot remove \(paths.tildePath(plist)): \(String(cString: strerror(errno)))")
        }
    }
}
