import Darwin
import Foundation
import ShisaCore

struct WatchedFolderState: Equatable, Sendable {
    var folders: [VaultFolder]
    var skipped: [FolderSkip]
}

enum DaemonProbe: Equatable, Sendable {
    case serving([CheckResult] = [], nativeCheck: RuntimeCheck? = nil)
    case refused(String, checks: [CheckResult] = [], nativeCheck: RuntimeCheck? = nil)
    case notRunning

    var checks: [CheckResult] {
        switch self {
        case .serving(let checks, _), .refused(_, let checks, _): checks
        case .notRunning: []
        }
    }

    func result(_ id: CheckID) -> CheckResult? {
        checks.first { $0.reference == CheckReference(id) }
    }

    var nativeCheck: RuntimeCheck? {
        switch self {
        case .serving(_, let check), .refused(_, _, let check): check
        case .notRunning: nil
        }
    }

    var isRefusal: Bool {
        if case .refused = self { return true }
        return false
    }
}

/// What the checks read, so that tests can give any state.
struct DoctorEnvironment: Sendable {
    var layout = InstallLayout()
    var placement: InstallPlacement = .current()
    var files: any FileStatusProvider = FileStatusReader()
    var validator: any CodeValidating = SecurityCodeValidator()
    var pluginkit: @Sendable ([String]) -> String = Doctor.runPluginkit
    var leftovers: @Sendable () -> [String] = { Phase1Leftovers.find() }
    var mountedPaths: @Sendable () -> [String] = { MountInfo.mountedPaths() }
    var probeDaemon: @Sendable () -> DaemonProbe
    var runner: any CommandRunner = ProcessRunner()
    var agentStatus: (@Sendable () -> String?)?
    var watchedFolders: @Sendable () -> WatchedFolderState?
    var lastUpdateCheck: @Sendable () -> Date? = { AutomaticUpdates.lastCheck() }
    var installed: @Sendable (String) -> Date? = { AutomaticUpdates.installed(app: $0) }
    var now = Date()

    init(connect: @escaping VaultClient.Connector) {
        probeDaemon = { Doctor.probeDaemon(connect) }
        watchedFolders = { Doctor.watchedFolderState(connect) }
    }
}

extension MacPlatformChecks {
    public func localChecks(paths: VaultPaths) -> [DoctorCheck] {
        let layout = environment.layout
        let placement = environment.placement
        let item = BackgroundItem(layout: layout, app: placement.app, uid: getuid(), runner: environment.runner)
        let oldPlist = layout.oldAgentPlist(home: paths.home)
        var checks = [
            DoctorCheck(RuntimeChecks.location(placement, layout: layout, files: environment.files)),
            InstallResult.check(layout: layout, files: environment.files),
            DoctorCheck(RuntimeChecks.codeSignature(placement, layout: layout, validator: environment.validator)),
            DoctorCheck(RuntimeChecks.bundleEpoch(
                placement.app.flatMap(AppBundle.securityEpoch),
                built: placement.app.flatMap(AppBundle.daemonSecurityEpoch) ?? BuildIdentity.builtSecurityEpoch,
                placement: placement, layout: layout)),
        ]
        checks += Doctor.signatures(placement: placement, runner: environment.runner)
        checks.append(Doctor.cliLink(layout: layout, placement: placement, files: environment.files))
        checks.append(Doctor.manualLink(layout: layout, placement: placement, files: environment.files))
        checks.append(Doctor.agentSkill(AgentSkills.current(paths: paths).status(), command: paths.installedCommand))
        checks.append(DoctorCheck(RuntimeChecks.agent(
            status: (environment.agentStatus ?? item.status)(), oldPlist: oldPlist,
            oldPlistExists: environment.files.status(oldPlist.path(percentEncoded: false)) != nil, layout: layout)))
        checks.append(AutomaticUpdates.check(
            placement: placement, layout: layout, uid: item.uid, runner: environment.runner, lastCheck: environment.lastUpdateCheck(),
            installed: placement.app.flatMap(environment.installed), now: environment.now))
        checks.append(DoctorCheck(RuntimeChecks.phase1Leftovers(environment.leftovers(), files: environment.files)))
        checks.append(Doctor.fileSystemModule(pluginkit: environment.pluginkit, placement: placement, layout: layout,
                                              home: paths.home.path(percentEncoded: false), files: environment.files))
        if Doctor.vaultFiles(paths: paths).status == .pass { checks.append(Doctor.syncedLinks(paths: paths)) }
        return checks
    }
}

public enum Doctor {
    static func runChecks(paths: VaultPaths, environment: DoctorEnvironment, platform service: (any PlatformChecks)? = nil) -> [DoctorCheck] {
        let platform = service ?? MacPlatformChecks(environment: environment)
        let probe = environment.probeDaemon()
        var checks = platform.localChecks(paths: paths)
        checks.append(runningModule(probe, platform: platform))
        let vault = vaultFiles(paths: paths)
        checks.append(vault)
        if vault.status == .pass {
            checks.append(fileModes(paths: paths))
            checks.append(linkTargets(paths: paths))
            checks.append(oldVersions(paths: paths))
            checks.append(integrity(probe, platform: platform))
            checks.append(epochState(probe, paths: paths, platform: platform))
            let state = environment.watchedFolders()
            checks.append(watchedFolders(state?.folders, skipped: state?.skipped ?? [], paths: paths))
        }
        checks.append(mount(paths: paths, mounted: environment.mountedPaths(), closedByDaemon: probe.isRefusal))
        checks.append(daemon(probe))
        for result in probe.checks {
            if let index = checks.firstIndex(where: { $0.reference == result.reference }) {
                if checks[index].status == .pass || (checks[index].status == .warn && result.status == .fail) {
                    checks[index] = DoctorCheck(result, platform: platform, nativeCheck: probe.nativeCheck)
                }
            } else {
                checks.append(DoctorCheck(result, platform: platform, nativeCheck: probe.nativeCheck))
            }
        }
        for index in checks.indices where checks[index].status != .pass && checks[index].fix == nil {
            checks[index].fix = platform.repair(for: checks[index].result)
            checks[index].settingsPane = platform.settingsPane(for: checks[index].reference)
        }
        return checks
    }

    static func fileSystemModule(
        pluginkit: ([String]) -> String, placement: InstallPlacement, layout: InstallLayout, home: String = NSHomeDirectory(),
        files: any FileStatusProvider = FileStatusReader(),
        read: (String) -> String? = { try? String(contentsOfFile: $0, encoding: .utf8) }
    ) -> DoctorCheck {
        let registration = ModuleRegistration.query(bundleID: layout.identity.fileSystemModule, run: pluginkit)
        let hold = layout.holdFolder(home: home)
        let marked = if case .current = UpdateHoldMarker.verdict(layout: layout, hold: hold, files: files, read: read) { true } else { false }
        return DoctorCheck(RuntimeChecks.moduleCopy(
            registration, placement: placement, layout: layout,
            hold: UpdateHoldState(folder: hold, onDisk: files.status(hold) != nil,
                                  legacyOnDisk: files.status(layout.legacyHoldFolder) != nil, marked: marked)))
    }

    static func runningModule(_ probe: DaemonProbe, platform: any PlatformChecks = MacPlatformChecks()) -> DoctorCheck {
        if let result = probe.result(.moduleInUse) {
            return DoctorCheck(result, platform: platform, nativeCheck: probe.nativeCheck)
        }
        if case .serving = probe { return DoctorCheck(CheckID.moduleInUse.result(.pass), platform: platform) }
        return DoctorCheck(.moduleInUse, status: .warn, detail: "The daemon could not check the running file system provider.")
    }

    static func signatures(placement: InstallPlacement, runner: any CommandRunner) -> [DoctorCheck] {
        guard let app = placement.app else { return [] }
        return [
            signature(.cliSignature, path: app + "/" + AppBundle.cliSuffix, runner: runner),
            signature(.daemonSignature, path: app + "/" + AppBundle.daemonSuffix, runner: runner),
        ]
    }

    static func cliLink(layout: InstallLayout, placement: InstallPlacement, files: any FileStatusProvider,
                        target: (String) -> String? = Doctor.linkTarget) -> DoctorCheck {
        rootLink(.commandLink, link: layout.cliLink, bundled: layout.cliInBundle, placement: placement, files: files, target: target)
    }

    static func agentSkill(_ results: [SkillResult], command: String = BuildIdentity.commandName) -> DoctorCheck {
        let found = results.filter { $0.target.found || $0.state != .missing }
        guard !found.isEmpty else { return DoctorCheck(.agentSkill, status: .pass, detail: "no AI agent found") }
        let detail = found.map { "\($0.target.agent.displayName) \($0.state.rawValue)" }.joined(separator: ", ")
        if found.contains(where: { [.outdated, .unreadable].contains($0.state) }) {
            return DoctorCheck(.agentSkill, status: .warn, detail: detail, fix: "Run `\(command) skill setup`")
        }
        return DoctorCheck(.agentSkill, status: .pass, detail: detail
            + (found.contains { $0.state == .missing } ? "; `\(command) skill setup` teaches agents to use Shisa" : ""))
    }

    static func manualLink(layout: InstallLayout, placement: InstallPlacement, files: any FileStatusProvider,
                           target: (String) -> String? = Doctor.linkTarget) -> DoctorCheck {
        rootLink(.manualLink, link: layout.manualLink, bundled: layout.manualInBundle, placement: placement, files: files, target: target)
    }

    static func linkTarget(_ path: String) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: path)
    }

    static func rootLink(_ id: CheckID, link: String, bundled: String, placement: InstallPlacement, files: any FileStatusProvider,
                         target: (String) -> String?) -> DoctorCheck {
        guard case .installed = placement else {
            return DoctorCheck(id, status: .pass, detail: "not checked: this shisa is not the installed one")
        }
        let fix = "Install Shisa again with its pkg; it makes \(link) a root-owned link to \(bundled)"
        guard let status = files.status(link), status.kind == .symlink, let destination = target(link) else {
            return DoctorCheck(id, status: .warn, detail: "\(link) is missing or not a link", fix: fix)
        }
        guard destination == bundled, status.owner == 0 else {
            let owner = status.owner == 0 ? "" : ", owned by uid \(status.owner)"
            return DoctorCheck(id, status: .warn, detail: "\(link) points to \(destination)\(owner)", fix: fix)
        }
        return DoctorCheck(id, status: .pass, detail: "\(link) -> \(destination)")
    }

    static func integrity(_ probe: DaemonProbe, platform: any PlatformChecks = MacPlatformChecks()) -> DoctorCheck {
        if let result = probe.result(.integrity) { return DoctorCheck(result, platform: platform, nativeCheck: probe.nativeCheck) }
        if case .serving = probe { return DoctorCheck(.integrity, status: .pass, detail: "Vault integrity check passed.") }
        return DoctorCheck(.integrity, status: .warn, detail: "The daemon could not verify vault integrity.")
    }

    static func epochState(_ probe: DaemonProbe, paths: VaultPaths, platform: any PlatformChecks = MacPlatformChecks()) -> DoctorCheck {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: paths.supportDirectory.path(percentEncoded: false))) ?? []
        let copies = names.filter { $0.hasPrefix(VaultDatabase.fileName + ".e") }.sorted()
        let formatCopies = VaultDatabase.migratableFormatVersions.map { format in
            (format, names.filter { $0 == VaultDatabase.fileName + ".f\(format)" || $0.hasPrefix(VaultDatabase.fileName + ".f\(format).") }.sorted())
        }
        var kept = copies.isEmpty ? ""
            : "; copies kept from earlier epochs: \(copies.joined(separator: ", ")) (`\(paths.installedCommand) recover --from` reads them; remove them when you no longer need them)"
        for (format, copies) in formatCopies where !copies.isEmpty {
            kept += "; copies kept from before vault format \(format + 1): \(copies.joined(separator: ", ")) (`\(paths.installedCommand) recover --from` reads them; remove them when you no longer need them)"
        }
        if let result = probe.result(.vaultEpoch) {
            var check = DoctorCheck(result, platform: platform, nativeCheck: probe.nativeCheck)
            check.detail += kept
            return check
        }
        let epoch = VaultDatabase.unverifiedEpoch(at: paths.databaseFile).map(String.init) ?? "unknown"
        return DoctorCheck(.vaultEpoch, status: .pass, detail: "epoch \(epoch)" + kept)
    }

    static func watchedFolderState(_ connect: VaultClient.Connector) -> WatchedFolderState? {
        guard let client = try? connect() else { return nil }
        defer { client.close() }
        guard let folders = try? client.catalog().folders, let report = try? client.openReport() else { return nil }
        return WatchedFolderState(folders: folders, skipped: report.skippedFiles)
    }

    static func watchedFolders(_ folders: [VaultFolder]?, skipped: [FolderSkip] = [], paths: VaultPaths) -> DoctorCheck {
        guard let folders else {
            return DoctorCheck(.watchedFolders, status: .warn, detail: "not checked: only the daemon knows the watched folders, and it does not serve")
        }
        let missing = folders.map(\.path).filter { FolderText.missing(folders, paths: paths).contains($0) }
        guard missing.isEmpty else {
            return DoctorCheck(.watchedFolders, status: .fail, detail: "missing on disk: \(missing.joined(separator: ", "))",
                               fix: "Create each folder again with `mkdir`, and Shisa watches it again; or run `\(paths.installedCommand) unprotect FOLDER` to stop watching it")
        }
        guard skipped.isEmpty else {
            let detail = skipped.map { "\($0.path): \(FolderText.skipReason($0))" }.joined(separator: "; ")
            return DoctorCheck(.watchedFolders, status: .warn, detail: "\(skipped.count) file\(skipped.count == 1 ? "" : "s") left plain: \(detail)",
                               fix: "Fix each file as its reason says, or move it out of the folder; `\(paths.installedCommand) status` lists them while they stay plain")
        }
        return DoctorCheck(.watchedFolders, status: .pass, detail: folders.isEmpty ? "none watched" : "\(folders.count) watched, all on disk")
    }

    public static func vaultFiles(paths: VaultPaths) -> DoctorCheck {
        guard FileManager.default.fileExists(atPath: paths.databaseFile.path(percentEncoded: false)) else {
            return DoctorCheck(.vault, status: .fail, detail: "no vault at \(paths.tildePath(paths.supportDirectory))", fix: "Run `\(paths.installedCommand) init`")
        }
        return DoctorCheck(.vault, status: .pass, detail: paths.tildePath(paths.databaseFile))
    }

    static func fileModes(paths: VaultPaths) -> DoctorCheck {
        var expectations: [(URL, mode_t)] = [(paths.supportDirectory, 0o700), (paths.databaseFile, 0o600)]
        for optional in [paths.configFile, URL(filePath: paths.databaseFile.path(percentEncoded: false) + "-wal"),
                         URL(filePath: paths.databaseFile.path(percentEncoded: false) + "-shm")]
        where FileManager.default.fileExists(atPath: optional.path(percentEncoded: false)) {
            expectations.append((optional, 0o600))
        }
        var wrong: [String] = []
        for (url, expected) in expectations {
            var info = stat()
            guard lstat(url.path(percentEncoded: false), &info) == 0 else {
                wrong.append("\(paths.tildePath(url)) is missing")
                continue
            }
            let actual = info.st_mode & 0o777
            if actual != expected { wrong.append("\(paths.tildePath(url)) is \(String(actual, radix: 8)), should be \(String(expected, radix: 8))") }
        }
        guard wrong.isEmpty else {
            let fixes = wrong.joined(separator: "; ")
            return DoctorCheck(.fileModes, status: .fail, detail: fixes, fix: "Run `chmod 700` on the folders and `chmod 600` on the files listed")
        }
        return DoctorCheck(.fileModes, status: .pass, detail: "private to your user")
    }

    static func linkTargets(paths: VaultPaths) -> DoctorCheck {
        guard let entries = try? VaultRecoveryReader.read(at: paths.databaseFile) else {
            return DoctorCheck(.linkTargets, status: .fail, detail: "cannot read the vault", fix: "Use `\(paths.installedCommand) recover` with a backup copy of vault.sqlite")
        }
        let catalog = VaultCatalog(files: entries.map(\.file), links: entries.flatMap(\.links))
        let problems = LinkCheck.problems(catalog, paths: paths)
        guard problems.isEmpty else {
            let detail = problems.map { "\($0.path): \(StatusReportText.describe($0))" }.joined(separator: "; ")
            return DoctorCheck(.linkTargets, status: .fail, detail: detail,
                               fix: "Shisa acts on removed and moved links by itself while the daemon runs. For a plain file that replaced a link, "
                                   + "Shisa asks for approval; to protect it after a refusal, run `\(paths.installedCommand) protect PATH`. "
                                   + "For a missing folder or volume, bring it back, or run `\(paths.installedCommand) delete PATH`. "
                                   + "For another link at the path, move it away, or run `\(paths.installedCommand) delete PATH`")
        }
        let unwatched = catalog.activeLinks.count > LinkRules.maxWatches
            ? "; only the first \(LinkRules.maxWatches) links get events, the others are checked every `link_check_seconds`" : ""
        return DoctorCheck(.linkTargets, status: .pass, detail: "\(catalog.activeLinks.count) links point into the vault" + unwatched)
    }

    static func oldVersions(paths: VaultPaths) -> DoctorCheck {
        guard let entries = try? VaultRecoveryReader.read(at: paths.databaseFile) else {
            return DoctorCheck(.oldVersions, status: .warn, detail: "not checked: cannot read the vault")
        }
        let count = entries.reduce(0) { $0 + $1.versions.count }
        let bytes = entries.reduce(0) { total, entry in total + entry.versions.reduce(0) { $0 + $1.ciphertext.count } }
        let crowded = entries.filter { $0.versions.count > VersionLimits.perFile }
        let detail = "\(count) kept, \(Format.bytes(bytes))"
        guard crowded.isEmpty, bytes <= VersionLimits.totalBytes else {
            let names = crowded.map { "\($0.links.first?.path ?? $0.file.name) has \($0.versions.count)" }
            return DoctorCheck(.oldVersions, status: .warn, detail: ([detail] + names).joined(separator: "; "),
                               fix: "Remove the old versions you no longer need with `\(paths.installedCommand) purge --versions ID`, or all of them with `\(paths.installedCommand) purge --versions`")
        }
        return DoctorCheck(.oldVersions, status: .pass, detail: detail)
    }

    static func syncedLinks(paths: VaultPaths) -> DoctorCheck {
        guard let entries = try? VaultRecoveryReader.read(at: paths.databaseFile) else {
            return DoctorCheck(.syncedLinks, status: .warn, detail: "not checked: cannot read the vault")
        }
        let catalog = VaultCatalog(files: entries.map(\.file), links: entries.flatMap(\.links))
        let synced = catalog.activeLinks.map(\.path).filter { SyncedFolders.isSynced(paths.expand($0), home: paths.home) }
        guard synced.isEmpty else {
            return DoctorCheck(.syncedLinks, status: .warn, detail: "in iCloud Drive: \(synced.joined(separator: ", "))",
                               fix: "iCloud can sync or remove these links, and Shisa then marks the files deleted. "
                                   + "Keep protected files outside iCloud Drive, or check `\(paths.installedCommand) list` after a sync")
        }
        return DoctorCheck(.syncedLinks, status: .pass, detail: "no protected link is in iCloud Drive")
    }

    static func mountPath(_ paths: VaultPaths) -> String {
        let parent = MountInfo.resolvedPath(paths.mountPoint.deletingLastPathComponent()) ?? paths.mountPoint.deletingLastPathComponent().path(percentEncoded: false)
        return parent + "/" + paths.mountPoint.lastPathComponent
    }

    static func mount(paths: VaultPaths, mounted: [String], closedByDaemon: Bool = false) -> DoctorCheck {
        guard mounted.contains(mountPath(paths)) else {
            return DoctorCheck(.mount, status: .fail, detail: "nothing is mounted at \(paths.tildePath(paths.mountPoint))",
                               fix: closedByDaemon ? "The daemon keeps the vault closed. Correct the reported failure."
                                   : "Check file access and the daemon status with `\(paths.installedCommand) doctor`.")
        }
        return DoctorCheck(.mount, status: .pass, detail: paths.tildePath(paths.mountPoint))
    }

    static func daemon(_ probe: DaemonProbe) -> DoctorCheck {
        switch probe {
        case .serving:
            return DoctorCheck(.daemon, status: .pass, detail: "The daemon answered the status request.")
        case .refused(let message, _, _):
            return DoctorCheck(.daemon, status: .fail, detail: message)
        case .notRunning:
            return DoctorCheck(.daemon, status: .fail, detail: "The daemon is unavailable or could not be verified.")
        }
    }

    static func startDaemonFix(layout: InstallLayout = InstallLayout(), app: String?) -> String {
        "Start it through its background item: `launchctl kickstart -k gui/\(getuid())/\(layout.agentLabel)`; "
            + "if the background item check fails too, run `\(ShellText.quoted((app ?? layout.appPath) + "/" + AppBundle.appSuffix)) --register`"
    }

    static let libraryValidationEntitlement = "com.apple.security.cs.disable-library-validation"

    static func signature(_ id: CheckID, path: String, runner: any CommandRunner) -> DoctorCheck {
        let fix = "Install a signed build of Shisa again"
        let flags = runner.run("/usr/bin/codesign", ["-d", "--verbose=2", path])
        guard flags.status == 0 else {
            return DoctorCheck(id, status: .fail, detail: "cannot read the signature of \(path)", fix: fix)
        }
        guard hardenedRuntime(in: flags.output) else {
            return DoctorCheck(id, status: .fail, detail: "the hardened runtime is not enabled", fix: fix)
        }
        let entitlements = runner.run("/usr/bin/codesign", ["-d", "--entitlements", "-", "--xml", path])
        guard entitlements.status == 0, !hasEntitlement(libraryValidationEntitlement, in: entitlements.output) else {
            return DoctorCheck(id, status: .fail,
                               detail: "has the entitlement \(libraryValidationEntitlement), so code of other teams can load into it", fix: fix)
        }
        return DoctorCheck(id, status: .pass, detail: "hardened runtime, library validation on")
    }

    static func hardenedRuntime(in output: String) -> Bool {
        for line in output.split(separator: "\n") {
            guard let start = line.range(of: "flags="), let open = line[start.upperBound...].firstIndex(of: "(") else { continue }
            let rest = line[line.index(after: open)...]
            guard let close = rest.firstIndex(of: ")") else { continue }
            return rest[..<close].split(separator: ",").contains("runtime")
        }
        return false
    }

    static func hasEntitlement(_ key: String, in output: String) -> Bool {
        guard let start = output.range(of: "<?xml") else { return false }
        let data = Data(output[start.lowerBound...].utf8)
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return false }
        return plist[key] as? Bool == true
    }

    static func probeDaemon(_ connect: VaultClient.Connector) -> DaemonProbe {
        do {
            let client = try connect()
            defer { client.close() }
            let report = try client.report()
            if let refusal = report.vault.refusal {
                return .refused(refusal.message, checks: report.checks, nativeCheck: report.nativeCheck)
            }
            return .serving(report.checks, nativeCheck: report.nativeCheck)
        } catch ClientError.daemonNotRunning {
            return .notRunning
        } catch let error as ClientError {
            let checks = error.check.map { [CheckResult($0, status: .fail, detail: error.message)] } ?? []
            return .refused(error.message, checks: checks)
        } catch {
            return .refused("The daemon status request failed.")
        }
    }

    @Sendable static func runPluginkit(_ arguments: [String]) -> String {
        let process = Process()
        process.executableURL = URL(filePath: ModuleRegistration.pluginkit)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return ""
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

enum VersionLimits {
    static let perFile = 100
    static let totalBytes = 50 << 20
}

enum SyncedFolders {
    static func isSynced(_ url: URL, home: URL) -> Bool {
        let folder = url.deletingLastPathComponent()
        let mobile = home.appending(path: "Library/Mobile Documents").path(percentEncoded: false)
        let resolved = MountInfo.resolvedPath(folder) ?? folder.path(percentEncoded: false)
        if resolved.hasPrefix(mobile + "/") || resolved == mobile { return true }
        return (try? folder.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true
    }
}

private extension VaultPaths {
    var installedCommand: String {
        identity.isSwiftPM ? BuildIdentity.commandName : InstallLayout(identity: identity).commandName
    }
}
