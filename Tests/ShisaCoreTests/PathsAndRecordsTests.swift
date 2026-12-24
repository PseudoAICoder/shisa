import Foundation
import ShisaTestSupport
import Testing
@testable import ShisaCore

@Suite struct PathsAndRecordsTests {
    @Test func pathsLayout() throws {
        let home = try TempHome()
        let paths = VaultPaths(home: home.url, identity: .officialFixture(.release))
        let root = home.url.path(percentEncoded: false).trimmingTrailingSlash
        #expect(paths.supportDirectory.path(percentEncoded: false).hasPrefix(root + "/Library/Application Support/shisa"))
        #expect(paths.databaseFile.path(percentEncoded: false) == root + "/Library/Application Support/shisa/vault.sqlite")
        #expect(paths.mountPoint.path(percentEncoded: false).trimmingTrailingSlash == root + "/.shisa/mnt")
        #expect(paths.auditLog.path(percentEncoded: false) == root + "/Library/Logs/shisa/audit.jsonl")
        #expect(paths.mountedFile(linkID: "abc", name: "credentials").path(percentEncoded: false) == root + "/.shisa/mnt/abc/credentials")
    }

    @Test func debugBuildsKeepTheirVaultApart() throws {
        let home = try TempHome()
        let release = VaultPaths(home: home.url, identity: .officialFixture(.release))
        let debug = VaultPaths(home: home.url, identity: .officialFixture(.debug))
        let root = home.url.path(percentEncoded: false).trimmingTrailingSlash
        #expect(debug.databaseFile.path(percentEncoded: false) == root + "/Library/Application Support/shisa-debug/vault.sqlite")
        #expect(debug.mountPoint.path(percentEncoded: false).trimmingTrailingSlash == root + "/.shisa-debug/mnt")
        #expect(debug.auditLog.path(percentEncoded: false) == root + "/Library/Logs/shisa-debug/audit.jsonl")
        #expect(debug.supportDirectory != release.supportDirectory)
        #expect(debug.mountPoint != release.mountPoint)
        #expect(debug.logDirectory != release.logDirectory)
        #if DEBUG
        #expect(VaultPaths(home: home.url).flavor == .debug)
        #else
        #expect(VaultPaths(home: home.url).flavor == .release)
        #endif
    }

    @Test func buildIdentitiesFollowTheFlavor() {
        let release = BuildIdentity.officialFixture(.release)
        let debug = BuildIdentity.officialFixture(.debug)
        #expect(release.displayName == "Shisa")
        #expect(debug.displayName == "Shisa Debug")
        #expect(release.signerName == "SAMMA AI LLC")
        let sameTeam = BuildIdentity(flavor: .debug, team: release.team, baseBundle: "com.pseudoaicoder.shisa")
        #expect(sameTeam.displayName == "Shisa (com.pseudoaicoder.shisa.debug)")
        #expect(sameTeam.signerName == "SAMMA AI LLC")
        let otherTeam = BuildIdentity(flavor: .debug, team: "TEST123456", baseBundle: "com.pseudoaicoder.shisa")
        #expect(otherTeam.signerName == "Apple Developer team TEST123456")
        #expect(release.fileSystemModule == "tech.samma.apps.shisa.fs")
        #expect(debug.fileSystemModule == "tech.samma.apps.shisa.debug.fs")
        #expect(release.fileSystemShortName == "shisafs")
        #expect(debug.fileSystemShortName == "shisafsdebug")
        #expect(release.machService == "DUH2FZN555.tech.samma.apps.shisa.daemon")
        #expect(debug.machService == "DUH2FZN555.tech.samma.apps.shisa.debug.daemon")
        #expect(release.requirement(for: [release.fileSystemModule]).contains("field.1.2.840.113635.100.6.1.13"))
        #expect(!debug.requirement(for: [debug.fileSystemModule]).contains("field.1.2.840.113635.100.6.1.13"))
        #expect(debug.requirement(for: [debug.app, debug.cli]).hasSuffix(
            "(identifier \"tech.samma.apps.shisa.debug\" or identifier \"tech.samma.apps.shisa.debug.cli\")"))
    }

    @Test(arguments: [BuildFlavor.release, .debug])
    func packagedComponentsRequireCompleteMatchingIdentity(flavor: BuildFlavor) {
        let expected = BuildIdentity.officialFixture(flavor)
        var info = ["ShisaTeamIdentifier": expected.team, "ShisaBaseBundleIdentifier": "tech.samma.apps.shisa"]
        for id in [expected.app, expected.cli, expected.daemon, expected.launcher, expected.fileSystemModule] {
            info["CFBundleIdentifier"] = id
            #expect(BuildIdentity(flavor: flavor, bundleInfo: info) == expected)
        }
        for key in info.keys {
            for value in [nil, "", " ", "../shisa", "com.other.shisa"] {
                var broken = info
                broken[key] = value
                #expect(BuildIdentity(flavor: flavor, bundleInfo: broken) == nil)
            }
        }
        info["ShisaTeamIdentifier"] = "TEST123456"
        #expect(BuildIdentity(flavor: flavor, bundleInfo: info) == nil)
        let contributor = BuildIdentity(flavor: flavor, team: "TEST123456", baseBundle: "com.example.shisa")
        info["ShisaBaseBundleIdentifier"] = "com.example.shisa"
        info["CFBundleIdentifier"] = contributor.fileSystemModule
        #expect(BuildIdentity(flavor: flavor, bundleInfo: info) == contributor)
        for prefix in ["local.swiftpm.shisa", "local.swiftpm.shisa.custom"] {
            let reserved = BuildIdentity(flavor: flavor, team: contributor.team, baseBundle: prefix)
            info["ShisaBaseBundleIdentifier"] = prefix
            info["CFBundleIdentifier"] = reserved.fileSystemModule
            #expect(BuildIdentity(flavor: flavor, bundleInfo: info) == nil)
        }

        let layout = InstallLayout(identity: contributor)
        #expect(layout.folder == "/Library/Application Support/Shisa (\(contributor.base))")
        #expect(layout.logFolder == "/Library/Logs/Shisa (\(contributor.base))")
    }

    @Test(arguments: [BuildFlavor.release, .debug])
    func standaloneToolsDoNotUseTheOfficialInstallation(flavor: BuildFlavor) {
        let standalone = BuildIdentity(flavor: flavor)
        let official = BuildIdentity.officialFixture(flavor)
        let home = URL(filePath: "/Users/me")
        #expect(standalone.isContributor)
        #expect(standalone.machService != official.machService)
        #expect(standalone.fileSystemShortName != official.fileSystemShortName)
        #expect(InstallLayout(identity: standalone).appPath != InstallLayout(identity: official).appPath)
        #expect(VaultPaths(home: home, identity: standalone).databaseFile != VaultPaths(home: home, identity: official).databaseFile)
    }

    @Test func tildeRoundTrip() throws {
        let home = try TempHome()
        let paths = home.paths
        let file = home.url.appending(path: ".aws/credentials")
        #expect(paths.tildePath(file) == "~/.aws/credentials")
        #expect(paths.expand("~/.aws/credentials") == file.standardizedFileURL)
        #expect(paths.tildePath(home.url) == "~")
        #expect(paths.tildePath(URL(filePath: "/etc/hosts")) == "/etc/hosts")
        #expect(paths.expand("/etc/hosts").path(percentEncoded: false) == "/etc/hosts")
        let sibling = home.url.deletingLastPathComponent().appending(path: home.url.lastPathComponent + "x/file")
        #expect(paths.tildePath(sibling).hasPrefix("/"))
    }

    func file(_ id: String, name: String, groups: [String] = [], state: FileState = .active) -> VaultFile {
        VaultFile(id: id, name: name, size: 116, mode: 0o600, groups: groups, added: Date(timeIntervalSince1970: 1_796_466_660.75),
                  state: state, deletedAt: state == .deleted ? Date(timeIntervalSince1970: 1_796_466_700) : nil)
    }

    func link(_ id: String, file: String, path: String) -> VaultLink {
        VaultLink(id: id, fileID: file, path: path, added: Date(timeIntervalSince1970: 1_796_466_660.75))
    }

    @Test func catalogLookup() {
        let catalog = VaultCatalog(
            files: [file("9f2c41d07ab3e655", name: "credentials", groups: ["aws"]), file("0123456789abcdef", name: "config", state: .deleted),
                    file("1111111111111111", name: "token")],
            links: [link("aaaaaaaaaaaaaaaa", file: "9f2c41d07ab3e655", path: "~/.aws/credentials"),
                    link("bbbbbbbbbbbbbbbb", file: "9f2c41d07ab3e655", path: "~/work/credentials"),
                    link("cccccccccccccccc", file: "0123456789abcdef", path: "~/.kube/config"),
                    link("dddddddddddddddd", file: "ffffffffffffffff", path: "~/orphan")]
        )
        #expect(catalog.links.count == 3)
        #expect(catalog.link(path: "~/.kube/config")?.id == "cccccccccccccccc")
        #expect(catalog.link(path: "~/nope") == nil)
        #expect(catalog.links(of: "9f2c41d07ab3e655").map(\.id) == ["aaaaaaaaaaaaaaaa", "bbbbbbbbbbbbbbbb"])
        #expect(catalog.activeLinks.map(\.id) == ["aaaaaaaaaaaaaaaa", "bbbbbbbbbbbbbbbb"])
        #expect(catalog.displayPath(fileID: "9f2c41d07ab3e655") == "~/.aws/credentials")
        #expect(catalog.displayPath(fileID: "1111111111111111") == "token")
        #expect(catalog.reference(for: catalog.links[1]) == FileRef(id: "9f2c41d07ab3e655", path: "~/work/credentials", groups: ["aws"]))
    }

    @Test func recordsKeepWholeSeconds() {
        let record = file("9f2c41d07ab3e655", name: "credentials")
        #expect(record.added == Date(timeIntervalSince1970: 1_796_466_660))
        #expect(record.updated == record.added)
        #expect(VaultFile(id: "x", name: "y", size: 1, mode: 0o107600, added: Date()).mode == 0o7600)
        #expect(!link("aaaaaaaaaaaaaaaa", file: "x", path: "~/a").isPlaced)
    }

    @Test func newIDsAreValid() {
        for _ in 0..<50 { #expect(VaultID.isValid(VaultID.make())) }
        #expect(!VaultID.isValid("9F2C41D07AB3E655"))
        #expect(!VaultID.isValid("9f2c41d07ab3e65"))
    }

    @Test func keysTableRoundTrip() throws {
        let home = try TempHome()
        let vault = try TestVault(paths: home.paths)
        #expect(vault.database.recipients == vault.keys.publicKeys)
        #expect(try vault.reopen().recipients == vault.keys.publicKeys)
        let connection = try SQLiteConnection(url: home.paths.databaseFile, mode: .readOnlyImmutable)
        let rows = try connection.query("SELECT role, type, length(mlkem_public), length(ec_public) FROM keys ORDER BY role")
        #expect(rows == [
            [.text("device"), .text("device/ML-KEM-1024+P-256/software"), .integer(1568), .integer(65)],
            [.text("recovery"), .text("recovery-mlkem1024-x25519"), .integer(1568), .integer(32)],
        ])
        let columns = try connection.query("SELECT name FROM pragma_table_info('keys')").compactMap { $0.first?.textValue }
        #expect(!columns.contains { $0.contains("blob") })
    }

    @Test func anotherFormatIsRefusedWithAClearError() throws {
        let home = try TempHome()
        let vault = try TestVault(paths: home.paths)
        let connection = try SQLiteConnection(url: home.paths.databaseFile, mode: .readWrite)
        let value = Data("2".utf8)
        let mac = RowMAC.compute(table: "meta", columns: [.text("format"), .blob(value)], key: vault.integrityKey)
        try connection.run("UPDATE meta SET v = ?, mac = ? WHERE k = 'format'", [.blob(value), .blob(mac)])
        try connection.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        #expect(throws: VaultDatabaseError.unsupportedFormat(found: "2")) { try vault.reopen() }
        #expect(describeVaultError(VaultDatabaseError.unsupportedFormat(found: "2")).contains("only formats 3, 4 and 5"))
        #expect(throws: VaultDatabaseError.unsupportedFormat(found: "2")) { try VaultRecoveryReader.read(at: home.paths.databaseFile) }
    }

    @Test func atomicWriteLeavesNoTempFiles() throws {
        let home = try TempHome()
        let target = home.url.appending(path: "dir/file.json")
        try FileIO.ensureDirectory(target.deletingLastPathComponent())
        try FileIO.atomicWrite(Data("one".utf8), to: target)
        try FileIO.atomicWrite(Data("two".utf8), to: target)
        #expect(try Data(contentsOf: target) == Data("two".utf8))
        #expect(try posixMode(target) == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.deletingLastPathComponent().path(percentEncoded: false)) == ["file.json"])
    }

    @Test func secureBytesWipe() throws {
        var data = fakeContent(100)
        let secure = try SecureBytes(consuming: &data)
        #expect(data.isEmpty)
        #expect(secure.count == 100)
        #expect(try contents(of: secure) == fakeContent(100))
        secure.wipe()
        #expect(secure.wiped)
        #expect(throws: SecureBytesError.wiped) { try secure.withUnsafeBytes { _ in } }
        let empty = try SecureBytes(count: 0)
        #expect(try contents(of: empty).isEmpty)
    }
}

@Suite struct StandardPathTests {
    @Test func aRemovedFileGetsTheSamePathAsAnExistingOne() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "shisa-standard-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let paths = VaultPaths(home: URL(filePath: "/nonexistent-home"))
        let existing = folder.appending(path: "key")
        try Data("x".utf8).write(to: existing)
        let visible = existing.standardizedFileURL.path(percentEncoded: false)
        #expect(!visible.hasPrefix("/private/"))
        let before = paths.tildePath(URL(filePath: "/private" + existing.path(percentEncoded: false)))
        try FileManager.default.removeItem(at: existing)
        let after = paths.tildePath(URL(filePath: "/private" + existing.path(percentEncoded: false)))
        #expect(before == visible)
        #expect(after == before)
    }
}
