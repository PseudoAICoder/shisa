import Foundation
import Testing
@testable import ShisaCore

func removeBackupVersion(from connection: SQLiteConnection) throws {
    try connection.transaction {
        let triggers = try connection.query("SELECT name FROM sqlite_schema WHERE type = 'trigger' AND name GLOB 'backup_version_*'")
        for row in triggers {
            let name = try #require(row.first?.textValue)
            try connection.execute("DROP TRIGGER \(name)")
        }
        try connection.execute("DROP TABLE backup_version")
    }
}

@Suite struct VaultBackupVersionTests {
    @Test func tracksChangesInAllVaultTables() throws {
        let fixture = try VaultFixture()
        let writer = try SQLiteConnection(url: fixture.paths.databaseFile, mode: .readWrite)
        let reader = fixture.database.connection
        let writes = [
            "UPDATE meta SET v = X'01' WHERE k = 'created'",
            "UPDATE keys SET added = added + 1 WHERE role = 'device'",
            "INSERT INTO files VALUES ('file', 'name', 1, 384, 0, 0, 'active', NULL, X'01', X'02')",
            "INSERT INTO links VALUES ('link', 'file', '~/example', NULL, NULL, 0, NULL, X'02')",
            "INSERT INTO folders VALUES ('folder', '~/folder', 0, X'02')",
            "INSERT INTO versions VALUES ('version', 'file', 1, 0, 0, 'update', X'01', X'02')",
            "INSERT INTO groups VALUES ('group', 1, 0, X'02')",
            "INSERT INTO file_groups VALUES ('file', 'group', X'02')",
            "INSERT INTO folder_groups VALUES ('folder', 'group', X'02')",
            "DELETE FROM folder_groups WHERE folder_id = 'folder'",
            "DELETE FROM file_groups WHERE file_id = 'file'",
            "DELETE FROM groups WHERE name = 'group'",
            "DELETE FROM versions WHERE id = 'version'",
            "DELETE FROM folders WHERE id = 'folder'",
            "DELETE FROM links WHERE id = 'link'",
            "DELETE FROM files WHERE id = 'file'",
        ]
        for sql in writes {
            let previous = try VaultDatabase.backupVersion(of: reader)
            #expect(try writer.run(sql) == 1)
            #expect(try VaultDatabase.backupVersion(of: reader) == previous + 1, "\(sql)")
        }
    }

    @Test func rollbackAndNoOpsLeaveTheVersionUnchanged() throws {
        enum Rejected: Error { case write }
        let fixture = try VaultFixture()
        let database = fixture.database
        let previous = try VaultDatabase.backupVersion(of: database.connection)
        #expect(throws: Rejected.write) {
            try database.write(.unchanged) { connection in
                try connection.run("DELETE FROM meta WHERE k = 'created'")
                throw Rejected.write
            }
        }
        try database.write(.unchanged) { connection in
            try connection.execute("SAVEPOINT pending; DELETE FROM meta WHERE k = 'created'; ROLLBACK TO pending; RELEASE pending")
            try connection.run("UPDATE meta SET v = v WHERE k = 'created'")
            try connection.run("DELETE FROM folders WHERE id = 'missing'")
        }
        #expect(try VaultDatabase.backupVersion(of: database.connection) == previous)
        #expect(try database.connection.query("SELECT k FROM meta WHERE k = 'created'") == [[.text("created")]])
    }

    @Test func openingAnExistingVaultStartsTrackingAndSnapshotsKeepTheirVersion() throws {
        let fixture = try VaultFixture()
        let original = fixture.database
        try removeBackupVersion(from: original.connection)
        let database = try fixture.vault.reopen()
        let initial = try VaultDatabase.backupVersion(of: database.connection)
        _ = try database.setUnlockTogether(true, group: "example")
        let saved = try VaultDatabase.backupVersion(of: database.connection)
        #expect(saved > initial)
        #expect(try VaultDatabase.backupVersion(of: fixture.vault.reopen().connection) == saved)

        let sqliteCopy = fixture.home.url.appending(path: "sqlite-copy")
        let epochCopy = fixture.home.url.appending(path: "epoch-copy")
        try database.connection.copySnapshot(to: sqliteCopy)
        try database.writeCopy(to: epochCopy)
        try database.deleteGroup("example")
        #expect(try VaultDatabase.backupVersion(of: database.connection) > saved)
        for url in [sqliteCopy, epochCopy] {
            let copy = try SQLiteConnection(url: url, mode: .readOnlyImmutable)
            #expect(try VaultDatabase.backupVersion(of: copy) == saved)
        }
    }

    @Test func rejectsAWriteAtTheLargestVersion() throws {
        let fixture = try VaultFixture()
        let connection = fixture.database.connection
        try connection.run("UPDATE backup_version SET version = ?", [.integer(Int64.max)])
        #expect(throws: SQLiteError.self) {
            try connection.run("DELETE FROM meta WHERE k = 'created'")
        }
        #expect(try VaultDatabase.backupVersion(of: connection) == Int64.max)
        #expect(try connection.query("SELECT k FROM meta WHERE k = 'created'") == [[.text("created")]])
    }
}
