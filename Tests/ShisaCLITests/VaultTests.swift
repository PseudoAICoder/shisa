import CryptoKit
import Darwin
import Foundation
import ShisaControl
import ShisaTestSupport
import Testing
@testable import ShisaCore
@testable import ShisaClient
@testable import shisa

final class SoftwareKeyFactory: DeviceKeyFactory, @unchecked Sendable {
    private(set) var key: SoftwareDeviceKey?
    let items = InMemorySecretStore()
    let secrets: VaultSecrets

    init() {
        secrets = VaultSecrets(store: items, names: SecretItemNames(servicePrefix: "test.shisa"))
    }

    func makeDeviceKey() throws -> NewDeviceKey {
        let key = try SoftwareDeviceKey()
        self.key = key
        let placeholder = Data("software-test-key".utf8)
        return NewDeviceKey(blobs: DeviceKeyBlobs(mlkem: placeholder, p256: placeholder), publicKeys: key.publicKeys)
    }

    func openDatabase(_ paths: VaultPaths) throws -> VaultDatabase {
        try VaultDatabase.open(at: paths.databaseFile, integrityKey: secrets.integrityKey())
    }
}

final class TempHome {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "shisa-cli-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    var paths: VaultPaths { VaultPaths(home: url) }
}

func randomBytes(_ count: Int) -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    arc4random_buf(&bytes, count)
    return Data(bytes)
}

func mode(_ url: URL) throws -> Int {
    (try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.posixPermissions] as? Int ?? 0) & 0o777
}

@Suite struct RecoverTests {
    struct Vault {
        let home: TempHome
        let recoveryText: String
        let store: VaultStore
        let files: [(entry: FileEntry, content: Data)]

        var key: RecoveryKey { get throws { try RecoveryKey.parse(recoveryText) } }
    }

    private struct Manifest: Decodable {
        struct File: Decodable {
            let path: String?
            let name: String
            let state: FileState
            let deletedAt: Date?
            let linkPaths: [String]
            let versions: [Version]
        }

        struct Version: Decodable {
            let id: String
            let path: String?
            let size: Int
            let stored: Date
            let replaced: Date
            let cause: VersionCause
        }

        let formatVersion: Int
        let files: [String: File]
    }

    private func manifest(in destination: URL) throws -> Manifest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Manifest.self, from: Data(contentsOf: destination.appending(path: "manifest.json")))
    }

    func makeVault(sizes: [Int]) throws -> Vault {
        let home = try TempHome()
        let factory = SoftwareKeyFactory()
        let text = try VaultInitializer(paths: home.paths, factory: factory).create()
        let store = VaultStore(paths: home.paths, database: try factory.openDatabase(home.paths))
        var files: [(FileEntry, Data)] = []
        for (position, size) in sizes.enumerated() {
            let url = home.url.appending(path: ".dir\(position)/credentials")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let content = randomBytes(size)
            try content.write(to: url)
            files.append((try store.protect(url), content))
        }
        return Vault(home: home, recoveryText: text, store: store, files: files)
    }

    @Test func verifyDecryptsEveryFileAndWritesNothing() throws {
        let vault = try makeVault(sizes: [1, 3389])
        let before = try FileManager.default.subpathsOfDirectory(atPath: vault.home.url.path(percentEncoded: false)).sorted()

        let report = try OfflineRecovery.recoverAll(from: vault.home.paths.databaseFile, key: try vault.key, destination: nil)
        #expect(report.failed.isEmpty)
        #expect(report.recovered.count == 2)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: vault.home.url.path(percentEncoded: false)).sorted() == before)

        let wrong = try OfflineRecovery.recoverAll(from: vault.home.paths.databaseFile, key: try RecoveryKey.generate(), destination: nil)
        #expect(wrong.recovered.isEmpty)
        #expect(wrong.failed.count == 2)
    }

    @Test func reproducesEveryFileByteForByteWithoutTheDeviceKey() throws {
        let vault = try makeVault(sizes: [1, 116, 3389, 1 << 20])
        let destination = vault.home.url.appending(path: "recovered")

        let report = try OfflineRecovery.recoverAll(from: vault.home.paths.databaseFile, key: try vault.key, destination: destination)
        #expect(report.failed.isEmpty)
        #expect(report.recovered.count == 4)
        #expect(try mode(destination) == 0o700)
        #expect(try mode(destination.appending(path: "manifest.json")) == 0o600)
        let metadata = try manifest(in: destination)
        #expect(metadata.formatVersion == 1)
        #expect(Set(metadata.files.keys) == Set(vault.files.map { $0.entry.file.id }))
        for (entry, content) in vault.files {
            let file = try #require(metadata.files[entry.file.id])
            #expect(file.name == entry.file.name)
            #expect(file.state == .active)
            #expect(file.linkPaths == entry.links.map(\.path))
            #expect(file.path == entry.file.id)
            #expect(file.versions.isEmpty)
            let recovered = destination.appending(path: try #require(file.path))
            #expect(try Data(contentsOf: recovered) == content)
            #expect(try mode(recovered) == 0o600)
        }
    }

    @Test func recoverWritesKeptVersionsUnderVersions() throws {
        let vault = try makeVault(sizes: [40])
        let (entry, oldContent) = vault.files[0]
        let newContent = randomBytes(60)
        _ = try vault.store.update(fileID: entry.file.id, content: newContent)
        let oldVersion = try #require(try vault.store.database.catalog().versions(of: entry.file.id).first)
        let destination = vault.home.url.appending(path: "out")

        let report = try OfflineRecovery.recoverAll(from: vault.home.paths.databaseFile, key: try vault.key, destination: destination)
        #expect(report.failed.isEmpty)
        #expect(report.recovered.count == 2)
        let id = entry.file.id
        #expect(try Data(contentsOf: destination.appending(path: id)) == newContent)
        let file = try #require(try manifest(in: destination).files[id])
        #expect(file.versions.count == 1)
        let version = try #require(file.versions.first)
        #expect(version.id == oldVersion.id)
        #expect(version.size == oldContent.count)
        #expect(version.stored == oldVersion.stored)
        #expect(version.replaced == oldVersion.replaced)
        #expect(version.cause == .update)
        #expect(version.path == "versions/\(id)/\(oldVersion.id)")
        let kept = destination.appending(path: try #require(version.path))
        #expect(try mode(kept.deletingLastPathComponent()) == 0o700)
        #expect(try Data(contentsOf: kept) == oldContent)
        #expect(try mode(kept) == 0o600)
    }

    @Test func recoversFromACopiedStoreAfterTheOriginalIsGone() throws {
        let vault = try makeVault(sizes: [10, 20])
        let backup = vault.home.url.appending(path: "backup", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: vault.home.paths.databaseFile, to: backup.appending(path: VaultDatabase.fileName))
        try FileManager.default.removeItem(at: vault.home.paths.supportDirectory)
        let destination = vault.home.url.appending(path: "from-backup")

        let report = try OfflineRecovery.recoverAll(from: OfflineRecovery.databaseFile(from: backup), key: try vault.key, destination: destination)
        #expect(report.failed.isEmpty)
        #expect(report.recovered.count == 2)
        for (entry, content) in vault.files {
            #expect(try Data(contentsOf: destination.appending(path: entry.file.id)) == content)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: backup.path(percentEncoded: false)) == [VaultDatabase.fileName])
    }

    @Test func unlinkedAndDeletedFilesKeepTheirMetadata() throws {
        let vault = try makeVault(sizes: [10, 20, 30])
        let unlinked = vault.files[1]
        let deleted = vault.files[2]
        try vault.store.database.markDeleted(fileID: unlinked.entry.file.id, removingLink: unlinked.entry.links[0].id)
        try vault.store.database.markActive(fileID: unlinked.entry.file.id)
        _ = try vault.store.delete(fileID: deleted.entry.file.id)
        let destination = vault.home.url.appending(path: "out")

        let report = try OfflineRecovery.recoverAll(from: vault.home.paths.databaseFile, key: try vault.key, destination: destination)
        #expect(report.failed.isEmpty)
        #expect(report.recovered.count == 3)
        for (entry, content) in vault.files {
            #expect(try Data(contentsOf: destination.appending(path: entry.file.id)) == content)
        }
        let files = try manifest(in: destination).files
        #expect(files[unlinked.entry.file.id]?.state == .active)
        #expect(files[unlinked.entry.file.id]?.linkPaths == [])
        #expect(files[unlinked.entry.file.id]?.deletedAt == nil)
        #expect(files[deleted.entry.file.id]?.state == .deleted)
        #expect(files[deleted.entry.file.id]?.linkPaths == deleted.entry.links.map(\.path))
        #expect(files[deleted.entry.file.id]?.deletedAt != nil)
    }

    @Test func aWrongKeyRecoversNothingAndReportsEveryFailure() throws {
        let vault = try makeVault(sizes: [10, 20])
        let report = try OfflineRecovery.recoverAll(
            from: vault.home.paths.databaseFile, key: try RecoveryKey.generate(), destination: vault.home.url.appending(path: "out")
        )
        #expect(report.recovered.isEmpty)
        #expect(report.failed.count == 2)
        #expect(!FileManager.default.fileExists(atPath: vault.home.url.appending(path: "out").path(percentEncoded: false)))
    }

    @Test func refusesToOverwriteExistingFiles() throws {
        let vault = try makeVault(sizes: [10])
        let destination = vault.home.url.appending(path: "out")
        #expect(try OfflineRecovery.recoverAll(from: vault.home.paths.databaseFile, key: try vault.key, destination: destination).failed.isEmpty)
        #expect(throws: ClientError.conflict("the output path already exists: \(destination.path(percentEncoded: false))")) {
            try OfflineRecovery.recoverAll(from: vault.home.paths.databaseFile, key: try vault.key, destination: destination)
        }
        let first = vault.files[0]
        #expect(try Data(contentsOf: destination.appending(path: first.entry.file.id)) == first.content)
    }

    @Test func aDamagedCiphertextFailsOnlyThatFile() throws {
        let vault = try makeVault(sizes: [10, 20])
        let connection = try SQLiteConnection(url: vault.home.paths.databaseFile, mode: .readWrite)
        try connection.run("UPDATE files SET ciphertext = ? WHERE id = ?", [.blob(Data("{}".utf8)), .text(vault.files[0].entry.file.id)])
        try connection.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        let destination = vault.home.url.appending(path: "out")
        let report = try OfflineRecovery.recoverAll(from: vault.home.paths.databaseFile, key: try vault.key, destination: destination)
        let damagedID = vault.files[0].entry.file.id
        let goodID = vault.files[1].entry.file.id
        #expect(report.recovered == [goodID])
        #expect(report.failed.count == 1)
        let files = try manifest(in: destination).files
        #expect(Set(files.keys) == Set([damagedID, goodID]))
        #expect(files[damagedID]?.path == nil)
        #expect(files[goodID]?.path == goodID)
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path()).sorted() == [goodID, "manifest.json"])
    }

    @Test func aMissingStoreIsAClearFailure() throws {
        let home = try TempHome()
        #expect(throws: ClientError.self) {
            try OfflineRecovery.recoverAll(from: home.paths.databaseFile, key: try RecoveryKey.generate(), destination: home.url.appending(path: "out"))
        }
    }

    @Test func allLinkPathsStayInTheManifest() throws {
        let vault = try makeVault(sizes: [10])
        let file = vault.files[0].entry.file
        let connection = try SQLiteConnection(url: vault.home.paths.databaseFile, mode: .readWrite)
        let additionalPath = "~/../outside"
        try connection.run(
            "INSERT INTO links (id, file_id, path, added, mac) VALUES (?, ?, ?, ?, ?)",
            [.text(VaultID.make()), .text(file.id), .text(additionalPath), .integer(0), .blob(Data())]
        )
        try VaultDatabase.checkpoint(connection)
        let destination = vault.home.url.appending(path: "out")

        let report = try OfflineRecovery.recoverAll(from: vault.home.paths.databaseFile, key: try vault.key, destination: destination)
        #expect(report.recovered == [file.id])
        #expect(report.failed.isEmpty)
        let expectedPaths = Set(vault.files[0].entry.links.map(\.path) + [additionalPath])
        let metadata = try #require(try manifest(in: destination).files[file.id])
        #expect(Set(metadata.linkPaths) == expectedPaths)
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path()).sorted() == [file.id, "manifest.json"])
        #expect(!FileManager.default.fileExists(atPath: vault.home.url.appending(path: "outside").path()))
    }

    @Test func theSourceMayBeTheFolderOrTheFile() throws {
        let home = try TempHome()
        let folder = home.url.appending(path: "backup", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(OfflineRecovery.databaseFile(from: folder).lastPathComponent == VaultDatabase.fileName)
        let file = folder.appending(path: "copy.sqlite")
        try Data().write(to: file)
        #expect(OfflineRecovery.databaseFile(from: file) == file)
    }

    @Test func recoveryKeyIsRequired() {
        #expect(throws: (any Error).self) { try Shisa.parseAsRoot(["recover"]) }
    }
}

@Suite struct DoctorRecoveryTests {
    private func makeEmptyVault(in home: TempHome, publicKeys: RecoveryPublicKeys,
                                integrityKey: SymmetricKey = SymmetricKey(size: .bits256)) throws -> VaultDatabase {
        try VaultDatabase.create(
            at: home.paths.databaseFile, integrityKey: integrityKey,
            recipients: RecipientPublicKeys(device: SoftwareDeviceKey().publicKeys, recovery: publicKeys), epoch: 1
        )
    }

    @Test func verifiesAnEmptyVaultWithoutWriting() throws {
        let home = try TempHome()
        let key = try RecoveryKey.generate()
        let wrong = try RecoveryKey.generate()
        let opened = try makeEmptyVault(in: home, publicKeys: key.publicKeys)
        let database = home.paths.databaseFile
        let directory = database.deletingLastPathComponent().path(percentEncoded: false)
        #expect(DoctorCommand.recoveryCheck(key: key, database: database).status == .pass)
        try opened.closeAsOneFile()

        let before = try Data(contentsOf: database)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory).sorted()
        #expect(DoctorCommand.recoveryCheck(key: key, database: database).status == .pass)
        #expect(DoctorCommand.recoveryCheck(key: wrong, database: database).status == .fail)
        #expect(try Data(contentsOf: database) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory).sorted() == names)
    }

    @Test func bothPublicKeysMustMatch() throws {
        let key = try RecoveryKey.generate()
        let other = try RecoveryKey.generate()
        for publicKeys in [
            RecoveryPublicKeys(mlkem: key.publicKeys.mlkem, x25519: other.publicKeys.x25519),
            RecoveryPublicKeys(mlkem: other.publicKeys.mlkem, x25519: key.publicKeys.x25519),
        ] {
            let home = try TempHome()
            try makeEmptyVault(in: home, publicKeys: publicKeys).closeAsOneFile()
            #expect(DoctorCommand.recoveryCheck(key: key, database: home.paths.databaseFile).status == .fail)
        }
    }

    @Test func failsIfTheVaultIsMissing() throws {
        let home = try TempHome()
        let key = try RecoveryKey.generate()
        #expect(DoctorCommand.recoveryCheck(key: key, database: home.paths.databaseFile).detail.hasPrefix("cannot read the vault"))
    }

    @Test func aVaultSymlinkCannotHideItsWAL() throws {
        let home = try TempHome()
        let key = try RecoveryKey.generate()
        let database = home.paths.databaseFile
        let realDatabase = database.deletingLastPathComponent().appending(path: "real.sqlite")
        try makeEmptyVault(in: home, publicKeys: key.publicKeys).closeAsOneFile()
        try FileManager.default.moveItem(at: database, to: realDatabase)
        try FileManager.default.createSymbolicLink(at: database, withDestinationURL: realDatabase)

        let check = DoctorCommand.recoveryCheck(key: key, database: database)
        #expect(check.status == .fail)
        #expect(check.detail.contains("is not a regular file"))
    }

    @Test func rejectsAPendingWriteAndThenTheMissingRecoveryRow() throws {
        let home = try TempHome()
        let key = try RecoveryKey.generate()
        let database = home.paths.databaseFile
        let opened = try makeEmptyVault(in: home, publicKeys: key.publicKeys)
        let connection = try SQLiteConnection(url: database, mode: .readWrite)
        try connection.run("DELETE FROM keys WHERE role = ?", [.text(KeyRow.recoveryRole)])

        let wal = URL(filePath: database.path(percentEncoded: false) + "-wal")
        let before = try Data(contentsOf: wal)
        #expect(!before.isEmpty)
        let busy = DoctorCommand.recoveryCheck(key: key, database: database)
        #expect(busy.status == .fail)
        #expect(busy.detail.contains("pending changes"))
        #expect(try Data(contentsOf: wal) == before)

        try VaultDatabase.checkpoint(connection)
        #expect(DoctorCommand.recoveryCheck(key: key, database: database).detail.contains("keys row recovery"))
        connection.close()
        try opened.closeAsOneFile()
    }

    @Test func recoveryCheckAcceptsJSONAndRejectsWait() throws {
        let command = try #require(try Shisa.parseAsRoot(["doctor", "--check-recovery", "--json"]) as? DoctorCommand)
        #expect(command.checkRecovery)
        #expect(command.json)
        #expect(throws: (any Error).self) {
            try Shisa.parseAsRoot(["doctor", "--check-recovery", "--wait", "10"])
        }
    }

    @Test func regularVaultOpenMakesACommittedWriteVisibleToTheRecoveryCheck() throws {
        let home = try TempHome()
        let key = try RecoveryKey.generate()
        let integrityKey = SymmetricKey(size: .bits256)
        let database = home.paths.databaseFile
        let opened = try makeEmptyVault(in: home, publicKeys: key.publicKeys, integrityKey: integrityKey)
        let connection = try SQLiteConnection(url: database, mode: .readWrite)
        try connection.execute("CREATE TABLE test_write (value INTEGER)")
        #expect(DoctorCommand.recoveryCheck(key: key, database: database).status == .fail)

        let reopened = try VaultDatabase.open(at: database, integrityKey: integrityKey)
        #expect(DoctorCommand.recoveryCheck(key: key, database: database).status == .pass)

        reopened.close()
        connection.close()
        try opened.closeAsOneFile()
    }
}

@Suite struct DoctorTests {
    static let installedDebug = "/Library/Application Support/Shisa Debug/Shisa.app"

    @Test func theCopiesKeptFromEarlierFormatsAreNamedByFormat() throws {
        let home = try TempHome()
        let support = home.paths.supportDirectory
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        for name in ["vault.sqlite.f3", "vault.sqlite.f4", "vault.sqlite.f4.2", "vault.sqlite.f40"] {
            try Data().write(to: support.appending(path: name))
        }
        let detail = Doctor.epochState(.notRunning, paths: home.paths).detail
        #expect(detail.contains("copies kept from before vault format 4: vault.sqlite.f3 ("))
        #expect(detail.contains("copies kept from before vault format 5: vault.sqlite.f4, vault.sqlite.f4.2 ("))
        #expect(!detail.contains("f40"))
    }
    static let buildFolder = "/Users/me/src/shisa/build/DerivedData/Build/Products/Debug/Shisa.app"

    static func block(_ app: String, id: String = "tech.samma.apps.shisa.debug.fs", marker: String = " ") -> String {
        """
        \(marker)    \(id)(0.1.0)
        \t            Path = \(app)/Contents/Extensions/ShisaFS.appex
        \t            UUID = BBF6A7B9-0ACC-4847-B4EC-E05E7BD2C4C5
        \t   Parent Bundle = \(app)
        \t    Display Name = Shisa Debug FS

        """
    }

    static let msdos = """
             com.apple.fskit.msdos((null))
        \t            Path = /System/Library/ExtensionKit/Extensions/com.apple.fskit.msdos.appex

        """

    static func pluginkit(selected: [String], all: [String]) -> ([String]) -> String {
        { arguments in
            let apps = arguments.contains("-D") ? all : selected
            return apps.map { block($0) }.joined() + " (\(apps.count) plug-in)\n"
        }
    }

    static func check(selected: [String], all: [String], placement: InstallPlacement, flavor: BuildFlavor = .debug) -> DoctorCheck {
        Doctor.fileSystemModule(pluginkit: pluginkit(selected: selected, all: all), placement: placement,
                                layout: InstallLayout(identity: .officialFixture(flavor)))
    }

    @Test func theFileSystemModuleMustBeRegistered() {
        let missing = Self.check(selected: [], all: [], placement: .installed(app: Self.installedDebug))
        #expect(missing.status == .fail)
        #expect(missing.detail.contains("not registered"))
        #expect(missing.fix?.contains("launchctl kickstart -k") == true)
        #expect(missing.fix?.contains("File System Extensions") == true)

        let releaseOnly = Doctor.fileSystemModule(
            pluginkit: { _ in Self.block(InstallLayout(identity: .officialFixture(.release)).appPath, id: "tech.samma.apps.shisa.fs") },
            placement: .installed(app: Self.installedDebug), layout: InstallLayout(identity: .officialFixture(.debug))
        )
        #expect(releaseOnly.status == .fail)
    }

    @Test func doctorShowsTheSelectedCopyAndPassesWhenItIsTheInstalledOne() {
        let check = Self.check(selected: [Self.installedDebug], all: [Self.installedDebug], placement: .installed(app: Self.installedDebug))
        #expect(check.status == .pass)
        #expect(check.detail == "pluginkit selected \(Self.installedDebug)/Contents/Extensions/ShisaFS.appex, the only registered copy")
    }

    @Test func aBuildFolderCopySelectedOverTheInstalledBundleWarnsWithTheFix() {
        let check = Self.check(selected: [Self.buildFolder], all: [Self.installedDebug, Self.buildFolder],
                               placement: .installed(app: Self.installedDebug))
        #expect(check.status == .warn)
        #expect(check.detail.contains("see \"module copy in use\""))
        #expect(check.detail.contains("pluginkit selected \(Self.buildFolder)/Contents/Extensions/ShisaFS.appex, not \(Self.installedDebug)/Contents/Extensions/ShisaFS.appex"))
        #expect(check.detail.contains("registered copies: \(Self.installedDebug)/Contents/Extensions/ShisaFS.appex, \(Self.buildFolder)/Contents/Extensions/ShisaFS.appex"))
        let fix = check.fix
        #expect(fix?.contains("`pluginkit -r \(Self.buildFolder)/Contents/Extensions/ShisaFS.appex` as yourself") == true)
        #expect(fix?.contains("rm -rf") == false)
        #expect(fix?.contains("`pluginkit -a '\(Self.installedDebug)/Contents/Extensions/ShisaFS.appex'`") == true)
        #expect(fix?.contains("File System Extensions again") == true)
        #expect(fix?.contains("sudo rm -rf \"\(Self.installedDebug)") == false)
    }

    @Test func anExtraCopyNextToTheSelectedInstalledOneWarns() {
        let check = Self.check(selected: [Self.installedDebug], all: [Self.buildFolder, Self.installedDebug],
                               placement: .installed(app: Self.installedDebug))
        #expect(check.status == .warn)
        #expect(check.detail.contains("other registered copies, which it can select later: \(Self.buildFolder)/Contents/Extensions/ShisaFS.appex"))
        #expect(check.fix?.contains("pluginkit -r \(Self.buildFolder)/Contents/Extensions/ShisaFS.appex") == true)
    }

    @Test func aDebugBuildFolderOnlyWarnsAboutAnotherSelectedCopy() {
        let elsewhere = InstallPlacement.elsewhere(app: Self.buildFolder)
        #expect(Self.check(selected: [Self.buildFolder], all: [Self.buildFolder], placement: elsewhere).status == .pass)
        let layout = InstallLayout(flavor: .debug)
        let installed = layout.appPath
        let other = Doctor.fileSystemModule(
            pluginkit: { _ in Self.block(installed, id: layout.identity.fileSystemModule) },
            placement: elsewhere, layout: layout
        )
        #expect(other.status == .warn)
        #expect(other.detail.contains("Debug build outside the install location"))
        #expect(other.fix?.contains("`sudo rm -rf '\(installed)'`") == true)
        #expect(Self.check(selected: [Self.buildFolder], all: [Self.buildFolder], placement: .noBundle(executable: "/x/shisa")).status == .warn)
    }

    @Test func releaseWarnsForEveryCopyOutsideTheInstalledBundle() {
        let release = InstallLayout(identity: .officialFixture(.release)).appPath
        let pluginkit: ([String]) -> String = { _ in Self.block(Self.buildFolder, id: "tech.samma.apps.shisa.fs") }
        let check = Doctor.fileSystemModule(pluginkit: pluginkit, placement: .elsewhere(app: Self.buildFolder),
                                            layout: InstallLayout(identity: .officialFixture(.release)))
        #expect(check.status == .warn)
        #expect(check.detail.contains("not \(release)/Contents/Extensions/ShisaFS.appex"))
    }

    @Test func registrationRegistersTheAppWithLaunchServicesBeforePluginkit() {
        let commands = ModuleRegistration.registrationCommands(app: Self.installedDebug).map { [$0.executable] + $0.arguments }
        #expect(commands == [
            ["/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister", "-f", Self.installedDebug],
            ["/usr/bin/pluginkit", "-a", Self.installedDebug + "/Contents/Extensions/ShisaFS.appex"],
        ])
    }

    @Test func aHoldCopyWarnsWhileTheDaemonRemovesItAndARootHoldCopyFails() {
        let layout = InstallLayout(identity: .officialFixture(.debug))
        let home = "/Users/me"
        let hold = layout.holdAppPath(home: home)
        #expect(hold == "/Users/me/Library/Application Support/tech.samma.apps.shisa.debug/update-hold/Shisa.app")
        let noFiles = FakeFiles(statuses: [:])
        let rootOnly = FileStatus(owner: 0, mode: 0o755, kind: .directory)
        let marked = FakeFiles(statuses: [layout.holdMarker: FileStatus(owner: 0, mode: 0o644, kind: .file), layout.folder: rootOnly])
        let marker = { (path: String) -> String? in
            path == layout.holdMarker ? "hold=\(layout.holdFolder(home: home))\nstarted=\(Int(Date().timeIntervalSince1970))\n" : nil
        }
        let registered = Doctor.fileSystemModule(pluginkit: Self.pluginkit(selected: [Self.installedDebug], all: [Self.installedDebug, hold]),
                                                 placement: .installed(app: Self.installedDebug), layout: layout, home: home, files: marked,
                                                 read: marker)
        #expect(registered.status == .warn)
        #expect(registered.detail.hasPrefix("an update holds a registered copy of the module: \(hold)/Contents/Extensions/ShisaFS.appex"))
        let fix = registered.fix ?? ""
        #expect(fix.contains("launchctl kickstart -k"))
        #expect(fix.contains("`pluginkit -r '\(hold)/Contents/Extensions/ShisaFS.appex'`"))
        #expect(fix.contains("`rm -rf '\(layout.holdFolder(home: home))'`"))
        #expect(!fix.contains("sudo rm"))

        let unmarked = Doctor.fileSystemModule(pluginkit: Self.pluginkit(selected: [Self.installedDebug], all: [Self.installedDebug, hold]),
                                               placement: .installed(app: Self.installedDebug), layout: layout, home: home, files: noFiles)
        #expect(unmarked.status == .warn)
        #expect(unmarked.detail.contains("but no update is running"))
        #expect((unmarked.fix ?? "").contains("`rm -rf '\(layout.holdFolder(home: home))'`"))
        #expect(!(unmarked.fix ?? "").contains("sudo"))

        let legacy = FakeFiles(statuses: [layout.legacyHoldFolder: FileStatus(owner: 0, mode: 0o755, kind: .directory)])
        let left = Doctor.fileSystemModule(pluginkit: Self.pluginkit(selected: [Self.installedDebug], all: [Self.installedDebug]),
                                           placement: .installed(app: Self.installedDebug), layout: layout, home: home, files: legacy)
        #expect(left.status == .fail)
        #expect(left.detail == "an earlier update left its hold copy at \(layout.legacyHoldFolder)")
        #expect((left.fix ?? "").contains("`sudo rm -rf '\(layout.legacyHoldFolder)'`"))

        let clean = Doctor.fileSystemModule(pluginkit: Self.pluginkit(selected: [Self.installedDebug], all: [Self.installedDebug]),
                                            placement: .installed(app: Self.installedDebug), layout: layout, home: home, files: noFiles)
        #expect(clean.status == .pass)
    }

    @Test func doctorShowsTheModuleCopyThatTheDaemonSawRunning() {
        let module = Self.buildFolder + "/Contents/Extensions/ShisaFS.appex"
        let wrong = ModuleCopyReport(RuntimeChecks.runningModule(path: module, daemonApp: Self.installedDebug, build: .same), path: module)
        let failed = Doctor.runningModule(.serving([wrong.check.result]))
        #expect(failed.status == .fail)
        #expect(failed.name == "module copy in use")
        #expect(failed.detail == CheckID.moduleInUse.result(.fail).detail)
        #expect(failed.fix?.contains("shisa doctor") == true)

        let own = Self.installedDebug + "/Contents/Extensions/ShisaFS.appex"
        let right = ModuleCopyReport(RuntimeChecks.runningModule(path: own, daemonApp: Self.installedDebug, build: .same), path: own)
        #expect(Doctor.runningModule(.serving([right.check.result])).status == .pass)
        #expect(Doctor.runningModule(.serving()).status == .pass)
        #expect(Doctor.runningModule(.notRunning).status == .warn)

        let lines = StatusReportText.lines(report: StatusReport(mounted: false, gateMode: .hold, grants: [], problems: [], checks: [wrong.check.result]),
                                           items: [])
        #expect(lines.contains { $0.hasPrefix("module      WRONG COPY: The running file system provider") })
        #expect(lines.contains { $0.hasPrefix("            fix: Run `shisa doctor`") })
        let fine = StatusReportText.lines(report: StatusReport(mounted: true, gateMode: .hold, grants: [], problems: [], checks: [right.check.result]),
                                          items: [])
        #expect(!fine.contains { $0.hasPrefix("module") })
    }

    @Test func doctorAsksPluginkitForTheSelectedCopyAndForEveryCopy() {
        var calls: [[String]] = []
        _ = Doctor.fileSystemModule(pluginkit: { calls.append($0); return "" }, placement: .installed(app: Self.installedDebug),
                                    layout: InstallLayout(identity: .officialFixture(.debug)))
        #expect(calls == [["-m", "-vvv", "-i", "tech.samma.apps.shisa.debug.fs"], ["-m", "-A", "-D", "-vvv", "-i", "tech.samma.apps.shisa.debug.fs"]])
    }

    @Test func oldMacFUSEFilesOnlyWarn() {
        #expect(DoctorCheck(RuntimeChecks.phase1Leftovers([])).status == .pass)

        let found = Phase1Leftovers.find(fileExists: { $0 == "/Library/Filesystems/macfuse.fs" || $0 == "/usr/local/libexec/shisad" },
                                         libraryNames: { ["libfuse3.4.dylib", "libz.dylib", "libfuse3.dylib"] })
        #expect(found == ["/Library/Filesystems/macfuse.fs", "/usr/local/libexec/shisad", "/usr/local/lib/libfuse3.4.dylib",
                          "/usr/local/lib/libfuse3.dylib"])
        let rootLibrary = FakeFiles(statuses: [Phase1Leftovers.libraryFolder: FileStatus(owner: 0, mode: 0o755, kind: .directory)])
        let warning = DoctorCheck(RuntimeChecks.phase1Leftovers(found, files: rootLibrary))
        #expect(warning.status == .warn)
        #expect(warning.fix?.hasPrefix("uninstall macFUSE") == true)
        #expect(warning.fix?.contains("sudo rm -rf /usr/local/libexec/shisad /usr/local/lib/libfuse3.4.dylib /usr/local/lib/libfuse3.dylib") == true)
        #expect(warning.lines.first?.hasPrefix("WARN") == true)
        #expect(warning.lines.contains { $0.contains("fix:") })
    }

    @Test func fileModeCheckNamesEachWrongFile() throws {
        let home = try TempHome()
        _ = try VaultInitializer(paths: home.paths, factory: SoftwareKeyFactory()).create()
        #expect(Doctor.fileModes(paths: home.paths).status == .pass)
        chmod(home.paths.databaseFile.path(percentEncoded: false), 0o644)
        chmod(home.paths.supportDirectory.path(percentEncoded: false), 0o755)
        let check = Doctor.fileModes(paths: home.paths)
        #expect(check.status == .fail)
        #expect(check.detail.contains("vault.sqlite is 644, should be 600"))
        #expect(check.detail.contains("\(home.paths.supportDirectory.lastPathComponent) is 755, should be 700"))
        #expect(check.fix != nil)
    }

    @Test func linkTargetCheckReportsReplacedAndMissingLinks() throws {
        let home = try TempHome()
        let factory = SoftwareKeyFactory()
        _ = try VaultInitializer(paths: home.paths, factory: factory).create()
        let store = VaultStore(paths: home.paths, database: try factory.openDatabase(home.paths))
        let a = home.url.appending(path: "a.txt")
        let b = home.url.appending(path: "b.txt")
        for url in [a, b] { try randomBytes(8).write(to: url) }
        _ = try store.protect(a)
        _ = try store.protect(b)
        #expect(Doctor.linkTargets(paths: home.paths).status == .pass)
        try FileManager.default.removeItem(at: a)
        try randomBytes(3).write(to: a)
        try FileManager.default.removeItem(at: b)
        let check = Doctor.linkTargets(paths: home.paths)
        #expect(check.status == .fail)
        #expect(check.detail.contains("~/a.txt"))
        #expect(check.detail.contains("~/b.txt"))
    }

    @Test func noVaultIsReportedWithTheFix() throws {
        let home = try TempHome()
        let checks = Doctor.runChecks(paths: home.paths, environment: .fake(
            placement: .noBundle(executable: "/nonexistent/bin/shisa"), files: FakeFiles(statuses: [:]),
            pluginkit: { _ in "" }, leftovers: { [] }, mountedPaths: { [] }, probeDaemon: { .notRunning }, runner: FakeRunner()
        ))
        let vault = try #require(checks.first { $0.name == "vault" })
        #expect(vault.status == .fail)
        #expect(vault.fix == "Run `shisa init`")
        #expect(!checks.contains { $0.name == "file modes" })
        let lines = checks.flatMap(\.lines)
        #expect(lines.contains { $0.contains("fix:") })
    }

    @Test func mountAndDaemonChecks() throws {
        let home = try TempHome()
        let resolved = MountInfo.resolvedPath(home.url) ?? home.url.path(percentEncoded: false)
        #expect(Doctor.mount(paths: home.paths, mounted: []).status == .fail)
        try FileManager.default.createDirectory(at: home.paths.mountPoint, withIntermediateDirectories: true)
        let resolvedMount = (MountInfo.resolvedPath(home.paths.mountPoint.deletingLastPathComponent()) ?? resolved) + "/mnt"
        #expect(Doctor.mount(paths: home.paths, mounted: [resolvedMount]).status == .pass)
        let off = DoctorCheck(CheckID.fileSystemOff.result(.fail))
        #expect(off.status == .fail && off.fix?.contains("File System Extensions") == true)
        let offReport = StatusReport(mounted: true, fileSystemOff: true, gateMode: .hold, grants: [], problems: [])
        #expect(StatusReportText.lines(report: offReport, items: []).contains { $0.hasPrefix("module      OFF") })
        #expect(Doctor.daemon(.serving()).status == .pass)
        #expect(Doctor.daemon(.notRunning).status == .fail)
        let fix = try #require(MacPlatformChecks().repair(for: CheckID.daemon.result(.fail)))
        #expect(fix.contains("launchctl kickstart -k gui/\(getuid())/\(InstallLayout().agentLabel)"))
        #expect(fix.contains(ShellText.quoted(InstallLayout().appExecutable) + " --register"))
        #expect(!fix.contains("shisad"))
    }
}
