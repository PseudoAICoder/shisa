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
            --manifests names a folder with the layout of the host's manifests: build-<n>.json and <sha256>.json \
            (scripts/release.sh writes it as <feed>/manifests). The pkg must be named by a manifest in it, signed \
            with the key in effect, on the chain from the last accepted manifest, above the installed build, with \
            the epoch rules of the gate, and its Sparkle signature must be valid for the installed app's key. Then \
            the manifest goes to pending-manifest.json and sudo runs /usr/sbin/installer; postinstall checks it \
            again. When the installed build is not trusted yet, it is first trusted from build-<installed>.json \
            (D7). --trust-installed does only that step.
            """,
            "Upgrade refuses, and names the reason, while `shisa status` gives a reason to wait, such as a live session that the install would end. Normal updates come through the app. Use upgrade only for a pkg you got by hand.",
        ],
        changes: "installs the pkg as root and records the accepted manifest in your home folder.",
        person: PersonStep(action: "Type the admin password for sudo. Run it as the user at the screen, in a terminal.", enforcedBy: "sudo"),
        daemon: .optional("restarted by the install. upgrade then runs `shisa doctor --wait 120` of the new install, which waits until the vault is mounted again and checks it."),
        examples: [
            Example(command: "shisa upgrade ~/Downloads/Shisa-0.3.0-12.pkg --manifests ~/Downloads/manifests", result: "Check the pkg against its manifest, then install it with sudo."),
            Example(command: "shisa upgrade --trust-installed --manifests ~/Downloads/manifests", result: "Only trust the installed build's manifest. Install nothing."),
        ],
        exits: [.failure, .usage])

    static let configuration = CommandConfiguration(
        commandName: "upgrade",
        abstract: "Install a Shisa pkg by hand, with the release manifest checks of the app's update gate.",
        discussion: doc.discussion
    )

    @Argument(help: "The pkg file to install.") var pkg: String?
    @Option(name: .customLong("manifests"), help: "The folder with build-<n>.json and <sha256>.json.") var manifests: String
    @Flag(name: .customLong("trust-installed"), help: "Only trust the installed build's own manifest (D7); install nothing.")
    var trustInstalled = false

    func validate() throws {
        guard (pkg != nil) != trustInstalled else {
            throw ValidationError("give exactly one of a pkg file or --trust-installed")
        }
    }

    func run() throws {
        let client = VaultClient()
        let upgrader = Upgrader.current(manifests: client.url(manifests), paths: client.paths)
        if let pkg {
            try upgrader.install(pkg: client.url(pkg))
        } else {
            try upgrader.trustInstalled()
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

    static func current(manifests: URL, paths: VaultPaths) -> Upgrader {
        let layout = InstallLayout()
        let update = HandUpdate(
            app: InstalledApp(url: URL(filePath: layout.appPath, directoryHint: .isDirectory)),
            store: TrustStore(appID: layout.identity.app),
            fetcher: FileManifestFetcher(folder: manifests))
        return Upgrader(
            update: update, layout: layout, uid: getuid(),
            consoleOwner: {
                (try? FileManager.default.attributesOfItem(atPath: "/dev/console")[.ownerAccountID] as? NSNumber)?.uint32Value
            },
            runner: InheritingRunner(), paths: paths, holdReasons: { HoldReasons.current() })
    }

    func trustInstalled() throws {
        try checkUser()
        switch update.establishTrust() {
        case .success(let trust): report(trust)
        case .failure(let refusal): throw ClientError.failure("refused: \(refusal)")
        }
    }

    func install(pkg: URL) throws {
        try checkUser()
        try HoldReasons.check(holdReasons())
        let pkgPath = pkg.path(percentEncoded: false)
        let prepared: HandUpdate.Prepared
        switch update.prepare(pkg: pkg) {
        case .success(let value): prepared = value
        case .failure(let refusal): throw ClientError.failure("refused, nothing was installed: \(refusal)")
        }
        report(prepared.trust)
        let manifest = prepared.manifest
        out("Accepted: build \(manifest.build) (version \(manifest.version), epoch \(manifest.epoch)) over build \(prepared.installed.build), manifest \(manifest.hash).")
        out("Pending manifest written to \(update.store.pendingURL.path(percentEncoded: false)).")
        out("Running /usr/sbin/installer with sudo; type your administrator password if sudo asks for it.")
        let status = runner.run("/usr/bin/sudo", ["/usr/sbin/installer", "-pkg", pkgPath, "-target", "/"])
        guard status == 0 else {
            throw ClientError.failure("installer failed (exit \(status)); see \(layout.installLog)")
        }
        switch update.commitInstalled(manifest) {
        case .success(let trust):
            out("Installed build \(manifest.build). Last accepted manifest: \(trust.trusted.hash) (build \(trust.trusted.build)).")
        case .failure(let refusal):
            throw ClientError.failure("installer finished, but \(refusal); see \(layout.installLog)")
        }
        try settle(build: manifest.build)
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
            case .pendingKept(let refusal): out("Pending manifest kept, not committed: \(refusal).")
            case .firstTrust(let trusted): out("Trusted the installed build (D7): last accepted \(trusted.hash) (build \(trusted.build)).")
            case .alreadyTrusted(let trusted): out("Last accepted manifest: \(trusted.hash) (build \(trusted.build)).")
            case .newerTrusted(let trusted): out("Last accepted manifest is for the newer build \(trusted.build): \(trusted.hash).")
            case .olderReplaced(let stored): out("Replaced the state of the older build \(stored.build) (\(stored.hash)) with the installed build's own manifest (D7).")
            }
        }
    }
}
