import Foundation
import ShisaCore
import Testing
@testable import ShisaClient

@Suite struct InstallResultTests {
    let layout = InstallLayout(flavor: .debug)
    static let record = "Logs/last-install"

    @Test func aNewAttemptReplacesThePriorResult() throws {
        let mac = try PkgMac()
        try mac.write("no-console-user", "")
        #expect(try mac.install(.badSignature, manifest: false).status == 1)
        let failed = try #require(mac.text(Self.record).flatMap(InstallResult.init))
        #expect(failed.state == .failed)
        #expect(failed.entries.contains {
            if case .failure(let detail, _) = $0 { detail.contains("does not meet the requirement") } else { false }
        })

        #expect(try mac.install(.new, manifest: false).status == 0)
        let success = try #require(mac.text(Self.record).flatMap(InstallResult.init))
        #expect(success.state == .ok)
        #expect(success.entries.contains(.note("No user at the console. The setup opens when a user opens Shisa")))
    }

    @Test func installerWarningsHaveFixesAndDoNotFailTheInstall() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.earlier, manifest: false).status == 0)
        try mac.write("processes", "u502\n")
        try mac.write("no-launcher-move", "")
        #expect(try mac.install(.new).status == 0)
        let record = try #require(mac.text(Self.record))
        let result = try #require(InstallResult(record))
        #expect(result.state == .ok)
        #expect(result.entries.contains(.warning("Shisa also runs for user502 and this install handles only me",
                                                 fix: "Ask the other users to log out and log in again")))
        let check = report(record)
        #expect(check.status == .warn)
        #expect(check.detail.contains("cannot put the launcher") && check.detail.contains("user502"))
        #expect(check.fix?.contains("Open Shisa with") == true && check.fix?.contains("log out and log in") == true)
    }

    @Test func aStoppedPayloadLeavesAStartedRecordAndDoctorNamesLeftovers() throws {
        let mac = try PkgMac()
        #expect(try mac.run("scripts/pkg/preinstall", ["x.pkg", "/", "/"]).status == 0)
        let record = try #require(mac.text(Self.record))
        let leftovers = [layout.folder + "/.incoming", layout.folder + "/.previous", layout.folder + "/.launcher/old"]
        let check = report(record, extra: Dictionary(uniqueKeysWithValues: leftovers.map { ($0, Self.directory) }))
        #expect(check.id == .installResult && check.group == .platform && check.status == .warn)
        #expect(check.detail.contains("no final result"))
        for path in leftovers { #expect(check.detail.contains(path)) }
        #expect(check.fix?.contains(layout.installLog) == true)
    }

    @Test func startingAnInstallReplacesAResultSymlinkWithoutChangingItsTarget() throws {
        let mac = try PkgMac()
        try mac.write("Logs/other-file", "untouched")
        try FileManager.default.createSymbolicLink(atPath: mac.path(Self.record), withDestinationPath: mac.path("Logs/other-file"))
        #expect(try mac.run("scripts/pkg/preinstall", ["x.pkg", "/", "/"]).status == 0)
        #expect(mac.text("Logs/other-file") == "untouched")
        #expect(mac.link(Self.record) == nil)
        #expect(mac.text(Self.record).flatMap(InstallResult.init)?.state == .started)
    }

    @Test func aPrivateLegacyLauncherFolderCanHoldASavedApp() {
        let work = layout.folder + "/.launcher"
        let check = report(nil, extra: [work: FileStatus(owner: 0, mode: 0o700, kind: .directory)])
        #expect(check.status == .warn && check.detail.contains(work + "/old"))
    }

    @Test func doctorAcceptsOldInstallationsWithoutARecord() {
        #expect(report(nil).status == .pass)
        #expect(report("ok\t2026-12-22T00:00:00Z\n").status == .pass)
        #expect(report("unknown\t2026-12-22T00:00:00Z\n").status == .warn)
        #expect(report("ok\t2026-12-22T00:00:00Z\nwarning\tbad\n").status == .warn)
    }

    @Test func doctorDoesNotReadRecordsFromUntrustedLocations() {
        let check = InstallResult.check(layout: layout, files: FakeFiles(statuses: [
            layout.logFolder: Self.directory,
            layout.installResult: FileStatus(owner: 0, mode: 0o777, kind: .symlink),
        ]), read: { _ in
            Issue.record("Doctor read a symbolic link")
            return nil
        })
        #expect(check.status == .warn)
    }

    private static let directory = FileStatus(owner: 0, mode: 0o755, kind: .directory)

    private func report(_ contents: String?, extra: [String: FileStatus] = [:]) -> DoctorCheck {
        var files = extra
        files[layout.logFolder] = Self.directory
        if contents != nil { files[layout.installResult] = FileStatus(owner: 0, mode: 0o644, kind: .file) }
        return InstallResult.check(layout: layout, files: FakeFiles(statuses: files), read: { _ in contents })
    }
}
