import Foundation

/// A file as `shisa recover` reads it: the rows are not checked against their MACs, because recovery works without
/// the keychain. The recovery key's AES-GCM open authenticates the content.
public struct RecoverableFile: Sendable {
    public let file: VaultFile
    public let links: [VaultLink]
    public let ciphertext: Data
    public let versions: [RecoverableVersion]
}

/// Old content of a file, as `shisa recover` reads it. The document is bound to the file's id.
public struct RecoverableVersion: Sendable {
    public let version: VaultVersion
    public let ciphertext: Data
}

/// Reads `vault.sqlite` read-only with `immutable=1`, so a copy from a backup works and nothing is written next to it.
/// Reads formats 3, 4 and 5; it reads only the files with their groups, the links and the versions (formats 4 and 5 have
/// versions, format 3 has none; formats 3 and 4 keep a file's one group in `files.grp`).
public enum VaultRecoveryReader {
    private static func fileInfo(_ path: String) throws -> stat {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            let code = errno
            if code == ENOENT { throw VaultDatabaseError.missing(path) }
            throw FileIOError.posix(operation: "stat", path: path, errno: code)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw VaultStoreError.notRegularFile(path) }
        return info
    }

    public static func recoveryPublicKeys(at url: URL) throws -> RecoveryPublicKeys {
        let path = url.path(percentEncoded: false)
        let before = try fileInfo(path)
        try requireEmptyWAL(for: path)
        let connection = try VaultDatabase.wrap { try SQLiteConnection(url: url, mode: .readOnlyImmutable) }
        let rows = try VaultDatabase.wrap {
            try connection.query("SELECT \(KeyRow.columnList) FROM keys WHERE role = ?", [.text(KeyRow.recoveryRole)])
        }
        try requireEmptyWAL(for: path)
        let after = try fileInfo(path)
        guard before.st_dev == after.st_dev, before.st_ino == after.st_ino, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec
        else { throw VaultDatabaseError.uncheckpointedOrChanging }
        guard rows.count == 1, let row = rows.first.flatMap(KeyRow.init), row.type == RecipientType.recoveryMLKEMX25519 else {
            throw VaultDatabaseError.malformedRow(table: KeyRow.table, key: KeyRow.recoveryRole)
        }
        return try row.recoveryPublicKeys()
    }

    private static func requireEmptyWAL(for path: String) throws {
        let info: stat
        do {
            info = try fileInfo(path + "-wal")
        } catch VaultDatabaseError.missing {
            return
        }
        guard info.st_size == 0 else { throw VaultDatabaseError.uncheckpointedOrChanging }
    }

    public static func read(at url: URL) throws -> [RecoverableFile] {
        let path = url.path(percentEncoded: false)
        var info = stat()
        guard lstat(path, &info) == 0 else { throw VaultDatabaseError.missing(path) }
        let connection = try VaultDatabase.wrap { try SQLiteConnection(url: url, mode: .readOnlyImmutable) }
        return try VaultDatabase.wrap {
            let format = try connection.query("SELECT v FROM meta WHERE k = 'format'").first?.first
            let formatText: String? = if case .blob(let value) = format { String(decoding: value, as: UTF8.self) } else { nil }
            guard let formatText, let format = Int(formatText), VaultDatabase.readableFormatVersions.contains(format) else {
                throw VaultDatabaseError.unsupportedFormat(found: formatText)
            }
            let files = try format == VaultDatabase.formatVersion ? files(connection) : formatFourFiles(connection)
            let links = try connection.query("SELECT \(LinkRow.columnList) FROM links ORDER BY added, id").compactMap(LinkRow.init)
            let versions = try VaultDatabase.hasTable(Schema.versionsTable, in: connection)
                ? try connection.query("SELECT \(VersionRow.columnList) FROM versions ORDER BY replaced, id").compactMap(VersionRow.init)
                : []
            return files.map { row in
                RecoverableFile(file: row.record, links: links.map(\.record).filter { $0.fileID == row.record.id },
                                ciphertext: row.ciphertext,
                                versions: versions.filter { $0.record.fileID == row.record.id }
                                    .map { RecoverableVersion(version: $0.record, ciphertext: $0.ciphertext) })
            }
        }
    }

    private static func files(_ connection: SQLiteConnection) throws -> [FileRow] {
        let memberships = try connection.query("SELECT \(FileGroupRow.columnList) FROM file_groups").compactMap(FileGroupRow.init)
        let groups = Dictionary(grouping: memberships, by: \.owner)
        return try connection.query("SELECT \(FileRow.columnList) FROM files ORDER BY added, id").map { values in
            guard let row = FileRow(values) else {
                throw VaultDatabaseError.malformedRow(table: FileRow.table, key: values.first?.textValue ?? "")
            }
            var file = row.record
            file.groups = groups[file.id]?.map(\.group) ?? []
            return FileRow(record: file, ciphertext: row.ciphertext)
        }
    }

    private static func formatFourFiles(_ connection: SQLiteConnection) throws -> [FileRow] {
        try connection.query("SELECT \(FormatFourFileRow.columnList) FROM files ORDER BY added, id").map { values in
            guard let parsed = FormatFourFileRow(values) else {
                throw VaultDatabaseError.malformedRow(table: FileRow.table, key: values.first?.textValue ?? "")
            }
            var file = parsed.row.record
            file.groups = [parsed.group].compactMap { $0 }.filter { !$0.isEmpty }
            return FileRow(record: file, ciphertext: parsed.row.ciphertext)
        }
    }
}
