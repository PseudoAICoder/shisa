import CryptoKit
import Darwin
import Foundation

/// Moves a store to the current format, one step at a time. Before each step the store is copied to
/// `vault.sqlite.f<format>`, and the copy must read back the same rows before anything changes. Shisa never removes a
/// copy. Each step is one transaction that is refused if any row changed in a way the step does not allow, and no step
/// changes the bytes of a ciphertext.
///
/// - 3 to 4: adds the `folders` and `versions` tables.
/// - 4 to 5: moves each group out of `files.grp` and `folders.grp` into `file_groups` and `folder_groups`, adds the
///   `groups` table, and removes the `grp` columns. A row whose MAC is good gets the MAC of its new columns. A row whose
///   MAC fails keeps its old MAC, so it stays a row with a bad MAC (absent and reported), with its ciphertext; its group
///   is not trusted and stays only in the kept copy.
struct FormatMigration {
    let connection: SQLiteConnection
    let url: URL
    let key: SymmetricKey

    static func copyName(format: Int, attempt: Int) -> String {
        let base = "\(VaultDatabase.fileName).f\(format)"
        return attempt == 1 ? base : "\(base).\(attempt)"
    }

    static func copiedTables(format: Int) -> [(table: String, key: String)] {
        let common = [("meta", "k"), ("keys", "role"), ("files", "id"), ("links", "id")]
        return format == 3 ? common : common + [("folders", "id"), ("versions", "id")]
    }

    func run(from format: Int) throws {
        for step in format..<VaultDatabase.formatVersion {
            let rows = try VaultDatabase.wrap { try Self.rows(of: connection, format: step) }
            try keepCopy(format: step, matching: rows)
            try VaultDatabase.wrap {
                try connection.transaction {
                    switch step {
                    case 3: try addFoldersAndVersions(before: rows)
                    default: try moveGroups()
                    }
                }
                try VaultDatabase.checkpoint(connection)
            }
        }
    }

    private func addFoldersAndVersions(before rows: [String: [[SQLiteValue]]]) throws {
        try connection.execute(Schema.formatFourFolders)
        try connection.execute(Schema.versions)
        try setFormat(from: 3)
        var after = try Self.rows(of: connection, format: 3)
        after["meta"] = rows["meta"]
        guard after == rows else { throw StoreCopyError.storeChanged("a row other than the format row") }
    }

    private func moveGroups() throws {
        let unchanged = [("meta", "k"), ("keys", "role"), ("links", "id"), ("versions", "id")]
        let before = try Dictionary(uniqueKeysWithValues: unchanged.map { ($0.0, try connection.query("SELECT * FROM \($0.0) ORDER BY \($0.1)")) })
        let files = try GroupColumnMove(FormatFourFileRow.self, membership: FileGroupRow.self, connection: connection, key: key)
        let folders = try GroupColumnMove(FormatFourFolderRow.self, membership: FolderGroupRow.self, connection: connection, key: key)

        try connection.execute(Schema.groups)
        try connection.execute("ALTER TABLE files DROP COLUMN grp; ALTER TABLE folders DROP COLUMN grp")
        try files.apply()
        try folders.apply()
        try setFormat(from: 4)

        try files.check()
        try folders.check()
        for (table, key) in unchanged {
            var rows = try connection.query("SELECT * FROM \(table) ORDER BY \(key)")
            var expected = before[table] ?? []
            if table == "meta" {
                rows.removeAll { $0.first == .text("format") }
                expected.removeAll { $0.first == .text("format") }
            }
            guard rows == expected else { throw StoreCopyError.storeChanged("a row of \(table)") }
        }
        guard try connection.query("SELECT 1 FROM groups").isEmpty else { throw StoreCopyError.storeChanged("the groups table") }
    }

    private func setFormat(from old: Int) throws {
        let format = MetaRow(k: "format", v: Data("\(old + 1)".utf8))
        let changed = try connection.run(
            "UPDATE meta SET v = ?, mac = ? WHERE k = 'format' AND v = ?",
            [.blob(format.v), .blob(RowMAC.compute(table: MetaRow.table, columns: format.columns, key: key)), .blob(Data("\(old)".utf8))]
        )
        guard changed == 1 else { throw StoreCopyError.storeChanged("the format row") }
    }

    private func keepCopy(format: Int, matching rows: [String: [[SQLiteValue]]]) throws {
        let folder = URL(filePath: SQLiteConnection.resolvingFolder(of: url)).deletingLastPathComponent()
        var attempt = 1
        while true {
            let copy = folder.appending(path: Self.copyName(format: format, attempt: attempt))
            var info = stat()
            if lstat(copy.path(percentEncoded: false), &info) != 0 {
                try VaultDatabase.writeCopy(of: connection, to: copy)
                guard try Self.readBack(copy, format: format) == rows else {
                    throw StoreCopyError.differs("the format \(format) copy \(copy.lastPathComponent)")
                }
                return
            }
            if (info.st_mode & S_IFMT) == S_IFREG, (try? Self.readBack(copy, format: format)) == rows { return }
            attempt += 1
        }
    }

    private static func readBack(_ copy: URL, format: Int) throws -> [String: [[SQLiteValue]]] {
        let connection = try VaultDatabase.wrap { try SQLiteConnection(url: copy, mode: .readOnlyImmutable) }
        return try VaultDatabase.wrap {
            let check = try connection.query("PRAGMA integrity_check").compactMap { $0.first?.textValue }
            guard check == ["ok"] else { throw StoreCopyError.integrityCheck(check.prefix(3).joined(separator: "; ")) }
            return try rows(of: connection, format: format)
        }
    }

    private static func rows(of connection: SQLiteConnection, format: Int) throws -> [String: [[SQLiteValue]]] {
        var rows: [String: [[SQLiteValue]]] = [:]
        for (table, key) in copiedTables(format: format) {
            rows[table] = try connection.query("SELECT * FROM \(table) ORDER BY \(key)")
        }
        return rows
    }
}

/// The 4 to 5 step for one table with a `grp` column (`files` or `folders`): reads the rows before the column is
/// dropped, then writes the new MACs and the membership rows, and checks the result.
private struct GroupColumnMove<Row: FormatFourRow, Membership: MembershipRow> {
    let connection: SQLiteConnection
    let key: SymmetricKey
    let expectedRows: [[SQLiteValue]]
    let expectedMemberships: [[SQLiteValue]]
    let newMACs: [(id: String, mac: Data)]

    init(_ row: Row.Type, membership: Membership.Type, connection: SQLiteConnection, key: SymmetricKey) throws {
        self.connection = connection
        self.key = key
        var expectedRows: [[SQLiteValue]] = []
        var expectedMemberships: [[SQLiteValue]] = []
        var newMACs: [(id: String, mac: Data)] = []
        for values in try connection.query("SELECT \(Row.columnList), mac FROM \(Row.table) ORDER BY id") {
            var kept = values
            kept.remove(at: Row.groupIndex)
            if let parsed = Row(values), case .blob(let mac) = values[Row.columnCount],
               RowMAC.verify(mac, table: Row.table, columns: parsed.columns, key: key),
               case .text(let id) = values[0] {
                let newMAC = RowMAC.compute(table: Row.table, columns: Array(kept.dropLast()), key: key)
                kept[kept.count - 1] = .blob(newMAC)
                newMACs.append((id, newMAC))
                if let group = parsed.group, !group.isEmpty {
                    let membership = Membership(owner: id, group: group)
                    expectedMemberships.append(membership.columns + [.blob(RowMAC.compute(table: Membership.table, columns: membership.columns, key: key))])
                }
            }
            expectedRows.append(kept)
        }
        self.expectedRows = expectedRows
        self.expectedMemberships = expectedMemberships.sorted { $0[0].textValue ?? "" < $1[0].textValue ?? "" }
        self.newMACs = newMACs
    }

    var newColumnList: String {
        Row.columnNames.filter { $0 != "grp" }.joined(separator: ", ")
    }

    func apply() throws {
        for (id, mac) in newMACs {
            guard try connection.run("UPDATE \(Row.table) SET mac = ? WHERE id = ?", [.blob(mac), .text(id)]) == 1 else {
                throw StoreCopyError.storeChanged("the \(Row.table) row \(id)")
            }
        }
        for membership in expectedMemberships {
            try connection.run("INSERT INTO \(Membership.table) (\(Membership.columnList), mac) VALUES (?, ?, ?)", membership)
        }
    }

    func check() throws {
        guard try connection.query("SELECT \(newColumnList), mac FROM \(Row.table) ORDER BY id") == expectedRows else {
            throw StoreCopyError.storeChanged("a row of \(Row.table)")
        }
        let memberships = try connection.query("SELECT \(Membership.columnList), mac FROM \(Membership.table) ORDER BY \(Membership.columnNames[0])")
        guard memberships == expectedMemberships else { throw StoreCopyError.storeChanged("the rows of \(Membership.table)") }
    }
}

/// A format 3 or 4 row of a table with a `grp` column, read with its MAC over all its columns.
protocol FormatFourRow: MACRow {
    static var groupIndex: Int { get }
    var group: String? { get }
}

/// A `files` row of formats 3 and 4: the format 5 columns with `grp` after `mode`.
struct FormatFourFileRow: FormatFourRow {
    static let table = FileRow.table
    static let columnNames = ["id", "name", "size", "mode", "grp", "added", "updated", "state", "deleted_at", "ciphertext"]
    static let groupIndex = 4

    let row: FileRow
    let group: String?

    init?(_ values: [SQLiteValue]) {
        guard values.count >= Self.columnCount, let group = values[Self.groupIndex].optionalText else { return nil }
        var rest = Array(values.prefix(Self.columnCount))
        rest.remove(at: Self.groupIndex)
        guard let row = FileRow(rest) else { return nil }
        self.row = row
        self.group = group
    }

    var columns: [SQLiteValue] {
        var columns = row.columns
        columns.insert(group.map(SQLiteValue.text) ?? .null, at: Self.groupIndex)
        return columns
    }
}

/// A `folders` row of format 4: the format 5 columns with `grp` after `path`.
struct FormatFourFolderRow: FormatFourRow {
    static let table = FolderRow.table
    static let columnNames = ["id", "path", "grp", "added"]
    static let groupIndex = 2

    let row: FolderRow
    let group: String?

    init?(_ values: [SQLiteValue]) {
        guard values.count >= Self.columnCount, let group = values[Self.groupIndex].optionalText else { return nil }
        var rest = Array(values.prefix(Self.columnCount))
        rest.remove(at: Self.groupIndex)
        guard let row = FolderRow(rest) else { return nil }
        self.row = row
        self.group = group
    }

    var columns: [SQLiteValue] {
        var columns = row.columns
        columns.insert(group.map(SQLiteValue.text) ?? .null, at: Self.groupIndex)
        return columns
    }
}
