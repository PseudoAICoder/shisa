extension VaultDatabase {
    private static let backupVersionTable = "backup_version"

    static func backupVersion(of connection: SQLiteConnection) throws -> Int64 {
        let rows = try wrap { try connection.query("SELECT version FROM \(backupVersionTable)") }
        guard rows.count == 1, case .integer(let version)? = rows.first?.first, version > 0 else {
            throw VaultDatabaseError.malformedRow(table: backupVersionTable, key: "1")
        }
        return version
    }

    static func installBackupVersionIfNeeded(in connection: SQLiteConnection) throws {
        if try !hasTable(backupVersionTable, in: connection) {
            try wrap {
                try connection.transaction {
                    if try !hasTable(backupVersionTable, in: connection) {
                        try createBackupVersion(in: connection)
                    }
                }
            }
        }
        _ = try backupVersion(of: connection)
    }

    static func createBackupVersion(in connection: SQLiteConnection) throws {
        let versionedRows: [any MACRow.Type] = [
            MetaRow.self, KeyRow.self, FileRow.self, LinkRow.self, FolderRow.self, VersionRow.self,
            GroupRow.self, FileGroupRow.self, FolderGroupRow.self,
        ]
        try connection.execute("""
            CREATE TABLE \(backupVersionTable) (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                version INTEGER NOT NULL CHECK (version > 0)
            ) STRICT;
            INSERT INTO \(backupVersionTable) VALUES (1, 1);
            """)
        for row in versionedRows {
            let differences = (row.columnNames + ["mac"]).map { "OLD.\($0) IS NOT NEW.\($0)" }.joined(separator: " OR ")
            for operation in ["INSERT", "UPDATE", "DELETE"] {
                let condition = operation == "UPDATE" ? "WHEN \(differences)" : ""
                try connection.execute("""
                    CREATE TRIGGER backup_version_\(row.table)_\(operation.lowercased())
                    AFTER \(operation) ON \(row.table) \(condition)
                    BEGIN
                        UPDATE \(backupVersionTable) SET version = version + 1 WHERE id = 1 AND version < \(Int64.max);
                        SELECT RAISE(ABORT, 'cannot advance the vault backup version') WHERE changes() != 1;
                    END;
                    """)
            }
        }
    }
}
