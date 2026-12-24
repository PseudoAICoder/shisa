import ArgumentParser
import Darwin
import Foundation
import ShisaClient
import ShisaCore
import ShisaRelease

struct UpgradeCommand: DocumentedCommand {
    static let doc = CommandDoc(
        commandClass: .platform,
        details: [
            """
            Give --manifests with a local pkg. Include build-<n>.json files and <sha256>.json files for the signed \
            path to your installed build. Shisa checks the package signature, build number, security epoch and \
            the approved feed in the signed manifest. The installer checks the package and the new app again. \
            Use --trust-installed with --manifests to verify the installed build from this folder.
            """,
            "Use --channel staging or --channel production to confirm a switch. The app must first verify the installed build. To verify it from local files, use --trust-installed with --manifests. Shisa pauses checks for the installed channel until it installs a newer build from the requested channel. Use --channel-status to see the current request. Use --cancel-switch to resume checks for the installed channel.",
            "Upgrade refuses, and names the reason, while `shisa status` gives a reason to wait, such as a live session that the install would end. Normal updates come through the app. Use upgrade only for a pkg you got by hand.",
        ],
        changes: "installs the pkg as root and records the accepted manifest in your home folder.",
        person: PersonStep(action: "Type the admin password for sudo. Run it as the user at the screen, in a terminal.", enforcedBy: "sudo"),
        daemon: .optional("restarted by the install. upgrade then runs `shisa doctor --wait 120` of the new install, which waits until the vault is mounted again and checks it."),
        examples: [
            Example(command: "shisa upgrade ~/Downloads/Shisa-0.3.0-12.pkg --manifests ~/Downloads/manifests", result: "Check the pkg against its manifest, then install it with sudo."),
            Example(command: "shisa upgrade --trust-installed --manifests ~/Downloads/manifests", result: "Verify the installed build from the local manifest folder."),
            Example(command: "shisa upgrade --channel staging", result: "Request a switch to Staging and pause Production updates."),
        ],
        exits: [.failure, .usage])

    static let configuration = CommandConfiguration(
        commandName: "upgrade",
        abstract: "Install a local Shisa package or change the update channel.",
        discussion: doc.discussion
    )

    @Argument(help: "The pkg file to install.") var pkg: String?
    @Option(name: .customLong("manifests"), help: "The folder with build-<n>.json and <sha256>.json.") var manifests: String?
    @Flag(name: .customLong("trust-installed"), help: "Only trust the installed build's own manifest (D7); install nothing.")
    var trustInstalled = false
    @Option(help: "Confirm a switch to staging or production.") var channel: String?
    @Flag(help: "Show the installed channel and any switch request.") var channelStatus = false
    @Flag(help: "Cancel a channel switch.") var cancelSwitch = false

    func validate() throws {
        let modes = [pkg != nil, trustInstalled, channelStatus, cancelSwitch, channel != nil && pkg == nil]
        guard modes.filter({ $0 }).count == 1, (pkg != nil || trustInstalled) == (manifests != nil),
              channel.map({ ReleaseChannel(rawValue: $0) != nil }) ?? true else {
            throw ValidationError("give a pkg or --trust-installed with --manifests, or use --channel, --channel-status or --cancel-switch")
        }
    }

    func run() throws {
        let client = VaultClient()
        let upgrader = Upgrader.current(manifests: manifests.map(client.url), paths: client.paths)
        let destination = channel.flatMap(ReleaseChannel.init(rawValue:))
        if let pkg {
            try upgrader.install(pkg: client.url(pkg), channel: destination)
        } else if trustInstalled {
            try upgrader.trustInstalled()
        } else if let destination {
            try upgrader.requestSwitch(to: destination)
        } else if channelStatus {
            try upgrader.channelStatus()
        } else if cancelSwitch {
            try upgrader.cancelSwitch()
        }
    }
}

protocol TerminalRunner: Sendable {
    func run(_ executable: String, _ arguments: [String]) -> Int32
}

struct InheritingRunner: TerminalRunner {
    func run(_ executable: String, _ arguments: [String]) -> Int32 {
        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, executable, nil, nil, argv, environ) == 0 else { return 127 }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 {
            guard errno == EINTR else { return 127 }
        }
        if status & 0x7f == 0 { return (status >> 8) & 0xff }
        return 128 + (status & 0x7f)
    }
}

struct Upgrader {
    let update: HandUpdate
    let layout: InstallLayout
    let uid: uid_t
    let consoleOwner: () -> uid_t?
    let runner: any TerminalRunner
    let paths: VaultPaths
    var waitSeconds = 120
    var holdReasons: () throws -> [String] = { [] }
    var out: (String) -> Void = Console.out
    var verifyApp: () throws -> Void = {}

    static func current(manifests: URL?, paths: VaultPaths) -> Upgrader {
        let layout = InstallLayout()
        let app = InstalledApp(url: URL(filePath: layout.appPath, directoryHint: .isDirectory))
        let update = HandUpdate(
            app: app,
            store: TrustStore(appID: layout.identity.app),
            fetcher: manifests.map(FileManifestFetcher.init(folder:)))
        return Upgrader(
            update: update, layout: layout, uid: getuid(),
            consoleOwner: {
                (try? FileManager.default.attributesOfItem(atPath: "/dev/console")[.ownerAccountID] as? NSNumber)?.uint32Value
            },
            runner: InheritingRunner(), paths: paths, holdReasons: { HoldReasons.current() },
            verifyApp: { try app.verifySignature(requirement: layout.identity.requirement(for: [layout.identity.app])) })
    }

    func trustInstalled() throws {
        try checkUser()
        try checkApp()
        switch update.establishTrust() {
        case .success(let trust): report(trust)
        case .failure(let refusal): throw ClientError.failure("refused: \(refusal)")
        }
    }

    func install(pkg: URL, channel: ReleaseChannel? = nil) throws {
        try checkUser()
        try checkApp()
        try HoldReasons.check(holdReasons())
        let pkgPath = pkg.path(percentEncoded: false)
        let prepared: HandUpdate.Prepared
        switch update.prepare(pkg: pkg, channel: channel) {
        case .success(let value): prepared = value
        case .failure(let refusal): throw ClientError.failure("refused, nothing was installed: \(refusal)")
        }
        if channel != nil { notifyChannelChanged() }
        defer { if prepared.installation != nil { notifyChannelChanged() } }
        report(prepared.trust)
        let manifest = prepared.manifest
        out("Accepted: build \(manifest.build) (version \(manifest.version), epoch \(manifest.epoch)) over build \(prepared.installed.build), manifest \(manifest.hash).")
        out("Pending manifest written to \(update.store.pendingURL.path(percentEncoded: false)).")
        out("Running /usr/sbin/installer with sudo; type your administrator password if sudo asks for it.")
        if let installation = prepared.installation {
            try authorizeInstallation(installation, installed: prepared.installed)
        }
        let status = runner.run("/usr/bin/sudo", ["/usr/sbin/installer", "-pkg", pkgPath, "-target", "/"])
        guard status == 0 else {
            if let installation = prepared.installation, (try? update.app.build()) == prepared.installed {
                try? update.store.releaseInstallation(installation, reason: "Installation failed. Retry the update or cancel the switch.")
            }
            throw ClientError.failure("installer failed (exit \(status)); see \(layout.installLog)")
        }
        try checkApp()
        switch update.commitInstalled(manifest) {
        case .success(let trust):
            out("Installed build \(manifest.build). Last accepted manifest: \(trust.trusted.hash) (build \(trust.trusted.build)).")
        case .failure(let refusal):
            throw ClientError.failure("installer finished, but \(refusal); see \(layout.installLog)")
        }
        try settle(build: manifest.build)
    }

    func requestSwitch(to channel: ReleaseChannel) throws {
        try checkUser()
        try checkApp()
        let installed = try appBuild()
        do {
            let trust = try update.store.selection(own: installed).trusted
            guard trust.keys == (try update.app.keys()).manifest else { throw UpdateRefusal.notTrustedYet }
            let request = try update.store.requestSwitch(to: channel, own: installed)
            out("Requested update channel \(request.destination.channel.rawValue).")
            try printChannelStatus(installed)
            notifyChannelChanged()
        } catch let refusal as UpdateRefusal where refusal == .installedTrustChanged || refusal == .notTrustedYet {
            throw ClientError.failure("Open Shisa to verify the installed build, or use --trust-installed with --manifests.")
        } catch {
            throw ClientError.failure("cannot request a channel switch: \(error)")
        }
    }

    func cancelSwitch() throws {
        try checkUser()
        try checkApp()
        let installed = try appBuild()
        do {
            try update.store.cancelSwitch(own: installed)
            try printChannelStatus(installed)
            notifyChannelChanged()
        } catch {
            throw ClientError.failure("cannot cancel the channel switch: \(error)")
        }
    }

    func channelStatus() throws {
        try checkApp()
        do {
            try printChannelStatus(try appBuild())
        } catch {
            throw ClientError.failure("cannot read the update channel: \(error)")
        }
    }

    private func printChannelStatus(_ installed: InstalledBuild) throws {
        let status = try update.store.switchStatus(own: installed)
        out("Installed update channel: \(status.installed.channel.rawValue)")
        if let destination = status.request?.destination {
            out("Requested update channel: \(destination.channel.rawValue)")
            out("\(status.installed.channel.name) updates are paused.")
            out(status.reason ?? "Waiting for a newer \(destination.channel.rawValue) build.")
        } else {
            out("Requested update channel: none")
        }
    }

    private func notifyChannelChanged() {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("\(layout.identity.app).update-channel-changed"), object: nil, deliverImmediately: true)
    }

    private func checkApp() throws {
        do { try verifyApp() } catch { throw ClientError.failure("\(error)") }
    }

    private func appBuild() throws -> InstalledBuild {
        do { return try update.app.build() } catch { throw ClientError.failure("\(error)") }
    }

    private func authorizeInstallation(_ installation: TrustStore.Installation, installed: InstalledBuild) throws {
        do {
            guard try update.app.build() == installed else { throw UpdateRefusal.installedTrustChanged }
            try update.store.authorizeInstallation(installation, own: installed)
        } catch {
            try? update.store.releaseInstallation(installation)
            throw ClientError.failure("refused, nothing was installed: \(error)")
        }
    }

    /// The check runs in the shisa of the new install: this process is the earlier build, and its control protocol
    /// can differ from the new daemon's.
    func settle(build: Int) throws {
        let vaultFiles = Doctor.vaultFiles(paths: paths)
        guard vaultFiles.status == .pass else {
            vaultFiles.lines.forEach(out)
            return
        }
        out("Checking the new install with its own shisa: shisa doctor --wait \(waitSeconds)")
        let status = runner.run(layout.cliInBundle, ["doctor", "--wait", String(waitSeconds)])
        guard status == 0 else {
            throw ClientError.failure("installed build \(build), but shisa doctor found problems (exit \(status)); fix the checks above, then run shisa doctor")
        }
    }

    func checkUser() throws {
        guard uid != 0 else {
            throw ClientError.usage("run shisa upgrade as yourself, not as root: it keeps the update state in your home folder and asks sudo only for the installer")
        }
        guard consoleOwner() == uid else {
            throw ClientError.usage("run shisa upgrade as the user logged in at the screen: postinstall reads the pending manifest of that user")
        }
    }

    func report(_ trust: HandUpdate.Trust) {
        for event in trust.events {
            switch event {
            case .pendingCommitted(let trusted): out("Pending manifest committed: last accepted \(trusted.hash) (build \(trusted.build)).")
            case .reconciled(let trusted): out("Verified the signed path to installed build \(trusted.build), manifest \(trusted.hash).")
            case .pendingKept(let refusal): out("Pending manifest kept, not committed: \(refusal).")
            case .firstTrust(let trusted): out("Trusted the installed build (D7): last accepted \(trusted.hash) (build \(trusted.build)).")
            case .alreadyTrusted(let trusted): out("Last accepted manifest: \(trusted.hash) (build \(trusted.build)).")
            case .newerTrusted(let trusted): out("Last accepted manifest is for the newer build \(trusted.build): \(trusted.hash).")
            case .olderReplaced(let stored): out("Replaced the state of the older build \(stored.build) (\(stored.hash)) with the installed build's own manifest (D7).")
            }
        }
    }
}
