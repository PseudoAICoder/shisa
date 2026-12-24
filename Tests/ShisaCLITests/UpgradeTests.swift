import CryptoKit
import Darwin
import Foundation
import ShisaCore
import ShisaRelease
import ShisaTestSupport
import Testing
@testable import ShisaClient
@testable import shisa

final class FakeInstaller: TerminalRunner, @unchecked Sendable {
    var calls: [[String]] = []
    var status: Int32 = 0
    var doctorStatus: Int32 = 0
    var onRun: () throws -> Void = {}

    func run(_ executable: String, _ arguments: [String]) -> Int32 {
        calls.append([executable] + arguments)
        guard arguments.first != "doctor" else { return doctorStatus }
        try? onRun()
        return status
    }
}

final class UpgradeFixture {
    let root = FileManager.default.temporaryDirectory.appending(path: "shisa-upgrade-\(UUID().uuidString)")
    let key: SoftwareHybridKey
    let recovery: SoftwareHybridKey
    let sparkle = Curve25519.Signing.PrivateKey()
    let installer = FakeInstaller()
    var lines: [String] = []
    var app: URL { root.appending(path: "Shisa.app") }
    var folder: URL { root.appending(path: "manifests") }
    var store: TrustStore { TrustStore(directory: root.appending(path: "state")) }
    var paths: VaultPaths { VaultPaths(home: root.appending(path: "home"), identity: .officialFixture(.debug)) }
    var probe: DaemonProbe = .serving()
    var mountAfter = 0
    var pauses = 0

    init() throws {
        key = try SoftwareHybridKey()
        recovery = try SoftwareHybridKey()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    func upgrader(uid: uid_t = 501, console: uid_t? = 501) -> Upgrader {
        let update = HandUpdate(app: InstalledApp(url: app), store: store, fetcher: FileManifestFetcher(folder: folder))
        var upgrader = Upgrader(
            update: update, layout: InstallLayout(identity: .officialFixture(.debug)), uid: uid, consoleOwner: { console }, runner: installer,
            paths: paths)
        upgrader.out = { self.lines.append($0) }
        return upgrader
    }

    func vaultWait() -> VaultWait {
        var wait = VaultWait(paths: paths, probe: { self.probe },
                             mounted: { self.pauses >= self.mountAfter ? [Doctor.mountPath(self.paths)] : [] })
        wait.pause = { self.pauses += 1 }
        return wait
    }

    func makeVault() throws {
        try FileManager.default.createDirectory(at: paths.supportDirectory, withIntermediateDirectories: true)
        try Data().write(to: paths.databaseFile)
    }

    func installApp(build: Int) throws {
        let contents = app.appending(path: "Contents")
        try FileManager.default.createDirectory(at: contents.appending(path: "Resources"), withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleVersion": String(build), "ShisaSecurityEpoch": "1",
            "SUPublicEDKey": sparkle.publicKey.rawRepresentation.base64EncodedString(),
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appending(path: "Info.plist"))
        try BuiltInKeys(manifest: key.publicKeys, recovery: recovery.publicKeys).encoded().write(to: PackageCheck.keysURL(app: app))
    }

    func pkg(_ build: Int) -> URL { root.appending(path: "Shisa-\(build).pkg") }

    @discardableResult
    func release(build: Int, prev: ReleaseManifest?) throws -> ReleaseManifest {
        let contents = Data("pkg \(build)".utf8)
        try contents.write(to: pkg(build))
        let manifest = try ReleaseManifest.Unsigned(
            version: "0.\(build).0", build: build, epoch: 1, minEpoch: 1, pkgSHA256: sha256Hex(contents), pkgSize: contents.count,
            edSignature: try sparkle.signature(for: contents).base64EncodedString(), released: "2026-12-12T00:00:00Z",
            parents: prev.map { [$0.hash] } ?? []
        ).signed(by: key)
        try manifest.canonical.write(to: folder.appending(path: "build-\(build).json"))
        try manifest.canonical.write(to: folder.appending(path: "\(manifest.hash).json"))
        return manifest
    }
}

@Suite struct UpgradeTests {
    @Test func theInstallerRunsInTheTerminalsProcessGroupSoSudoCanAsk() {
        let group = getpgrp()
        #expect(InheritingRunner().run("/bin/sh", ["-c", "[ \"$(ps -o pgid= -p $$ | tr -d ' ')\" = \(group) ]"]) == 0)
        #expect(InheritingRunner().run("/bin/sh", ["-c", "exit 7"]) == 7)
        #expect(InheritingRunner().run("/nonexistent/tool", []) == 127)
    }

    @Test func parsesAPkgOrTrustInstalled() throws {
        let install = try #require(try Shisa.parseAsRoot(["upgrade", "Shisa.pkg", "--manifests", "feed/manifests"]) as? UpgradeCommand)
        #expect(install.pkg == "Shisa.pkg")
        #expect(install.manifests == "feed/manifests")
        #expect(!install.trustInstalled)
        let trust = try #require(try Shisa.parseAsRoot(["upgrade", "--trust-installed", "--manifests", "m"]) as? UpgradeCommand)
        #expect(trust.trustInstalled)
        #expect(throws: (any Error).self) { try Shisa.parseAsRoot(["upgrade", "--manifests", "m"]) }
        #expect(throws: (any Error).self) { try Shisa.parseAsRoot(["upgrade", "x.pkg", "--trust-installed", "--manifests", "m"]) }
        #expect(throws: (any Error).self) { try Shisa.parseAsRoot(["upgrade", "x.pkg"]) }
    }

    @Test func parsesTheSwitchCommandsAndExplicitOfflineDestination() throws {
        let request = try #require(try Shisa.parseAsRoot(["upgrade", "--channel", "staging"]) as? UpgradeCommand)
        #expect(request.channel == "staging")
        #expect(request.manifests == nil)
        let status = try #require(try Shisa.parseAsRoot(["upgrade", "--channel-status"]) as? UpgradeCommand)
        #expect(status.channelStatus)
        let cancel = try #require(try Shisa.parseAsRoot(["upgrade", "--cancel-switch"]) as? UpgradeCommand)
        #expect(cancel.cancelSwitch)
        let offline = try #require(try Shisa.parseAsRoot(["upgrade", "Shisa.pkg", "--channel", "production", "--manifests", "m"]) as? UpgradeCommand)
        #expect(offline.channel == "production")
        #expect(throws: (any Error).self) { try Shisa.parseAsRoot(["upgrade", "--channel", "test"]) }
        #expect(throws: (any Error).self) { try Shisa.parseAsRoot(["upgrade", "--channel", "staging", "--cancel-switch"]) }
    }

    @Test func aHoldReasonRefusesTheInstallBeforeAnyChange() throws {
        let fixture = try UpgradeFixture()
        try fixture.installApp(build: 1)
        let one = try fixture.release(build: 1, prev: nil)
        try fixture.release(build: 2, prev: one)
        var upgrader = fixture.upgrader()
        upgrader.holdReasons = { ["a test session is live"] }
        do {
            try upgrader.install(pkg: fixture.pkg(2))
            Issue.record("the upgrade ran with a hold reason")
        } catch let error as ClientError {
            #expect(error.message.contains("a test session is live"))
        }
        #expect(fixture.installer.calls.isEmpty)
        #expect(fixture.store.pending() == nil)
    }

    @Test func installsAnAcceptedPkgWithSudoAndCommitsTheManifest() throws {
        let fixture = try UpgradeFixture()
        try fixture.installApp(build: 1)
        let one = try fixture.release(build: 1, prev: nil)
        let two = try fixture.release(build: 2, prev: one)
        fixture.installer.onRun = {
            #expect(fixture.store.pending() == two.canonical)
            #expect(fixture.store.lastAccepted()?.hash == one.hash)
            try fixture.installApp(build: 2)
        }
        try fixture.upgrader().install(pkg: fixture.pkg(2))
        #expect(fixture.installer.calls == [["/usr/bin/sudo", "/usr/sbin/installer", "-pkg", fixture.pkg(2).path(percentEncoded: false), "-target", "/"]])
        #expect(fixture.store.lastAccepted()?.hash == two.hash)
        #expect(fixture.store.pending() == nil)
        #expect(fixture.lines.contains { $0.hasPrefix("Trusted the installed build (D7)") })
        #expect(fixture.lines.contains("Installed build 2. Last accepted manifest: \(two.hash) (build 2)."))
        #expect(fixture.lines.last?.hasPrefix("      fix: Run `shisa-debug init`") == true)
        #expect(fixture.pauses == 0)
    }

    func installTwo(_ fixture: UpgradeFixture) throws {
        try fixture.installApp(build: 1)
        let one = try fixture.release(build: 1, prev: nil)
        try fixture.release(build: 2, prev: one)
        fixture.installer.onRun = { try fixture.installApp(build: 2) }
        try fixture.makeVault()
    }

    @Test func afterTheInstallTheNewInstallsShisaChecksIt() throws {
        let fixture = try UpgradeFixture()
        try installTwo(fixture)
        try fixture.upgrader().install(pkg: fixture.pkg(2))
        let cli = InstallLayout(identity: .officialFixture(.debug)).cliInBundle
        #expect(fixture.installer.calls.last == [cli, "doctor", "--wait", "120"])
        #expect(fixture.lines.last == "Checking the new install with its own shisa: shisa doctor --wait 120")
        #expect(fixture.pauses == 0, "this process does not probe the new daemon itself")
    }

    @Test func aFailedCheckOfTheNewInstallIsReported() throws {
        let fixture = try UpgradeFixture()
        try installTwo(fixture)
        fixture.installer.doctorStatus = 1
        #expect(throws: ClientError.failure(
            "installed build 2, but shisa doctor found problems (exit 1); fix the checks above, then run shisa doctor")) {
            try fixture.upgrader().install(pkg: fixture.pkg(2))
        }
        #expect(fixture.store.lastAccepted()?.build == 2)
    }

    @Test func doctorWaitsUntilTheDaemonAnswersAndTheVaultIsMounted() throws {
        let fixture = try UpgradeFixture()
        try fixture.makeVault()
        fixture.mountAfter = 3
        var lines: [String] = []
        #expect(fixture.vaultWait().wait { lines.append($0) })
        #expect(fixture.pauses == 3)
        #expect(lines == ["Waiting up to 120 s for the daemon to answer and the vault to mount at ~/.shisa-debug/mnt."])
    }

    @Test func doctorStopsWaitingAfterTheTimeAndReportsWhatIsMissing() throws {
        let fixture = try UpgradeFixture()
        try fixture.makeVault()
        fixture.probe = .notRunning
        var lines: [String] = []
        #expect(!fixture.vaultWait().wait { lines.append($0) })
        #expect(fixture.pauses == 120)
        #expect(lines.contains("  10 s: the daemon does not answer yet, the vault is mounted"))
        #expect(lines.last == "The vault is not mounted at ~/.shisa-debug/mnt after 120 s.")
    }

    @Test func doctorDoesNotWaitWithoutAVault() throws {
        let fixture = try UpgradeFixture()
        var lines: [String] = []
        #expect(!fixture.vaultWait().wait { lines.append($0) })
        #expect(lines.isEmpty)
        #expect(fixture.pauses == 0)
    }

    @Test func doctorWaitTakesOneTo600Seconds() throws {
        let command = try #require(try Shisa.parseAsRoot(["doctor", "--wait", "30"]) as? DoctorCommand)
        #expect(command.wait == 30)
        #expect(throws: (any Error).self) { try Shisa.parseAsRoot(["doctor", "--wait", "0"]) }
        #expect(throws: (any Error).self) { try Shisa.parseAsRoot(["doctor", "--wait", "601"]) }
    }

    @Test func aRefusedPkgRunsNoInstaller() throws {
        let fixture = try UpgradeFixture()
        try fixture.installApp(build: 1)
        let one = try fixture.release(build: 1, prev: nil)
        try fixture.release(build: 2, prev: one)
        try Data("changed".utf8).write(to: fixture.pkg(2))
        #expect(throws: ClientError.self) { try fixture.upgrader().install(pkg: fixture.pkg(2)) }
        #expect(fixture.installer.calls.isEmpty)
        #expect(fixture.store.pending() == nil)
    }

    @Test func aFailedInstallerIsReported() throws {
        let fixture = try UpgradeFixture()
        try fixture.installApp(build: 1)
        let one = try fixture.release(build: 1, prev: nil)
        try fixture.release(build: 2, prev: one)
        fixture.installer.status = 1
        #expect(throws: ClientError.failure("installer failed (exit 1); see /Library/Logs/Shisa Debug/install.log")) {
            try fixture.upgrader().install(pkg: fixture.pkg(2))
        }
    }

    @Test func refusesRootAndAUserWhoIsNotAtTheConsole() throws {
        let fixture = try UpgradeFixture()
        try fixture.installApp(build: 1)
        let one = try fixture.release(build: 1, prev: nil)
        try fixture.release(build: 2, prev: one)
        #expect(throws: ClientError.self) { try fixture.upgrader(uid: 0, console: 0).install(pkg: fixture.pkg(2)) }
        #expect(throws: ClientError.self) { try fixture.upgrader(uid: 501, console: 502).install(pkg: fixture.pkg(2)) }
        #expect(fixture.installer.calls.isEmpty)
        #expect(fixture.store.lastAccepted() == nil)
    }

    @Test func trustInstalledRunsD7FromTheFolder() throws {
        let fixture = try UpgradeFixture()
        try fixture.installApp(build: 1)
        #expect(throws: ClientError.failure("refused: the installed build is not trusted yet (D7): the release manifest for build 1 is missing")) {
            try fixture.upgrader().trustInstalled()
        }
        let one = try fixture.release(build: 1, prev: nil)
        try fixture.upgrader().trustInstalled()
        #expect(fixture.store.lastAccepted()?.hash == one.hash)
        #expect(fixture.installer.calls.isEmpty)
    }
}
