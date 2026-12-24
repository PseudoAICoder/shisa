import Darwin
import Foundation
import ShisaTestSupport
import Synchronization
import Testing
@testable import ShisaCore

struct FakeFiles: FileStatusProvider {
    var statuses: [String: FileStatus]
    var listing: [String: [String]] = [:]

    static let rootFolder = FileStatus(owner: 0, mode: 0o755, kind: .directory)
    static let rootFile = FileStatus(owner: 0, mode: 0o644, kind: .file)

    static func installed(_ layout: InstallLayout) -> FakeFiles {
        var statuses: [String: FileStatus] = [:]
        for folder in RuntimeChecks.ancestors(of: layout.appPath) { statuses[folder] = rootFolder }
        let contents = [layout.appPath + "/Contents", layout.appPath + "/Contents/Info.plist", layout.cliInBundle]
        statuses[contents[0]] = rootFolder
        statuses[contents[1]] = rootFile
        statuses[contents[2]] = FileStatus(owner: 0, mode: 0o755, kind: .file)
        return FakeFiles(statuses: statuses, listing: [layout.appPath: contents])
    }

    func status(_ path: String) -> FileStatus? { statuses[path] }
    func entries(under folder: String) -> [String]? { listing[folder] }
}

struct FakeValidator: CodeValidating {
    var bundle: CodeValidity = .valid
    var own: CodeValidity = .valid
    let seen = RequirementLog()

    func checkBundle(at path: String, requirement: String) -> CodeValidity {
        seen.add("\(path)|\(requirement)")
        return bundle
    }

    func checkSelf(requirement: String) -> CodeValidity {
        seen.add("self|\(requirement)")
        return own
    }
}

final class RequirementLog: Sendable {
    private let entries = Mutex<[String]>([])

    func add(_ entry: String) { entries.withLock { $0.append(entry) } }
    var all: [String] { entries.withLock { $0 } }
}

@Suite struct InstallLayoutTests {
    @Test func debugAndReleaseNeverShareAPath() {
        let release = InstallLayout(identity: .officialFixture(.release))
        let debug = InstallLayout(identity: .officialFixture(.debug))
        #expect(release.appPath == "/Library/Application Support/Shisa/Shisa.app")
        #expect(debug.appPath == "/Library/Application Support/Shisa Debug/Shisa.app")
        #expect(release.cliLink == "/usr/local/bin/shisa")
        #expect(debug.cliLink == "/usr/local/bin/shisa-debug")
        #expect(release.manualLink == "/usr/local/share/man/man1/shisa.1")
        #expect(debug.manualLink == "/usr/local/share/man/man1/shisa-debug.1")
        #expect(release.manualInBundle == "/Library/Application Support/Shisa/Shisa.app/Contents/Resources/shisa.1")
        #expect(release.installLog == "/Library/Logs/Shisa/install.log")
        #expect(debug.installLog == "/Library/Logs/Shisa Debug/install.log")
        #expect(release.packageID == "tech.samma.apps.shisa.pkg")
        #expect(debug.packageID == "tech.samma.apps.shisa.debug.pkg")
        #expect(release.agentLabel == "tech.samma.apps.shisa.daemon")
        #expect(debug.agentLabel == "tech.samma.apps.shisa.debug.daemon")
        #expect(release.sparkleAuthorizationRule == "tech.samma.apps.shisa.sparkle2-auth")
        #expect(!debug.appPath.hasPrefix(release.folder + "/"))
    }

    @Test func rootRemovalCommandRunsTheScriptOfTheInstalledBundle() {
        #expect(InstallLayout(identity: .officialFixture(.release)).rootRemovalCommand
            == "sudo '/Library/Application Support/Shisa/Shisa.app/Contents/Resources/uninstall-root.sh' --release")
        #expect(InstallLayout(identity: .officialFixture(.debug)).rootRemovalCommand
            == "sudo '/Library/Application Support/Shisa Debug/Shisa.app/Contents/Resources/uninstall-root.sh' --debug")
    }

    @Test func theLauncherHasItsOwnPathAndAnIdentifierThatNoRequirementAccepts() {
        let release = InstallLayout(identity: .officialFixture(.release))
        let debug = InstallLayout(identity: .officialFixture(.debug))
        #expect(release.launcherPath == "/Applications/Shisa.app")
        #expect(debug.launcherPath == "/Applications/Shisa Debug.app")
        #expect(release.identity.launcher == "tech.samma.apps.shisa.launcher")
        #expect(debug.identity.launcher == "tech.samma.apps.shisa.debug.launcher")
    }

    @Test func theAppAgentHasItsOwnLabelAndMachService() {
        let release = InstallLayout(identity: .officialFixture(.release))
        #expect(release.appAgentLabel == "tech.samma.apps.shisa.app")
        #expect(release.identity.appMachService == "DUH2FZN555.tech.samma.apps.shisa.app")
        #expect(release.identity.appAgentPlistName == "tech.samma.apps.shisa.app.plist")
        #expect(BuildIdentity.officialFixture(.debug).appMachService == "DUH2FZN555.tech.samma.apps.shisa.debug.app")
    }

    @Test func findsTheAppBundleOfEachProgram() {
        let app = "/Library/Application Support/Shisa/Shisa.app"
        #expect(AppBundle.containing(executable: app + "/Contents/Helpers/shisa") == app)
        #expect(AppBundle.containing(executable: app + "/Contents/Helpers/ShisaDaemon.app/Contents/MacOS/shisad") == app)
        #expect(AppBundle.containing(executable: app + "/Contents/MacOS/Shisa") == app)
        #expect(AppBundle.containing(executable: "/repo/.build/debug/shisa") == nil)
        #expect(AppBundle.containing(executable: "/repo/.build/debug/shisad") == nil)
        #expect(AppBundle.containing(executable: "/tmp/NotAnApp/Contents/Helpers/shisa") == nil)
    }

    @Test func placementComparesWithTheInstallLocation() {
        let layout = InstallLayout(identity: .officialFixture(.release))
        #expect(InstallPlacement(executable: layout.cliInBundle, layout: layout) == .installed(app: layout.appPath))
        let copy = "/Users/x/Applications/Shisa.app"
        #expect(InstallPlacement(executable: copy + "/Contents/Helpers/shisa", layout: layout) == .elsewhere(app: copy))
        #expect(InstallPlacement(executable: "/repo/.build/debug/shisa", layout: layout) == .noBundle(executable: "/repo/.build/debug/shisa"))
        let debug = InstallLayout(identity: .officialFixture(.debug))
        #expect(InstallPlacement(executable: layout.cliInBundle, layout: debug) == .elsewhere(app: layout.appPath))
    }

    @Test func readsTheEpochFromInfoPlist() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "epoch-\(UUID().uuidString)/Shisa.app")
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: folder.appending(path: "Contents"), withIntermediateDirectories: true)
        let plist = folder.appending(path: "Contents/Info.plist")
        #expect(AppBundle.securityEpoch(app: folder.path(percentEncoded: false)) == nil)
        try PropertyListSerialization.data(fromPropertyList: ["ShisaSecurityEpoch": "3"], format: .xml, options: 0).write(to: plist)
        #expect(AppBundle.securityEpoch(app: folder.path(percentEncoded: false)) == 3)
        try PropertyListSerialization.data(fromPropertyList: ["ShisaSecurityEpoch": 4], format: .xml, options: 0).write(to: plist)
        #expect(AppBundle.securityEpoch(app: folder.path(percentEncoded: false)) == 4)
    }
}

@Suite struct LocationCheckTests {
    let release = InstallLayout(identity: .officialFixture(.release))
    let debug = InstallLayout(identity: .officialFixture(.debug))

    @Test func rootOwnedChainPasses() {
        let check = RuntimeChecks.location(.installed(app: release.appPath), layout: release, files: FakeFiles.installed(release))
        #expect(check.outcome == .pass, "\(check.detail)")
        #expect(RuntimeChecks.ancestors(of: release.appPath) == [
            release.appPath, release.folder, "/Library/Application Support", "/Library", "/",
        ])
    }

    @Test func eachUnsafeFolderInTheChainStopsTheMount() {
        for folder in RuntimeChecks.ancestors(of: release.appPath) {
            var userOwned = FakeFiles.installed(release)
            userOwned.statuses[folder] = FileStatus(owner: 501, mode: 0o755, kind: .directory)
            let owned = RuntimeChecks.location(.installed(app: release.appPath), layout: release, files: userOwned)
            #expect(owned.outcome == .doNotMount)
            #expect(owned.detail.contains("\(folder) is owned by uid 501"))
            #expect(owned.fix == RuntimeChecks.reinstallFix(release))

            var groupWritable = FakeFiles.installed(release)
            groupWritable.statuses[folder] = FileStatus(owner: 0, mode: 0o775, kind: .directory)
            let writable = RuntimeChecks.location(.installed(app: release.appPath), layout: release, files: groupWritable)
            #expect(writable.outcome == .doNotMount)
            #expect(writable.detail.contains("\(folder) has mode 775"))

            var otherWritable = FakeFiles.installed(release)
            otherWritable.statuses[folder] = FileStatus(owner: 0, mode: 0o757, kind: .directory)
            #expect(RuntimeChecks.location(.installed(app: release.appPath), layout: release, files: otherWritable).outcome == .doNotMount)
        }
    }

    @Test func theFixRemovesOnlyTheAppAndThenInstallsThePkg() throws {
        for layout in [release, debug] {
            let fix = RuntimeChecks.reinstallFix(layout)
            let removal = try #require(fix.range(of: "`sudo rm -rf '\(layout.appPath)'`"))
            let install = try #require(fix.range(of: "`sudo installer -pkg"))
            #expect(removal.upperBound < install.lowerBound)
        }
    }

    @Test func aLinkOrAMissingFolderInTheChainStopsTheMount() {
        var linked = FakeFiles.installed(release)
        linked.statuses[release.folder] = FileStatus(owner: 0, mode: 0o755, kind: .symlink)
        let link = RuntimeChecks.location(.installed(app: release.appPath), layout: release, files: linked)
        #expect(link.outcome == .doNotMount)
        #expect(link.detail.contains("is not a folder"))

        var missing = FakeFiles.installed(release)
        missing.statuses[release.folder] = nil
        #expect(RuntimeChecks.location(.installed(app: release.appPath), layout: release, files: missing).detail.contains("is missing"))
    }

    @Test func aFileInTheBundleThatTheUserCanChangeStopsTheMount() {
        var files = FakeFiles.installed(release)
        files.statuses[release.cliInBundle] = FileStatus(owner: 501, mode: 0o755, kind: .file)
        let owned = RuntimeChecks.location(.installed(app: release.appPath), layout: release, files: files)
        #expect(owned.outcome == .doNotMount)
        #expect(owned.detail.contains("\(release.cliInBundle) is owned by uid 501"))

        files = FakeFiles.installed(release)
        files.statuses[release.appPath + "/Contents/Info.plist"] = FileStatus(owner: 0, mode: 0o666, kind: .file)
        #expect(RuntimeChecks.location(.installed(app: release.appPath), layout: release, files: files).outcome == .doNotMount)

        files = FakeFiles.installed(release)
        files.listing = [:]
        #expect(RuntimeChecks.location(.installed(app: release.appPath), layout: release, files: files).detail.contains("cannot list"))
    }

    @Test func longListsOfProblemsAreCut() {
        var files = FakeFiles.installed(release)
        let many = (0..<9).map { "\(release.appPath)/Contents/f\($0)" }
        for path in many { files.statuses[path] = FileStatus(owner: 501, mode: 0o644, kind: .file) }
        files.listing[release.appPath] = many
        let check = RuntimeChecks.location(.installed(app: release.appPath), layout: release, files: files)
        #expect(check.detail.contains("and 4 more"))
    }

    @Test func aDebugBuildOutsideTheInstallLocationWarnsAndAReleaseBuildFails() {
        let buildFolder = "/repo/build/DerivedData/Build/Products/Debug/Shisa.app"
        let debugCopy = RuntimeChecks.location(.elsewhere(app: buildFolder), layout: debug, files: FakeFiles(statuses: [:]))
        #expect(debugCopy.outcome == .warn)
        #expect(debugCopy.detail.hasPrefix("not installed"))
        let debugTool = RuntimeChecks.location(.noBundle(executable: "/repo/.build/debug/shisad"), layout: debug, files: FakeFiles(statuses: [:]))
        #expect(debugTool.outcome == .warn)

        let releaseCopy = RuntimeChecks.location(.elsewhere(app: "/Applications/Shisa.app"), layout: release, files: FakeFiles(statuses: [:]))
        #expect(releaseCopy.outcome == .doNotMount)
        #expect(releaseCopy.detail.contains("not at \(release.appPath)"))
        let releaseTool = RuntimeChecks.location(.noBundle(executable: "/tmp/shisad"), layout: release, files: FakeFiles(statuses: [:]))
        #expect(releaseTool.outcome == .doNotMount)
    }

    @Test func realFileStatusReaderSeesOwnerModeAndKind() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "status-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appending(path: "a"), withIntermediateDirectories: true)
        let file = folder.appending(path: "a/file")
        try Data("x".utf8).write(to: file)
        chmod(file.path(percentEncoded: false), 0o620)
        try FileManager.default.createSymbolicLink(atPath: folder.appending(path: "link").path(percentEncoded: false), withDestinationPath: "/")
        let reader = FileStatusReader()
        let path = folder.path(percentEncoded: false)
        #expect(reader.status(path + "/a/file") == FileStatus(owner: getuid(), mode: 0o620, kind: .file))
        #expect(reader.status(path + "/a")?.kind == .directory)
        #expect(reader.status(path + "/link")?.kind == .symlink)
        #expect(reader.status(path + "/none") == nil)
        #expect(Set(reader.entries(under: path) ?? []) == [path + "/a", path + "/a/file", path + "/link"])
    }
}

@Suite struct CodeAndEpochCheckTests {
    let release = InstallLayout(identity: .officialFixture(.release))
    let debug = InstallLayout(identity: .officialFixture(.debug))

    @Test func staticCheckUsesTheAppRequirementOfSpec53() {
        let validator = FakeValidator()
        let check = RuntimeChecks.codeSignature(.installed(app: release.appPath), layout: release, validator: validator)
        #expect(check.outcome == .pass)
        let expected = "anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"DUH2FZN555\" and (identifier \"tech.samma.apps.shisa\")"
        #expect(validator.seen.all == ["\(release.appPath)|\(expected)"])

        let broken = RuntimeChecks.codeSignature(.installed(app: release.appPath), layout: release,
                                                 validator: FakeValidator(bundle: .invalid("a sealed resource is missing or invalid")))
        #expect(broken.outcome == .doNotMount)
        #expect(broken.detail.contains("sealed resource"))

        #expect(RuntimeChecks.codeSignature(.noBundle(executable: "/x"), layout: debug, validator: validator).outcome == .warn)
        #expect(RuntimeChecks.codeSignature(.noBundle(executable: "/x"), layout: release, validator: validator).outcome == .doNotMount)
    }

    @Test func aFailedOwnCodeCheckStopsTheDaemon() {
        let validator = FakeValidator(own: .invalid("code has no resources but signature indicates they must be present"))
        let check = RuntimeChecks.ownCode(.installed(app: release.appPath), layout: release, validator: validator)
        #expect(check.outcome == .exit)
        #expect(validator.seen.all.first?.hasSuffix("(identifier \"tech.samma.apps.shisa.daemon\")") == true)
        #expect(RuntimeChecks.ownCode(.installed(app: release.appPath), layout: release, validator: FakeValidator()).outcome == .pass)
        #expect(RuntimeChecks.ownCode(.noBundle(executable: "/x"), layout: debug, validator: validator).outcome == .warn)
        #expect(RuntimeChecks.ownCode(.noBundle(executable: "/x"), layout: release, validator: validator).outcome == .exit)
    }

    @Test func realValidatorRefusesUnsignedCode() throws {
        let check = SecurityCodeValidator().checkBundle(at: "/nonexistent/Shisa.app", requirement: BuildIdentity.officialFixture(.release).requirement(for: ["x"]))
        guard case .invalid = check else {
            Issue.record("a missing bundle passed")
            return
        }
        #expect(SecurityCodeValidator.requirement("not a requirement (((") == nil)
        #expect(SecurityCodeValidator.requirement(BuildIdentity.officialFixture(.release).requirement(for: ["tech.samma.apps.shisa"])) != nil)
        #expect(SecurityCodeValidator.requirement(BuildIdentity.officialFixture(.debug).requirement(for: ["tech.samma.apps.shisa.debug"])) != nil)
    }

    @Test func bundleEpochMustEqualTheBuiltEpoch() {
        let installed = InstallPlacement.installed(app: release.appPath)
        #expect(RuntimeChecks.bundleEpoch(1, built: 1, placement: installed, layout: release).outcome == .pass)
        #expect(RuntimeChecks.bundleEpoch(2, built: 1, placement: installed, layout: release).outcome == .doNotMount)
        #expect(RuntimeChecks.bundleEpoch(nil, built: 1, placement: installed, layout: release).outcome == .doNotMount)
        #expect(RuntimeChecks.bundleEpoch(nil, built: 1, placement: .noBundle(executable: "/x"), layout: debug).outcome == .pass)
        #expect(RuntimeChecks.bundleEpoch(nil, built: 1, placement: .noBundle(executable: "/x"), layout: release).outcome == .doNotMount)
    }

    @Test func storeEpochRule() {
        #expect(RuntimeChecks.storeEpoch(bundle: 2, store: 2).outcome == .pass)
        let change = RuntimeChecks.storeEpoch(bundle: 3, store: 2)
        #expect(change.outcome == .doNotMount)
        #expect(change.detail.contains("7.4"))
        let older = RuntimeChecks.storeEpoch(bundle: 1, store: 2)
        #expect(older.outcome == .doNotMount)
        #expect(older.fix?.contains("older") == true)
        #expect(RuntimeChecks.storeEpoch(bundle: 5, store: 2).outcome == .doNotMount)
    }

    @Test func secretsAgentAndLeftovers() {
        #expect(RuntimeChecks.secrets(failure: nil).outcome == .pass)
        let bad = RuntimeChecks.secrets(failure: "the keys table row recovery has a bad MAC")
        #expect(bad.outcome == .doNotMount)
        #expect(bad.summary.hasPrefix("vault integrity: the keys table row recovery has a bad MAC. Fix: "))

        let plist = URL(filePath: "/Users/x/Library/LaunchAgents/tech.samma.apps.shisa.daemon.plist")
        #expect(RuntimeChecks.agent(status: "enabled", oldPlist: plist, oldPlistExists: false, layout: release).outcome == .pass)
        let old = RuntimeChecks.agent(status: "enabled", oldPlist: plist, oldPlistExists: true, layout: release)
        #expect(old.outcome == .warn)
        #expect(old.fix?.contains("launchctl bootout") == true)
        let approval = RuntimeChecks.agent(status: "requiresApproval", oldPlist: plist, oldPlistExists: false, layout: release)
        #expect(approval.outcome == .warn)
        #expect(approval.fix?.contains("Login Items") == true)
        let missing = RuntimeChecks.agent(status: "notRegistered", oldPlist: plist, oldPlistExists: false, layout: release)
        #expect(missing.fix == "Run `'/Library/Application Support/Shisa/Shisa.app/Contents/MacOS/Shisa' --register`")

        #expect(RuntimeChecks.phase1Leftovers([]).outcome == .pass)
        let leftovers = RuntimeChecks.phase1Leftovers(["/Library/Filesystems/macfuse.fs", "/usr/local/libexec/shisad"])
        #expect(leftovers.outcome == .warn)
        #expect(leftovers.fix == "uninstall macFUSE (System Settings > macFUSE > Remove macFUSE), then run `sudo rm -rf /usr/local/libexec/shisad`")
    }
}
