import CryptoKit
import Darwin
import Foundation
import Testing
@testable import ShisaCore

private func rawRows(_ url: URL, _ table: String, orderBy key: String = "id") throws -> [[SQLiteValue]] {
    try SQLiteConnection(url: url, mode: .readOnlyImmutable).query("SELECT * FROM \(table) ORDER BY \(key)")
}

private func tables(_ url: URL) throws -> Set<String> {
    Set(try SQLiteConnection(url: url, mode: .readOnlyImmutable)
        .query("SELECT name FROM sqlite_master WHERE type = 'table'").compactMap { $0.first?.textValue })
}

private func columns(_ url: URL, _ table: String) throws -> [String] {
    try SQLiteConnection(url: url, mode: .readOnlyImmutable)
        .query("SELECT name FROM pragma_table_info('\(table)')").compactMap { $0.first?.textValue }
}

private func format(_ url: URL) throws -> SQLiteValue? {
    try SQLiteConnection(url: url, mode: .readOnlyImmutable).query("SELECT v FROM meta WHERE k = 'format'").first?.first
}

private func ciphertexts(_ url: URL, _ table: String) throws -> [String: Data] {
    var result: [String: Data] = [:]
    for row in try SQLiteConnection(url: url, mode: .readOnlyImmutable).query("SELECT id, ciphertext FROM \(table)") {
        if case .text(let id) = row[0], case .blob(let bytes) = row[1] { result[id] = bytes }
    }
    return result
}

private func setFormat(_ value: String, of vault: TestVault, connection: SQLiteConnection) throws {
    let data = Data(value.utf8)
    let mac = RowMAC.compute(table: "meta", columns: [.text("format"), .blob(data)], key: vault.integrityKey)
    _ = try connection.run("UPDATE meta SET v = ?, mac = ? WHERE k = 'format'", [.blob(data), .blob(mac)])
}

/// Turns a format 5 test vault into the layout of format 4 (or 3) as earlier builds wrote it: `grp` columns in
/// `files` and `folders` at their old places, row MACs over the old columns, no group tables.
private func downgrade(
    _ vault: TestVault, format: Int, fileGroups: [String: String] = [:], folderGroups: [String: String] = [:]
) throws {
    let connection = try SQLiteConnection(url: vault.paths.databaseFile, mode: .readWrite)
    try removeBackupVersion(from: connection)
    try connection.execute("""
        PRAGMA foreign_keys=OFF;
        DROP TABLE file_groups; DROP TABLE folder_groups; DROP TABLE groups;
        CREATE TABLE files_old (
            id TEXT PRIMARY KEY NOT NULL, name TEXT NOT NULL, size INTEGER NOT NULL, mode INTEGER NOT NULL, grp TEXT,
            added INTEGER NOT NULL, updated INTEGER NOT NULL, state TEXT NOT NULL CHECK (state IN ('active', 'deleted')),
            deleted_at INTEGER, ciphertext BLOB NOT NULL, mac BLOB NOT NULL
        ) STRICT;
        INSERT INTO files_old SELECT id, name, size, mode, NULL, added, updated, state, deleted_at, ciphertext, mac FROM files;
        DROP TABLE files;
        ALTER TABLE files_old RENAME TO files;
        CREATE TABLE folders_old (id TEXT PRIMARY KEY NOT NULL, path TEXT NOT NULL UNIQUE, grp TEXT, added INTEGER NOT NULL, mac BLOB NOT NULL) STRICT;
        INSERT INTO folders_old SELECT id, path, NULL, added, mac FROM folders;
        DROP TABLE folders;
        ALTER TABLE folders_old RENAME TO folders;
        """)
    for (id, group) in fileGroups { _ = try connection.run("UPDATE files SET grp = ? WHERE id = ?", [.text(group), .text(id)]) }
    for (id, group) in folderGroups { _ = try connection.run("UPDATE folders SET grp = ? WHERE id = ?", [.text(group), .text(id)]) }
    try remac(FormatFourFileRow.self, connection: connection, key: vault.integrityKey)
    try remac(FormatFourFolderRow.self, connection: connection, key: vault.integrityKey)
    if format == 3 { try connection.execute("DROP TABLE folders; DROP TABLE versions") }
    try setFormat("\(format)", of: vault, connection: connection)
    try connection.execute("PRAGMA wal_checkpoint(TRUNCATE)")
}

private func remac<Row: FormatFourRow>(_ type: Row.Type, connection: SQLiteConnection, key: SymmetricKey) throws {
    for values in try connection.query("SELECT \(Row.columnList) FROM \(Row.table)") {
        let row = try #require(Row(values))
        let mac = RowMAC.compute(table: Row.table, columns: row.columns, key: key)
        _ = try connection.run("UPDATE \(Row.table) SET mac = ? WHERE id = ?", [.blob(mac), values[0]])
    }
}

/// A vault with three files (one deleted, one with an old version) and two watched folders.
private struct LegacyVault {
    let fixture: VaultFixture
    let aws: FileEntry
    let kube: FileEntry
    let netrc: FileEntry
    let awsFolder: VaultFolder
    let kubeFolder: VaultFolder

    init() throws {
        fixture = try VaultFixture()
        let store = fixture.store()
        aws = try store.protect(fixture.target)
        _ = try store.update(fileID: aws.file.id, content: fakeContent(40))
        let kubeURL = fixture.home.url.appending(path: ".kube/config")
        try writeFile(fakeContent(300), at: kubeURL)
        kube = try store.protect(kubeURL)
        let netrcURL = fixture.home.url.appending(path: ".netrc")
        try writeFile(fakeContent(20), at: netrcURL)
        netrc = try store.delete(fileID: try store.protect(netrcURL).file.id)
        awsFolder = try store.protectFolder(fixture.home.url.appending(path: ".aws", directoryHint: .isDirectory))
        kubeFolder = try store.protectFolder(fixture.home.url.appending(path: ".kube", directoryHint: .isDirectory))
    }

    var vault: TestVault { fixture.vault }
    var database: URL { fixture.paths.databaseFile }

    func copy(_ format: Int, attempt: Int = 1) -> URL {
        fixture.paths.supportDirectory.appending(path: FormatMigration.copyName(format: format, attempt: attempt))
    }

    func makeLegacy(format: Int) throws {
        try downgrade(vault, format: format, fileGroups: [aws.file.id: "aws", netrc.file.id: "aws", kube.file.id: ""],
                                      folderGroups: [awsFolder.id: "aws"])
    }
}

@Suite struct FormatMigrationTests {
    @Test func aReaderOfThePreviousFormatDoesNotPreventOpeningTheMigratedVault() throws {
        let legacy = try LegacyVault()
        try legacy.makeLegacy(format: 4)
        let reader = try SQLiteConnection(url: legacy.database, mode: .readWrite)
        defer { reader.close() }
        try reader.execute("BEGIN; SELECT * FROM meta")
        let reopened = try legacy.vault.reopen()
        #expect(try reopened.catalog().file(id: legacy.aws.file.id)?.groups == ["aws"])
        try reader.execute("ROLLBACK")
        try VaultDatabase.checkpoint(reopened.connection)
        #expect(try format(legacy.database) == .blob(Data("5".utf8)))
    }

    @Test func aFormatFourVaultMovesItsGroupsIntoTheGroupTables() throws {
        let legacy = try LegacyVault()
        try legacy.makeLegacy(format: 4)
        let before = try ["meta", "keys", "files", "links", "folders", "versions"].map {
            try rawRows(legacy.database, $0, orderBy: ["meta": "k", "keys": "role"][$0] ?? "id")
        }
        let files = try ciphertexts(legacy.database, "files")
        let versions = try ciphertexts(legacy.database, "versions")
        #expect(versions.count == 1)

        let reopened = try legacy.vault.reopen()

        #expect(try VaultDatabase.backupVersion(of: reopened.connection) == 1)
        #expect(try format(legacy.database) == .blob(Data("5".utf8)))
        #expect(try tables(legacy.database).isSuperset(of: ["file_groups", "folder_groups", "groups"]))
        #expect(try !columns(legacy.database, "files").contains("grp"))
        #expect(try !columns(legacy.database, "folders").contains("grp"))
        #expect(try ciphertexts(legacy.database, "files") == files)
        #expect(try ciphertexts(legacy.database, "versions") == versions)
        #expect(try rawRows(legacy.database, "versions") == before[5])
        #expect(try rawRows(legacy.database, "links") == before[3])

        let catalog = try reopened.catalog()
        #expect(catalog.file(id: legacy.aws.file.id)?.groups == ["aws"])
        #expect(catalog.file(id: legacy.netrc.file.id)?.groups == ["aws"])
        #expect(catalog.file(id: legacy.kube.file.id)?.groups == [], "an empty group name was no group")
        #expect(catalog.folder(path: legacy.awsFolder.path)?.groups == ["aws"])
        #expect(catalog.folder(path: legacy.kubeFolder.path)?.groups == [])
        #expect(catalog.groups.isEmpty)
        #expect(catalog.versions.count == 1)
        #expect(legacy.vault.integrity.all.isEmpty)
        for entry in [legacy.aws, legacy.kube] {
            let (device, recovery) = try legacy.vault.decryptBoth(fileID: entry.file.id)
            #expect(device == recovery)
        }

        let copy = legacy.copy(4)
        #expect(try format(copy) == .blob(Data("4".utf8)))
        #expect(try ["meta", "keys", "files", "links", "folders", "versions"].map {
            try rawRows(copy, $0, orderBy: ["meta": "k", "keys": "role"][$0] ?? "id")
        } == before)
        #expect(try posixMode(copy) == 0o600)
        let fromCopy = try VaultRecoveryReader.read(at: copy)
        let fromStore = try VaultRecoveryReader.read(at: legacy.database)
        #expect(fromCopy.map(\.file) == fromStore.map(\.file))
        #expect(fromCopy.map(\.ciphertext) == fromStore.map(\.ciphertext))
        #expect(fromStore.first { $0.file.id == legacy.aws.file.id }?.file.groups == ["aws"])
        #expect(fromStore.first { $0.file.id == legacy.aws.file.id }?.versions.count == 1)
    }

    @Test func aFormatThreeVaultMovesToFormatFiveThroughFourAndKeepsBothCopies() throws {
        let legacy = try LegacyVault()
        try legacy.makeLegacy(format: 3)
        let before = try ["meta", "keys", "files", "links"].map { try rawRows(legacy.database, $0, orderBy: ["meta": "k", "keys": "role"][$0] ?? "id") }
        let files = try ciphertexts(legacy.database, "files")

        let reopened = try legacy.vault.reopen()

        #expect(try format(legacy.database) == .blob(Data("5".utf8)))
        #expect(try ciphertexts(legacy.database, "files") == files)
        let catalog = try reopened.catalog()
        #expect(catalog.file(id: legacy.aws.file.id)?.groups == ["aws"])
        #expect(catalog.files.count == 3)
        #expect(catalog.folders.isEmpty)
        #expect(catalog.versions.isEmpty)
        #expect(legacy.vault.integrity.all.isEmpty)

        let three = legacy.copy(3)
        #expect(try format(three) == .blob(Data("3".utf8)))
        #expect(try tables(three).isDisjoint(with: ["folders", "versions", "file_groups"]))
        #expect(try ["meta", "keys", "files", "links"].map { try rawRows(three, $0, orderBy: ["meta": "k", "keys": "role"][$0] ?? "id") } == before)
        let four = legacy.copy(4)
        #expect(try format(four) == .blob(Data("4".utf8)))
        #expect(try tables(four).isSuperset(of: ["folders", "versions"]))
        #expect(try columns(four, "files").contains("grp"))
        #expect(try columns(four, "folders").contains("grp"))
        for copy in [three, four] {
            #expect(try posixMode(copy) == 0o600)
            let read = try VaultRecoveryReader.read(at: copy)
            #expect(Set(read.map(\.file.id)) == Set(catalog.files.map(\.id)))
            #expect(read.first { $0.file.id == legacy.aws.file.id }?.file.groups == ["aws"])
            #expect(Dictionary(uniqueKeysWithValues: read.map { ($0.file.id, $0.ciphertext) }) == files)
        }
    }

    @Test func aRowWithABadMACKeepsItsCiphertextAndStaysReportedAfterTheMove() throws {
        let legacy = try LegacyVault()
        try legacy.makeLegacy(format: 4)
        let connection = try SQLiteConnection(url: legacy.database, mode: .readWrite)
        _ = try connection.run("UPDATE files SET grp = 'evil' WHERE id = ?", [.text(legacy.kube.file.id)])
        _ = try connection.run("UPDATE folders SET grp = 'evil' WHERE id = ?", [.text(legacy.kubeFolder.id)])
        try connection.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        let files = try ciphertexts(legacy.database, "files")

        let reopened = try legacy.vault.reopen()
        let catalog = try reopened.catalog()

        #expect(try ciphertexts(legacy.database, "files") == files, "the row with a bad MAC is still in the store")
        #expect(catalog.file(id: legacy.kube.file.id) == nil)
        #expect(catalog.folder(path: legacy.kubeFolder.path) == nil)
        #expect(catalog.file(id: legacy.aws.file.id)?.groups == ["aws"])
        #expect(!catalog.groupNames.contains("evil"), "a group from a row with a bad MAC is not trusted")
        #expect(Set(legacy.vault.integrity.all) == [IntegrityFailure(table: "files", key: legacy.kube.file.id),
                                                    IntegrityFailure(table: "folders", key: legacy.kubeFolder.id)])
        #expect(try VaultRecoveryReader.read(at: legacy.database).contains { $0.file.id == legacy.kube.file.id })
        #expect(try VaultRecoveryReader.read(at: legacy.copy(4)).first { $0.file.id == legacy.kube.file.id }?.file.groups == ["evil"])
    }

    @Test func theKeptCopyIsNeverRemovedOrReplaced() throws {
        let legacy = try LegacyVault()
        try legacy.makeLegacy(format: 4)
        _ = try legacy.vault.reopen()
        let copy = legacy.copy(4)
        let kept = try Data(contentsOf: copy)
        _ = try legacy.vault.reopen()
        #expect(try Data(contentsOf: copy) == kept)

        try legacy.makeLegacy(format: 4)
        _ = try legacy.vault.reopen()
        #expect(try Data(contentsOf: copy) == kept, "a copy with the same rows is used again, not rewritten")

        let extra = legacy.fixture.home.url.appending(path: ".ssh/id")
        try writeFile(fakeContent(20), at: extra)
        _ = try legacy.fixture.store().protect(extra)
        try legacy.makeLegacy(format: 4)
        _ = try legacy.vault.reopen()
        #expect(try Data(contentsOf: copy) == kept, "a copy with other rows stays as it is")
        #expect(try VaultRecoveryReader.read(at: legacy.copy(4, attempt: 2)).count == 4)
        #expect(try format(legacy.database) == .blob(Data("5".utf8)))
    }

    @Test func aStoreWithoutATableOfItsFormatIsRefusedAndNotChanged() throws {
        let legacy = try LegacyVault()
        try legacy.makeLegacy(format: 4)
        let connection = try SQLiteConnection(url: legacy.database, mode: .readWrite)
        try connection.execute("DROP TABLE versions")
        try connection.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        let before = try rawRows(legacy.database, "files")
        #expect(throws: VaultDatabaseError.incompleteFormat(format: 4, missingTable: "versions")) { try legacy.vault.reopen() }
        #expect(try rawRows(legacy.database, "files") == before)
        #expect(!FileManager.default.fileExists(atPath: legacy.copy(4).path(percentEncoded: false)))
        #expect(describeVaultError(VaultDatabaseError.incompleteFormat(format: 4, missingTable: "versions"))
            .contains("the vault is format 4 but has no versions table"))

        let fresh = try VaultFixture()
        let freshConnection = try SQLiteConnection(url: fresh.paths.databaseFile, mode: .readWrite)
        try freshConnection.execute("DROP TABLE groups")
        try freshConnection.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        #expect(throws: VaultDatabaseError.incompleteFormat(format: 5, missingTable: "groups")) { try fresh.vault.reopen() }
    }

    @Test func anUnknownFormatIsStillRefused() throws {
        let fixture = try VaultFixture()
        let connection = try SQLiteConnection(url: fixture.paths.databaseFile, mode: .readWrite)
        try setFormat("6", of: fixture.vault, connection: connection)
        try connection.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        #expect(throws: VaultDatabaseError.unsupportedFormat(found: "6")) { try fixture.vault.reopen() }
        #expect(throws: VaultDatabaseError.unsupportedFormat(found: "6")) { try VaultRecoveryReader.read(at: fixture.paths.databaseFile) }
        #expect(describeVaultError(VaultDatabaseError.unsupportedFormat(found: "6")).hasSuffix("reads only formats 3, 4 and 5"))
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.paths.supportDirectory.path(percentEncoded: false))
        #expect(!names.contains { $0.hasPrefix("vault.sqlite.f") })
    }
}
