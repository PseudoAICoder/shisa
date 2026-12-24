import Darwin
import Foundation
import ShisaCore
import ShisaTestSupport
import Synchronization
import Testing
@testable import ShisaClient
@testable import shisa

final class FakeRunner: CommandRunner {
    struct Call: Equatable {
        var executable: String
        var arguments: [String]
    }

    let calls = Mutex<[Call]>([])
    let loaded = Mutex(false)
    let replies = Mutex<[String: CommandResult]>([:])

    func run(_ executable: String, _ arguments: [String]) -> CommandResult {
        calls.withLock { $0.append(Call(executable: executable, arguments: arguments)) }
        let verb = arguments.first ?? ""
        if let reply = replies.withLock({ $0[verb] }) { return reply }
        switch verb {
        case "print": return CommandResult(status: loaded.withLock { $0 } ? 0 : 113, output: "")
        case "bootout": loaded.withLock { $0 = false }
        default: break
        }
        return CommandResult(status: 0, output: "")
    }

    var verbs: [String] { calls.withLock { $0.map { $0.arguments.first ?? "" } } }
}

struct FakeFiles: FileStatusProvider {
    var statuses: [String: FileStatus]
    var listing: [String: [String]] = [:]

    func status(_ path: String) -> FileStatus? { statuses[path] }
    func entries(under folder: String) -> [String]? { listing[folder] ?? [] }

    static func installed(_ layout: InstallLayout) -> FakeFiles {
        var statuses: [String: FileStatus] = [:]
        var folder = layout.appPath
        while true {
            statuses[folder] = FileStatus(owner: 0, mode: 0o755, kind: .directory)
            guard folder != "/" else { break }
            folder = (folder as NSString).deletingLastPathComponent
        }
        statuses[layout.cliLink] = FileStatus(owner: 0, mode: 0o755, kind: .symlink)
        statuses[layout.manualLink] = FileStatus(owner: 0, mode: 0o755, kind: .symlink)
        return FakeFiles(statuses: statuses)
    }
}

struct PassingValidator: CodeValidating {
    func checkBundle(at path: String, requirement: String) -> CodeValidity { .valid }
    func checkSelf(requirement: String) -> CodeValidity { .valid }
}

@Suite struct BackgroundItemTests {
    let layout = InstallLayout(flavor: .release)

    @Test func statusAndUnregisterRunTheAppExecutable() throws {
        let runner = FakeRunner()
        runner.replies.withLock { $0["--status"] = CommandResult(status: 1, output: "requiresApproval\n") }
        let item = BackgroundItem(layout: layout, app: layout.appPath, uid: 501, runner: runner)
        #expect(item.status() == "requiresApproval")
        #expect(runner.calls.withLock { $0.last } == FakeRunner.Call(executable: layout.appExecutable, arguments: ["--status"]))
        guard case .success = item.unregister() else {
            Issue.record("unregister failed")
            return
        }
        #expect(runner.calls.withLock { $0.last }?.arguments == ["--unregister"])
        runner.replies.withLock { $0["--unregister"] = CommandResult(status: 1, output: "unregister failed: Operation not permitted") }
        guard case .failure(let error) = item.unregister() else {
            Issue.record("a failed unregister was reported as done")
            return
        }
        #expect(error.message.contains("Operation not permitted"))
    }

    @Test func withoutAnAppThereIsNoStatusAndNoUnregister() {
        let runner = FakeRunner()
        let item = BackgroundItem(layout: layout, app: nil, uid: 501, runner: runner)
        #expect(item.status() == nil)
        guard case .failure = item.unregister() else {
            Issue.record("unregister without an app")
            return
        }
        #expect(runner.calls.withLock { $0.isEmpty })
    }

    @Test func loadedStateAndBootoutUseTheFlavorsLabel() {
        let runner = FakeRunner()
        let item = BackgroundItem(layout: InstallLayout(identity: .officialFixture(.debug)), app: nil, uid: 501, runner: runner)
        #expect(!item.isLoaded())
        runner.loaded.withLock { $0 = true }
        #expect(item.isLoaded())
        _ = item.bootOut()
        #expect(runner.calls.withLock { $0.last } == FakeRunner.Call(executable: "/bin/launchctl",
                                                                      arguments: ["bootout", "gui/501/tech.samma.apps.shisa.debug.daemon"]))
    }
}

@Suite struct UninstallerTests {
    @Test func withoutAVaultItUnregistersAndPrintsTheRootCommand() throws {
        let home = try TempHome()
        let runner = FakeRunner()
        let layout = InstallLayout()
        let item = BackgroundItem(layout: layout, app: layout.appPath, uid: getuid(), runner: runner)
        let lines = Mutex<[String]>([])
        let uninstaller = Uninstaller(paths: home.paths, item: item, mountedPaths: { [] }, connect: { throw ClientError.daemonNotRunning }, skillEnvironment: [:], out: { line in lines.withLock { $0.append(line) } })
        try uninstaller.run()
        let text = lines.withLock { $0.joined(separator: "\n") }
        #expect(text.contains("No vault: nothing to unprotect."))
        #expect(runner.calls.withLock { $0.contains { $0.arguments == ["--unregister"] } })
        #expect(text.contains("Unregistered the background item \(layout.agentLabel)"))
        #expect(!text.contains("sudo"), "the administrator step is not a part of the user step")
        #expect(UninstallText.rootStepLines(layout: layout).last == "  " + layout.rootRemovalCommand)
        #expect(UninstallText.vaultStaysLine(paths: home.paths).contains("vault.sqlite"))
        #expect(UninstallText.vaultStaysLine(paths: home.paths).contains("left in place"))
    }

    @Test(arguments: [false, true])
    func anEmptyMountPointIsRemovedAndAFolderWithFilesStays(hasFile: Bool) throws {
        let home = try TempHome()
        let mount = home.paths.mountPoint
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        if hasFile { try Data().write(to: mount.appending(path: "file")) }
        let item = BackgroundItem(layout: InstallLayout(), app: nil, uid: getuid(), runner: FakeRunner())
        Uninstaller(paths: home.paths, item: item, mountedPaths: { [] }, connect: { throw ClientError.daemonNotRunning }, skillEnvironment: [:], out: { _ in }).removeMountPoint()
        #expect(FileManager.default.fileExists(atPath: mount.deletingLastPathComponent().path(percentEncoded: false)) == hasFile)
    }

    @Test(arguments: [false, true])
    func theTestMountShowsIfTheModuleIsOnAndLeavesNothing(isOn: Bool) throws {
        let runner = FakeRunner()
        runner.replies.withLock { $0["-F"] = CommandResult(status: isOn ? 0 : 69, output: "") }
        let home = try TempHome()
        let probe = FileSystemProbe(runner: runner, parent: home.paths.home)
        #expect(probe.isOn() == isOn)
        let calls = runner.calls.withLock { $0 }
        #expect(calls.first?.executable == "/sbin/mount")
        let mountPoint = try #require(calls.first?.arguments.last)
        #expect(calls.dropFirst() == (isOn ? [FakeRunner.Call(executable: "/sbin/umount", arguments: ["-f", mountPoint])] : []))
        #expect(!FileManager.default.fileExists(atPath: URL(filePath: mountPoint).deletingLastPathComponent().path(percentEncoded: false)))
    }

    @Test func theTestMountDistinguishesASwitchThatIsOffFromAnotherFailure() throws {
        let runner = FakeRunner()
        let home = try TempHome()
        let probe = FileSystemProbe(runner: runner, parent: home.paths.home)
        let refused = "mount: Unable to invoke task"
        let otherError = "mount: Input/output error\n" + refused

        runner.replies.withLock { $0["-F"] = CommandResult(status: 69, output: "mount: Module is disabled!\n" + refused) }
        #expect(probe.probe() == .off)
        runner.replies.withLock { $0["-F"] = CommandResult(status: 69, output: refused + "\n") }
        #expect(probe.probe() == .off)
        runner.replies.withLock { $0["-F"] = CommandResult(status: 69, output: otherError) }
        #expect(probe.probe() == .unknown(otherError))
        runner.replies.withLock { $0["-F"] = CommandResult(status: LimitedCommand.timedOut, output: "mount did not end in 15 s") }
        #expect(probe.probe() == .unknown("mount did not end in 15 s"))
    }

    private final class BusyMount: CommandRunner {
        let busyUnmounts: Mutex<Int>

        init(busyUnmounts: Int) {
            self.busyUnmounts = Mutex(busyUnmounts)
        }

        func run(_ executable: String, _ arguments: [String]) -> CommandResult {
            let file = arguments.last! + "/busy"
            guard executable == "/sbin/umount" else {
                FileManager.default.createFile(atPath: file, contents: nil)
                return CommandResult(status: 0, output: "")
            }
            let isBusy = busyUnmounts.withLock { left in
                left -= 1
                return left >= 0
            }
            if !isBusy { unlink(file) }
            return CommandResult(status: isBusy ? 1 : 0, output: "")
        }
    }

    private func probeFolders(_ home: TempHome) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: home.paths.home.path(percentEncoded: false)).filter { $0.hasPrefix("shisa-probe-") }
    }

    @Test func aTestMountThatIsBusyForAMomentIsStillRemoved() throws {
        let home = try TempHome()
        let start = Date()
        #expect(FileSystemProbe(runner: BusyMount(busyUnmounts: 2), parent: home.paths.home).isOn())
        #expect(Date().timeIntervalSince(start) >= 0.4)
        #expect(try probeFolders(home).isEmpty)
    }

    @Test func aTestMountThatStaysIsStillAProofAndALaterTestRemovesIt() throws {
        let home = try TempHome()
        let stuck = BusyMount(busyUnmounts: 3)
        #expect(FileSystemProbe(runner: stuck, parent: home.paths.home).isOn())
        let left = try probeFolders(home)
        #expect(left.count == 1)
        #expect(FileSystemProbe(runner: stuck, parent: home.paths.home).isOn())
        #expect(try probeFolders(home) == left, "a new folder can belong to a probe that runs now")
        let later = FileSystemProbe(runner: stuck, parent: home.paths.home) { Date().addingTimeInterval(FileSystemProbe.leftoverAge + 1) }
        #expect(later.isOn())
        #expect(try probeFolders(home).isEmpty)
    }

    @Test func aTestMountThatHangsEndsAtTheLimit() throws {
        #expect(FileSystemProbe().runner is LimitedRunner)
        let start = Date()
        #expect(LimitedRunner(limit: 0.3).run("/bin/sleep", ["30"]).status == LimitedCommand.timedOut)
        #expect(Date().timeIntervalSince(start) < 10)
    }

    @Test func aLeftoverHoldCopyIsUnregisteredAndDeleted() throws {
        let home = try TempHome()
        let runner = FakeRunner()
        let layout = InstallLayout(identity: .officialFixture(.debug))
        let paths = VaultPaths(home: home.url, identity: layout.identity)
        let folder = layout.holdFolder(home: paths.home.path(percentEncoded: false))
        let holdApp = folder + "/" + InstallLayout.holdAppName
        try FileManager.default.createDirectory(atPath: holdApp + "/" + ModuleRegistration.bundleSuffix, withIntermediateDirectories: true)
        let item = BackgroundItem(layout: layout, app: nil, uid: getuid(), runner: runner)
        let lines = Mutex<[String]>([])
        try Uninstaller(paths: paths, item: item, mountedPaths: { [] }, connect: { throw ClientError.daemonNotRunning }, skillEnvironment: [:], out: { line in lines.withLock { $0.append(line) } }).run()
        #expect(!FileManager.default.fileExists(atPath: folder))
        #expect(!FileManager.default.fileExists(atPath: layout.userFolder(home: paths.home.path(percentEncoded: false))))
        let calls = runner.calls.withLock { $0 }
        for command in ModuleRegistration.unregistrationCommands(app: holdApp) {
            #expect(calls.contains(FakeRunner.Call(executable: command.executable, arguments: command.arguments)))
        }
        #expect(calls.contains(FakeRunner.Call(executable: "/usr/bin/pluginkit", arguments: ["-r", holdApp + "/" + ModuleRegistration.bundleSuffix])))
        #expect(lines.withLock { $0.contains { $0.hasPrefix("Removed the hold copy of an update") } })
    }

    @Test func anOldLaunchAgentPlistIsBootedOutAndRemoved() throws {
        let home = try TempHome()
        let runner = FakeRunner()
        runner.loaded.withLock { $0 = true }
        let layout = InstallLayout()
        let plist = layout.oldAgentPlist(home: home.paths.home)
        try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: plist)
        let item = BackgroundItem(layout: layout, app: nil, uid: getuid(), runner: runner)
        let lines = Mutex<[String]>([])
        try Uninstaller(paths: home.paths, item: item, mountedPaths: { [] }, connect: { throw ClientError.daemonNotRunning }, skillEnvironment: [:], out: { line in lines.withLock { $0.append(line) } }).run()
        #expect(!FileManager.default.fileExists(atPath: plist.path(percentEncoded: false)))
        #expect(runner.verbs == ["print", "bootout"])
        #expect(lines.withLock { $0.contains { $0.contains("no background item to unregister") } })
    }
}

@Suite struct DoctorInstallChecks {
    let layout = InstallLayout()

    @Test func installedBuildPassesTheInstallChecks() throws {
        let home = try TempHome()
        let runner = FakeRunner()
        runner.replies.withLock { $0["--status"] = CommandResult(status: 0, output: "enabled\n") }
        let checks = Doctor.runChecks(paths: home.paths, environment: .fake(
            layout: layout, placement: .installed(app: layout.appPath), files: FakeFiles.installed(layout), validator: PassingValidator(),
            pluginkit: { _ in "" }, leftovers: { [] }, mountedPaths: { [] }, probeDaemon: { .notRunning }, runner: runner
        ))
        for name in ["install location", "code signature", "background item", "old files"] {
            let check = try #require(checks.first { $0.name == name })
            #expect(check.status == .pass, "\(name): \(check.detail)")
        }
        let epoch = try #require(checks.first { $0.name == "security epoch" })
        #expect(epoch.status == .fail, "no Info.plist at the fake location")
    }

    @Test func aMovedReleaseCopyFailsAndADebugCopyWarns() {
        let release = InstallLayout(flavor: .release)
        let moved = DoctorCheck(RuntimeChecks.location(.elsewhere(app: "/Users/x/Shisa.app"), layout: release, files: FakeFiles(statuses: [:])))
        #expect(moved.status == .fail)
        let debug = InstallLayout(flavor: .debug)
        let buildCopy = DoctorCheck(RuntimeChecks.location(.elsewhere(app: "/repo/build/Shisa.app"), layout: debug, files: FakeFiles(statuses: [:])))
        #expect(buildCopy.status == .warn)
        #expect(buildCopy.detail.contains("not installed"))
    }

    @Test func commandLinkMustPointIntoTheBundle() {
        let installed = InstallPlacement.installed(app: layout.appPath)
        let files = FakeFiles.installed(layout)
        #expect(Doctor.cliLink(layout: layout, placement: installed, files: files, target: { _ in layout.cliInBundle }).status == .pass)
        let elsewhere = Doctor.cliLink(layout: layout, placement: installed, files: files, target: { _ in "/tmp/shisa" })
        #expect(elsewhere.status == .warn)
        #expect(elsewhere.detail.contains("points to /tmp/shisa"))
        var userOwned = files
        userOwned.statuses[layout.cliLink] = FileStatus(owner: 501, mode: 0o755, kind: .symlink)
        #expect(Doctor.cliLink(layout: layout, placement: installed, files: userOwned, target: { _ in layout.cliInBundle }).status == .warn)
        var plain = files
        plain.statuses[layout.cliLink] = FileStatus(owner: 0, mode: 0o755, kind: .file)
        #expect(Doctor.cliLink(layout: layout, placement: installed, files: plain, target: { _ in nil }).detail.contains("not a link"))
        #expect(Doctor.cliLink(layout: layout, placement: .noBundle(executable: "/x"), files: files).status == .pass)
    }

    @Test func manualLinkMustPointIntoTheBundle() {
        let installed = InstallPlacement.installed(app: layout.appPath)
        let files = FakeFiles.installed(layout)
        let good = Doctor.manualLink(layout: layout, placement: installed, files: files, target: { _ in layout.manualInBundle })
        #expect(good.status == .pass)
        #expect(good.name == "manual link")
        let elsewhere = Doctor.manualLink(layout: layout, placement: installed, files: files, target: { _ in "/tmp/shisa.1" })
        #expect(elsewhere.status == .warn)
        #expect(elsewhere.fix?.contains(layout.manualInBundle) == true)
        #expect(Doctor.manualLink(layout: layout, placement: installed, files: FakeFiles(statuses: [:]), target: { _ in nil }).status == .warn)
    }

    @Test func integrityComesFromTheDaemon() throws {
        #expect(Doctor.integrity(.serving()).status == .pass)
        let result = CheckResult(CheckReference(.integrity), status: .fail, detail: "The vault has a bad MAC.")
        let refused = Doctor.integrity(.refused("unrelated text", checks: [result]))
        #expect(Doctor.integrity(.refused("vault integrity")).status == .warn)
        #expect(refused.status == .fail)
        #expect(refused.detail.contains("bad MAC"))
        #expect(Doctor.integrity(.refused("the vault stays closed: install location: x")).status == .warn)
        #expect(Doctor.integrity(.notRunning).status == .warn)
        let home = try TempHome()
        #expect(Doctor.mount(paths: home.paths, mounted: [], closedByDaemon: true).fix?.contains("keeps the vault closed") == true)
        #expect(MacPlatformChecks().repair(for: CheckID.mount.result(.fail))?.contains("File System Extensions") == true)
        let closed = Doctor.daemon(.refused("the vault stays closed: install location: x"))
        #expect(closed.status == .fail)
        #expect(closed.detail.contains("install location"))
    }

    final class CodesignRunner: CommandRunner {
        let flags: String
        let entitlements: String

        init(flags: String, entitlements: String) {
            self.flags = flags
            self.entitlements = entitlements
        }

        func run(_ executable: String, _ arguments: [String]) -> CommandResult {
            CommandResult(status: 0, output: arguments.contains("--entitlements") ? entitlements : flags)
        }
    }

    static let runtimeFlags = "CodeDirectory v=20500 size=523 flags=0x10002(adhoc,runtime) hashes=5+7 location=embedded"
    static let plainFlags = "CodeDirectory v=20400 size=523 flags=0x2(adhoc) hashes=5+7 location=embedded"
    static let entitled = """
        Executable=/x
        <?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>com.apple.security.cs.disable-library-validation</key><true/></dict></plist>
        """

    @Test func signatureNeedsTheHardenedRuntimeAndLibraryValidation() {
        let bare = CodesignRunner(flags: Self.runtimeFlags, entitlements: "Executable=/x\n")
        #expect(Doctor.signature(.daemonSignature, path: "/p", runner: bare).status == .pass)
        #expect(Doctor.signatures(placement: .installed(app: layout.appPath), runner: bare).map(\.status) == [.pass, .pass])
        #expect(Doctor.signatures(placement: .noBundle(executable: "/x"), runner: bare).isEmpty)

        let noRuntime = CodesignRunner(flags: Self.plainFlags, entitlements: "Executable=/x\n")
        let missingRuntime = Doctor.signature(.cliSignature, path: "/p", runner: noRuntime)
        #expect(missingRuntime.status == .fail)
        #expect(missingRuntime.detail.contains("hardened runtime"))

        let entitled = CodesignRunner(flags: Self.runtimeFlags, entitlements: Self.entitled)
        let libraryValidationOff = Doctor.signature(.daemonSignature, path: "/p", runner: entitled)
        #expect(libraryValidationOff.status == .fail)
        #expect(libraryValidationOff.detail.contains("disable-library-validation"))
    }
}

extension DoctorEnvironment {
    static func fake(
        layout: InstallLayout = InstallLayout(), placement: InstallPlacement, files: any FileStatusProvider,
        validator: any CodeValidating = SecurityCodeValidator(), pluginkit: @escaping @Sendable ([String]) -> String,
        leftovers: @escaping @Sendable () -> [String], mountedPaths: @escaping @Sendable () -> [String],
        probeDaemon: @escaping @Sendable () -> DaemonProbe, runner: any CommandRunner
    ) -> DoctorEnvironment {
        var environment = DoctorEnvironment(connect: { throw ClientError.daemonNotRunning })
        environment.layout = layout
        environment.placement = placement
        environment.files = files
        environment.validator = validator
        environment.pluginkit = pluginkit
        environment.leftovers = leftovers
        environment.mountedPaths = mountedPaths
        environment.probeDaemon = probeDaemon
        environment.runner = runner
        environment.lastUpdateCheck = { nil }
        environment.installed = { _ in nil }
        return environment
    }
}
