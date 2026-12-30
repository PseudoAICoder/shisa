import Foundation
import ShisaCore
import ShisaTestSupport
import Testing
@testable import ShisaClient

struct LaunchctlRunner: CommandRunner {
    let loaded: Bool

    func run(_ executable: String, _ arguments: [String]) -> CommandResult {
        let known = arguments == ["print", "gui/501/tech.samma.apps.shisa.app"]
        return CommandResult(status: loaded && known ? 0 : 113, output: "")
    }
}

@Suite struct ContributorDoctorTests {
    @Test func missingVaultInstructionUsesTheSelectedCommand() {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let identity = BuildIdentity(flavor: .debug, team: "TEST123456", baseBundle: "com.example.shisa")
        let paths = VaultPaths(home: home, identity: identity)
        #expect(Doctor.vaultFiles(paths: paths).fix == "Run `shisa-com.example.shisa.debug init`")
    }
}

@Suite struct AutomaticUpdatesTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    let layout = InstallLayout(identity: .officialFixture(.release))

    func check(loaded: Bool = true, lastCheckDaysAgo: Double? = nil, installedDaysAgo: Double? = nil, placement: InstallPlacement? = nil) -> DoctorCheck {
        AutomaticUpdates.check(
            placement: placement ?? .installed(app: layout.appPath), layout: layout, uid: 501, runner: LaunchctlRunner(loaded: loaded),
            lastCheck: lastCheckDaysAgo.map { Self.now.addingTimeInterval(-$0 * 86_400) },
            installed: installedDaysAgo.map { Self.now.addingTimeInterval(-$0 * 86_400) }, now: Self.now)
    }

    @Test func aRecentCheckPasses() {
        #expect(check(lastCheckDaysAgo: 0).status == .pass)
        #expect(check(lastCheckDaysAgo: 2.9).status == .pass)
        #expect(check(lastCheckDaysAgo: 0.5).detail == "on; the last check was 12 hours ago")
    }

    @Test func anOldCheckWarns() {
        let old = check(lastCheckDaysAgo: 3)
        #expect(old.status == .warn && old.fix != nil)
        #expect(old.detail == "the last check was 3 days ago")
    }

    @Test func aFreshInstallWithNoCheckPassesButNotForever() {
        let fresh = check(installedDaysAgo: 0.1)
        #expect(fresh.status == .pass && fresh.detail.contains("no check yet"))
        #expect(check().status == .pass)
        #expect(check(installedDaysAgo: 4).status == .warn)
    }

    @Test func anAgentThatIsNotLoadedWarnsAndNamesThePane() {
        let off = check(loaded: false, lastCheckDaysAgo: 0)
        #expect(off.status == .warn)
        #expect(off.settingsPane == .loginItems)
    }

    @Test func aCopyThatIsNotInstalledIsNotChecked() {
        #expect(check(loaded: false, placement: .elsewhere(app: "/repo/build/Shisa.app")).status == .pass)
    }
}

@Suite struct DaemonProbeTests {
    private static func probe(_ error: any Error) -> DaemonProbe {
        Doctor.probeDaemon { throw error }
    }

    @Test func onlyADaemonThatDoesNotRunIsReportedAsNotRunning() {
        #expect(Self.probe(ClientError.daemonNotRunning) == .notRunning)
        let old = "unsupported protocol version 3; the daemon supports version 2"
        #expect(Self.probe(ClientError(code: .unsupportedVersion, message: old)) == .refused(old))
        #expect(Doctor.daemon(Self.probe(ClientError.failure(old))).detail == old)
        #expect(Self.probe(ClientError.usage("bad service name")) == .refused("bad service name"))
    }

    @Test func runningProviderUsesTheCauseAndRepairFromTheDaemon() {
        let app = "/Applications/Shisa.app"
        let own = ModuleRegistration.modulePath(app: app)
        let other = ModuleRegistration.modulePath(app: "/tmp/Shisa.app")
        let failures = [
            RuntimeChecks.runningModule(path: other, daemonApp: app, build: .different),
            RuntimeChecks.runningModule(path: own, daemonApp: app, build: .different),
            RuntimeChecks.runningModule(path: own, daemonApp: app, build: .unknown),
        ]
        #expect(Set(failures.map(\.fix)).count == failures.count)
        for failure in failures {
            var report = StatusReport(mounted: false, gateMode: .hold, grants: [], problems: [], checks: [failure.result])
            report.nativeCheck = failure
            let response = ControlResponse.status(report)
            let daemon = FakeDaemon { _ in response }
            let probe = Doctor.probeDaemon { daemon }
            let check = Doctor.runningModule(probe)
            #expect(check.status == .fail)
            #expect(check.detail == failure.detail)
            #expect(check.fix == failure.fix)
            #expect(DoctorOutput(report: DoctorReport(checks: [check])).checks == [CheckID.moduleInUse.result(.fail)])
        }
    }

    @Test(arguments: [RuntimeChecks.integrityKeyUnavailable, RuntimeChecks.keychainUnavailable])
    func temporaryIntegrityFailureUsesRestartAdvice(failure: RuntimeCheck) {
        var report = StatusReport(closed: .closed(failure))
        report.nativeCheck = failure
        let response = ControlResponse.status(report)
        let probe = Doctor.probeDaemon { FakeDaemon { _ in response } }
        let check = Doctor.integrity(probe)
        #expect(check.status == .fail)
        #expect(check.fix == failure.fix)
        #expect(check.fix?.contains("restart Shisa") == true)
    }

    @Test func epochFailureUsesTheMigrationStepsFromTheDaemon() {
        let failure = RuntimeChecks.storeEpoch(bundle: 5, store: 2)
        var report = StatusReport(closed: .closed(failure))
        report.nativeCheck = failure
        let response = ControlResponse.status(report)
        let daemon = FakeDaemon { _ in response }
        let probe = Doctor.probeDaemon { daemon }
        let check = Doctor.epochState(probe, paths: VaultPaths(home: URL(filePath: "/nonexistent")))
        #expect(check.detail == failure.detail)
        #expect(check.fix?.contains("epoch 2 to 3") == true)
        #expect(DoctorOutput(report: DoctorReport(checks: [check])).checks == [CheckID.vaultEpoch.result(.fail)])
    }

    @Test func aClosedVaultGivesItsReasonAndTheConnectionCloses() {
        let daemon = FakeDaemon { _ in .status(StatusReport(closed: .locked)) }
        #expect(Doctor.probeDaemon { daemon } == .refused(VaultStatus.locked.message ?? ""))
        #expect(daemon.closes.withLock { $0 } == 1)
    }
}

@Suite struct DoctorReportTests {
    @Test func unknownChecksKeepTheirMessageAndNeverSelectASimilarRepair() throws {
        let unknown = CheckReference(group: .vault, id: "file_system_off")
        let result = CheckResult(unknown, status: .fail, detail: "Open Login Items & Extensions.")
        let report = DoctorReport(results: [result])
        let check = try #require(report.checks.first)
        #expect(check.detail == result.detail)
        #expect(check.fix == nil && check.settingsPane == nil)
        #expect(DoctorOutput(report: report).checks == [result])
    }

    @Test func localEvidenceStaysOutOfPortableChecks() throws {
        let check = RuntimeCheck(id: .codeSignature, outcome: .doNotMount, detail: "/Applications/Private.app", fix: "Run installer")
        let report = DoctorReport(checks: [DoctorCheck(check)])
        #expect(report.lines.contains { $0.contains("/Applications") })
        let output = DoctorOutput(report: report)
        #expect(output.checks == [check.result])
        let text = String(decoding: try JSONEncoder().encode(output), as: UTF8.self)
        #expect(!text.contains("/Applications") && !text.contains("installer"))
    }

    @Test func theTextHasTheTwoGroups() {
        let report = DoctorReport(checks: [
            DoctorCheck(.mount, status: .fail, detail: "nothing is mounted", fix: FileSystemModuleState.turnOnAdvice),
            DoctorCheck(.commandLink, status: .pass, detail: "ok"),
        ])
        #expect(report.checks.map(\.id) == [.commandLink, .mount])
        #expect(report.failures == 1 && report.warnings == 0)
        let lines = report.lines
        #expect(lines.first == "platform:" && lines.contains("vault:") && lines.last == "1 problem found.")
        #expect(lines.contains { $0.hasPrefix("FAIL  mount") } && lines.contains { $0.hasPrefix("ok    command link") })
        #expect(DoctorReport(checks: []).lines.last == "No problems found.")
    }

    @Test func aKeySelectsItsSettingsPaneWithoutReadingText() {
        #expect(DoctorCheck(CheckID.fileSystemOff.result(.fail)).settingsPane == .fileSystemExtensions)
        #expect(DoctorCheck(.mount, status: .fail, detail: "", fix: FileSystemModuleState.turnOnAdvice).settingsPane == nil)
        #expect(DoctorCheck(.vault, status: .fail, detail: "", fix: "Run `shisa init`").settingsPane == nil)
        let layout = InstallLayout()
        let waiting = RuntimeChecks.agent(status: "requiresApproval", oldPlist: URL(filePath: "/x"), oldPlistExists: false, layout: layout)
        #expect(DoctorCheck(waiting).settingsPane == .loginItems)
    }

    @Test(arguments: [BuildFlavor.debug, .release])
    func anUnregisteredModuleNeedsTheDaemon(flavor: BuildFlavor) {
        let layout = InstallLayout(identity: .officialFixture(flavor))
        let placement = InstallPlacement.installed(app: layout.appPath)
        let check = RuntimeChecks.moduleCopy(ModuleRegistration(selected: nil, copies: []), placement: placement, layout: layout)
        #expect(check.outcome == .doNotMount)
        #expect(check.fix?.contains("launchctl kickstart -k gui/\(getuid())/\(layout.agentLabel)") == true)
        #expect(check.fix?.contains(layout.identity.fileSystemDisplayName) == true)
    }

    @Test func theNamesAreThoseOfTheRuntimeChecks() {
        let layout = InstallLayout()
        let placement = InstallPlacement.noBundle(executable: "/x")
        #expect(RuntimeChecks.location(placement, layout: layout).name == CheckID.installLocation.name)
        #expect(RuntimeChecks.codeSignature(placement, layout: layout).name == CheckID.codeSignature.name)
        #expect(RuntimeChecks.bundleEpoch(1, built: 1, placement: placement, layout: layout).name == CheckID.securityEpoch.name)
        #expect(RuntimeChecks.agent(status: nil, oldPlist: URL(filePath: "/x"), oldPlistExists: false, layout: layout).name == CheckID.backgroundItem.name)
        #expect(RuntimeChecks.phase1Leftovers([]).name == CheckID.oldFiles.name)
        #expect(RuntimeChecks.secrets(failure: nil).name == CheckID.integrity.name)
        #expect(RuntimeChecks.runningModuleCheckName == CheckID.moduleInUse.name)
        let module = RuntimeChecks.moduleCopy(ModuleRegistration(selected: nil, copies: []), placement: placement, layout: layout)
        #expect(module.name == CheckID.fileSystemModule.name)
    }
}
