import Darwin
import CryptoKit
import Foundation
import Synchronization

public struct IntegrityFailure: Codable, Hashable, Sendable {
    public let table: String
    public let key: String

    public init(table: String, key: String) {
        self.table = table
        self.key = key
    }
}

public enum VaultDatabaseError: Error, Equatable, Sendable {
    case exists(String)
    case missing(String)
    case uncheckpointedOrChanging
    case unsupportedFormat(found: String?)
    case integrity(IntegrityFailure)
    case invalidPublicKey
    case fileNotFound(String)
    case linkNotFound(String)
    case fileActive(String)
    case fileDeleted(String)
    case malformedRow(table: String, key: String)
    case incompleteFormat(format: Int, missingTable: String)
    case versionNotKept(String)
    case database(SQLiteError)
}

/// The result of new content for a file: the updated row and the version that keeps the content it replaced.
public struct ContentChange: Equatable, Sendable {
    public let file: VaultFile
    public let version: VaultVersion
}

/// `vault.sqlite` (spec 4.4a). Only the daemon writes it. Vault data rows carry MACs under the integrity key; a `meta` or
/// `keys` row with a bad MAC stops `open`, and a row of any other table with a bad MAC is treated as absent and passed
/// to `onIntegrityFailure` once.
public final class VaultDatabase: Sendable {
    public static let fileName = "vault.sqlite"
    public static let formatVersion = 5
    public static let migratableFormatVersions = [3, 4]
    public static let readableFormatVersions = migratableFormatVersions + [formatVersion]
    public static let maxCiphertextSize = 4 << 20

    public let url: URL
    public let recipients: RecipientPublicKeys
    public let epoch: Int
    let connection: SQLiteConnection
    let key: SymmetricKey
    private let onIntegrityFailure: @Sendable (IntegrityFailure) -> Void
    private let reported = Mutex(Set<IntegrityFailure>())

    enum GrantEffect {
        case unchanged
        case revoke(String, GrantEndReason)
    }

    private struct Session: Sendable {
        let grants: GrantTable
        let recordEnd: @Sendable (EndedGrant) -> Void
        let checkpointFailed: @Sendable (any Error) -> Void
    }

    private let session = Mutex<Session?>(nil)

    package func bind(
        grants: GrantTable, recordEnd: @escaping @Sendable (EndedGrant) -> Void,
        checkpointFailed: @escaping @Sendable (any Error) -> Void
    ) {
        session.withLock { current in
            precondition(current == nil || current?.grants === grants)
            current = Session(grants: grants, recordEnd: recordEnd, checkpointFailed: checkpointFailed)
        }
    }

    private init(
        url: URL, connection: SQLiteConnection, key: SymmetricKey, recipients: RecipientPublicKeys, epoch: Int,
        onIntegrityFailure: @escaping @Sendable (IntegrityFailure) -> Void
    ) {
        self.url = url
        self.connection = connection
        self.key = key
        self.recipients = recipients
        self.epoch = epoch
        self.onIntegrityFailure = onIntegrityFailure
    }

    /// Creates a new store. Refuses when `url` exists.
    public static func create(
        at url: URL, integrityKey: SymmetricKey, recipients: RecipientPublicKeys, epoch: Int, now: Date = Date(),
        onIntegrityFailure: @escaping @Sendable (IntegrityFailure) -> Void = { _ in }
    ) throws -> VaultDatabase {
        let path = url.path(percentEncoded: false)
        var info = stat()
        guard lstat(path, &info) != 0 else { throw VaultDatabaseError.exists(path) }
        try FileIO.ensureDirectory(url.deletingLastPathComponent())
        let descriptor = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, FileIO.fileMode)
        guard descriptor >= 0 else { throw FileIOError.posix(operation: "open", path: path, errno: errno) }
        Darwin.close(descriptor)
        do {
            let connection = try wrap { try SQLiteConnection(url: url, mode: .readWrite) }
            try configure(connection)
            try wrap {
                try connection.transaction {
                    try connection.execute(Schema.create)
                    let created = now.epochSeconds
                    for (name, value) in [("format", "\(formatVersion)"), ("epoch", "\(epoch)"), ("created", "\(created)")] {
                        try insert(MetaRow(k: name, v: Data(value.utf8)), into: connection, key: integrityKey)
                    }
                    try insert(KeyRow(device: recipients.device, added: created), into: connection, key: integrityKey)
                    try insert(KeyRow(recovery: recipients.recovery, added: created), into: connection, key: integrityKey)
                    try createBackupVersion(in: connection)
                }
                try checkpoint(connection)
            }
            return VaultDatabase(url: url, connection: connection, key: integrityKey, recipients: recipients, epoch: epoch,
                                 onIntegrityFailure: onIntegrityFailure)
        } catch {
            for suffix in ["", "-wal", "-shm"] { unlink(path + suffix) }
            throw error
        }
    }

    /// Opens an existing store and checks the MAC of every `meta` and `keys` row. A store in an older format moves to
    /// the current one a step at a time (3 to 4, 4 to 5). Before each step the store is copied to `vault.sqlite.f<format>`
    /// (kept, never removed) and the copy is read back.
    public static func open(
        at url: URL, integrityKey: SymmetricKey,
        onIntegrityFailure: @escaping @Sendable (IntegrityFailure) -> Void = { _ in }
    ) throws -> VaultDatabase {
        let path = url.path(percentEncoded: false)
        var info = stat()
        guard lstat(path, &info) == 0 else { throw VaultDatabaseError.missing(path) }
        let connection = try wrap { try SQLiteConnection(url: url, mode: .readWrite) }
        try configure(connection)
        let meta = try wrap { try connection.query("SELECT k, v, mac FROM meta") }
        var values: [String: Data] = [:]
        for row in meta {
            guard let parsed = MetaRow(row), case .blob(let mac) = row[2] else {
                throw VaultDatabaseError.malformedRow(table: MetaRow.table, key: row.first?.textValue ?? "")
            }
            guard RowMAC.verify(mac, table: MetaRow.table, columns: parsed.columns, key: integrityKey) else {
                throw VaultDatabaseError.integrity(IntegrityFailure(table: MetaRow.table, key: parsed.k))
            }
            values[parsed.k] = parsed.v
        }
        let formatText = values["format"].map { String(decoding: $0, as: UTF8.self) }
        guard let format = formatText.flatMap(Int.init), readableFormatVersions.contains(format), formatText == "\(format)" else {
            throw VaultDatabaseError.unsupportedFormat(found: formatText)
        }
        for table in Schema.requiredTables(format: format) {
            try requireTable(table, format: format, in: connection)
        }
        if format != formatVersion {
            try FormatMigration(connection: connection, url: url, key: integrityKey).run(from: format)
        }
        guard let epochText = values["epoch"].map({ String(decoding: $0, as: UTF8.self) }), let epoch = Int(epochText) else {
            throw VaultDatabaseError.malformedRow(table: MetaRow.table, key: "epoch")
        }
        let recipients = try readRecipients(connection, key: integrityKey)
        try installBackupVersionIfNeeded(in: connection)
        try? checkpoint(connection)
        return VaultDatabase(url: url, connection: connection, key: integrityKey, recipients: recipients, epoch: epoch,
                             onIntegrityFailure: onIntegrityFailure)
    }

    static func requireTable(_ name: String, format: Int, in connection: SQLiteConnection) throws {
        guard try hasTable(name, in: connection) else { throw VaultDatabaseError.incompleteFormat(format: format, missingTable: name) }
    }

    static func hasTable(_ name: String, in connection: SQLiteConnection) throws -> Bool {
        try wrap { try !connection.query("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", [.text(name)]).isEmpty }
    }

    static func configure(_ connection: SQLiteConnection) throws {
        try wrap {
            try connection.execute("PRAGMA journal_mode=WAL")
            try connection.execute("PRAGMA synchronous=FULL")
            try connection.execute("PRAGMA wal_autocheckpoint=0")
            try connection.execute("PRAGMA foreign_keys=ON")
            try connection.execute("PRAGMA secure_delete=ON")
        }
    }

    static func checkpoint(_ connection: SQLiteConnection) throws {
        try connection.truncateWAL()
    }

    static func wrap<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as SQLiteError {
            throw VaultDatabaseError.database(error)
        }
    }

    static func readRecipients(_ connection: SQLiteConnection, key: SymmetricKey) throws -> RecipientPublicKeys {
        let rows = try wrap { try connection.query("SELECT \(KeyRow.columnList), mac FROM keys") }
        var device: DevicePublicKeys?
        var recovery: RecoveryPublicKeys?
        for row in rows {
            guard let parsed = KeyRow(row), case .blob(let mac) = row[KeyRow.columnCount] else {
                throw VaultDatabaseError.malformedRow(table: KeyRow.table, key: row.first?.textValue ?? "")
            }
            guard RowMAC.verify(mac, table: KeyRow.table, columns: parsed.columns, key: key) else {
                throw VaultDatabaseError.integrity(IntegrityFailure(table: KeyRow.table, key: parsed.role))
            }
            switch (parsed.role, parsed.type) {
            case (KeyRow.deviceRole, _):
                device = try parsed.devicePublicKeys()
            case (KeyRow.recoveryRole, RecipientType.recoveryMLKEMX25519):
                recovery = try parsed.recoveryPublicKeys()
            default:
                throw VaultDatabaseError.malformedRow(table: KeyRow.table, key: parsed.role)
            }
        }
        guard let device, let recovery else { throw VaultDatabaseError.malformedRow(table: KeyRow.table, key: "device/recovery") }
        return RecipientPublicKeys(device: device, recovery: recovery)
    }

    static func insert(_ row: some MACRow, into connection: SQLiteConnection, key: SymmetricKey) throws {
        let columns = row.columns
        let placeholders = Array(repeating: "?", count: columns.count + 1).joined(separator: ", ")
        try connection.run(
            "INSERT INTO \(type(of: row).table) (\(type(of: row).columnList), mac) VALUES (\(placeholders))",
            columns + [.blob(RowMAC.compute(table: type(of: row).table, columns: columns, key: key))]
        )
    }

    func write<T>(_ effect: GrantEffect, _ body: (SQLiteConnection) throws -> T) throws -> T {
        let session = session.withLock { $0 }
        let value = try Self.wrap {
            try connection.transaction {
                let result = try body(connection)
                if let session, case let .revoke(fileID, reason) = effect {
                    let ended = session.grants.revoke(fileID, reason: reason)
                    if !ended.isEmpty {
                        connection.afterTransaction {
                            session.grants.reported(ended).forEach(session.recordEnd)
                        }
                    }
                }
                return result
            }
        }
        do {
            try Self.wrap { try Self.checkpoint(connection) }
        } catch {
            guard let session else { throw error }
            session.checkpointFailed(error)
        }
        return value
    }

    func read<T>(_ body: (SQLiteConnection) throws -> T) throws -> T {
        try Self.wrap { try body(connection) }
    }

    private func verified<Row: MACRow>(_ rows: [[SQLiteValue]], as type: Row.Type) -> [Row] {
        rows.compactMap { row in
            let key = row.prefix(Row.keyColumnCount).map { $0.textValue ?? "" }.joined(separator: "/")
            guard let parsed = Row(row), case .blob(let mac) = row[Row.columnCount],
                  RowMAC.verify(mac, table: Row.table, columns: parsed.columns, key: self.key)
            else {
                report(IntegrityFailure(table: Row.table, key: key))
                return nil
            }
            return parsed
        }
    }

    private func report(_ failure: IntegrityFailure) {
        let fresh = reported.withLock { $0.insert(failure).inserted }
        if fresh {
            connection.afterTransaction { [onIntegrityFailure] in onIntegrityFailure(failure) }
        }
    }

    /// The verified `files` rows, each with the groups of its verified `file_groups` rows.
    func fileRows(_ connection: SQLiteConnection, id: String? = nil) throws -> [FileRow] {
        let sql = "SELECT \(FileRow.columnList), mac FROM files" + (id == nil ? " ORDER BY added, rowid" : " WHERE id = ?")
        let rows = verified(try connection.query(sql, id.map { [.text($0)] } ?? []), as: FileRow.self)
        let groups = Dictionary(grouping: try memberships(FileGroupRow.self, connection, owner: id), by: \.owner)
        return rows.map { row in
            var file = row.record
            file.groups = groups[file.id]?.map(\.group) ?? []
            return FileRow(record: file, ciphertext: row.ciphertext)
        }
    }

    private func memberships<Row: MembershipRow>(_ type: Row.Type, _ connection: SQLiteConnection, owner: String? = nil) throws -> [Row] {
        let sql = "SELECT \(Row.columnList), mac FROM \(Row.table)" + (owner == nil ? "" : " WHERE \(Row.columnNames[0]) = ?")
        return verified(try connection.query(sql, owner.map { [.text($0)] } ?? []), as: Row.self)
    }

    private func groupRows(_ connection: SQLiteConnection) throws -> [GroupRow] {
        try verified(connection.query("SELECT \(GroupRow.columnList), mac FROM groups ORDER BY name"), as: GroupRow.self)
    }

    private func linkRows(_ connection: SQLiteConnection, id: String? = nil) throws -> [LinkRow] {
        let sql = "SELECT \(LinkRow.columnList), mac FROM links" + (id == nil ? " ORDER BY added, rowid" : " WHERE id = ?")
        return verified(try connection.query(sql, id.map { [.text($0)] } ?? []), as: LinkRow.self)
    }

    private func folderRows(_ connection: SQLiteConnection) throws -> [FolderRow] {
        let rows = verified(try connection.query("SELECT \(FolderRow.columnList), mac FROM folders ORDER BY added, rowid"), as: FolderRow.self)
        let groups = Dictionary(grouping: try memberships(FolderGroupRow.self, connection), by: \.owner)
        return rows.map { row in
            var folder = row.record
            folder.groups = groups[folder.id]?.map(\.group) ?? []
            return FolderRow(record: folder)
        }
    }

    func versionRows(_ connection: SQLiteConnection, id: String? = nil) throws -> [VersionRow] {
        let sql = "SELECT \(VersionRow.columnList), mac FROM versions" + (id == nil ? " ORDER BY replaced, rowid" : " WHERE id = ?")
        return verified(try connection.query(sql, id.map { [.text($0)] } ?? []), as: VersionRow.self)
    }

    /// True when the store has no file, no deleted file, no version and no watched folder. It counts a row that fails its
    /// MAC too, because such a row can still hold a secret.
    public func hasNoEntry() throws -> Bool {
        try read { connection in
            try [FileRow.table, LinkRow.table, VersionRow.table, FolderRow.table].allSatisfy { table in
                try connection.query("SELECT 1 FROM \(table) LIMIT 1").isEmpty
            }
        }
    }

    /// Closes the store for good. Each later use throws.
    public func close() {
        connection.close()
    }

    /// Closes the store for good, as one complete file with no `-wal` and `-shm` file beside it, so it can be renamed.
    /// Throws when the file would not be complete; the store then stays open.
    public func closeAsOneFile() throws {
        try Self.wrap { try connection.closeAsOneFile() }
    }

    public var isClosed: Bool { connection.isClosed }

    /// The verified files, links, watched folders, versions and group settings, with the verified group memberships.
    /// A link or version whose file is absent is absent too.
    public func catalog() throws -> VaultCatalog {
        try read { connection in
            VaultCatalog(files: try fileRows(connection).map(\.record), links: try linkRows(connection).map(\.record),
                         folders: try folderRows(connection).map(\.record), versions: try versionRows(connection).map(\.record),
                         groups: try groupRows(connection).map(\.record))
        }
    }

    /// The stored document of a version, after its row MAC is checked. It is bound to the version's file id.
    public func versionDocument(id: String) throws -> (version: VaultVersion, document: StoreDocument) {
        let row = try read { try versionRows($0, id: id).first }
        guard let row else { throw VaultDatabaseError.versionNotKept(id) }
        return (row.record, try StoreDocument.decode(row.ciphertext))
    }

    /// Inserts a watched folder's row and a `folder_groups` row for each of its groups, in one transaction.
    public func insert(folder: VaultFolder) throws {
        try write(.unchanged) { connection in
            try Self.insert(FolderRow(record: folder), into: connection, key: key)
            for group in folder.groups {
                try Self.insert(FolderGroupRow(owner: folder.id, group: group), into: connection, key: key)
            }
        }
    }

    /// Removes a watched folder's row and its `folder_groups` rows. Returns false when no row has that id.
    @discardableResult
    public func removeFolder(id: String) throws -> Bool {
        try write(.unchanged) { connection in
            try connection.run("DELETE FROM folder_groups WHERE folder_id = ?", [.text(id)])
            return try connection.run("DELETE FROM folders WHERE id = ?", [.text(id)]) > 0
        }
    }

    public func file(id: String) throws -> VaultFile? {
        try read { try fileRows($0, id: id).first?.record }
    }

    public func link(id: String) throws -> VaultLink? {
        try read { connection in
            guard let link = try linkRows(connection, id: id).first?.record,
                  try fileRows(connection, id: link.fileID).first != nil
            else { return nil }
            return link
        }
    }

    /// The stored document of an active file, after its row MAC is checked.
    public func document(fileID: String) throws -> StoreDocument {
        let row = try read { try fileRows($0, id: fileID).first }
        guard let row else { throw VaultDatabaseError.fileNotFound(fileID) }
        guard row.record.state == .active else { throw VaultDatabaseError.fileDeleted(fileID) }
        return try StoreDocument.decode(row.ciphertext)
    }

    /// Inserts a file, a `file_groups` row for each of its groups, and its first link in one transaction. `replacing`
    /// names links of deleted files at the same path: they are removed in that transaction, and their files stay in the
    /// vault. A link of an active file is refused.
    public func insert(file: VaultFile, document: StoreDocument, link: VaultLink, replacing replaced: [VaultLink] = []) throws {
        let ciphertext = try document.encoded()
        try write(.unchanged) { connection in
            for old in replaced {
                guard let row = try linkRows(connection, id: old.id).first else { throw VaultDatabaseError.linkNotFound(old.id) }
                guard try requireFile(connection, id: row.record.fileID).record.state == .deleted else {
                    throw VaultDatabaseError.fileActive(row.record.fileID)
                }
                try connection.run("DELETE FROM links WHERE id = ?", [.text(old.id)])
            }
            try Self.insert(FileRow(record: file, ciphertext: ciphertext), into: connection, key: key)
            for group in file.groups {
                try Self.insert(FileGroupRow(owner: file.id, group: group), into: connection, key: key)
            }
            try Self.insert(LinkRow(record: link), into: connection, key: key)
        }
    }

    /// Replaces the ciphertext of an active file. In the same transaction the old ciphertext is first copied to a
    /// `versions` row and read back; the file row changes only when the copy holds the same bytes.
    @discardableResult
    public func replaceContent(
        fileID: String, document: StoreDocument, size: Int, cause: VersionCause, now: Date = Date()
    ) throws -> ContentChange {
        try replaceContent(fileID: fileID, document: document, size: size, cause: cause, now: now, reviving: nil)
    }

    func replaceContent(
        fileID: String, document: StoreDocument, size: Int, cause: VersionCause, now: Date, reviving link: VaultLink?
    ) throws -> ContentChange {
        let ciphertext = try document.encoded()
        return try write(.revoke(fileID, .updated)) { connection in
            let current = try requireFile(connection, id: fileID)
            var file = current.record
            if let link {
                guard file.state == .deleted else { throw VaultDatabaseError.fileActive(fileID) }
                guard link.fileID == fileID, try linkRows(connection, id: link.id).first?.record == link else {
                    throw VaultDatabaseError.linkNotFound(link.id)
                }
                file.state = .active
                file.deletedAt = nil
            } else if file.state == .deleted {
                throw VaultDatabaseError.fileDeleted(fileID)
            }
            let version = VaultVersion(id: try freshVersionID(connection), fileID: fileID, size: file.size, stored: file.updated,
                                       replaced: now, cause: cause)
            try Self.insert(VersionRow(record: version, ciphertext: current.ciphertext), into: connection, key: key)
            guard try versionRows(connection, id: version.id).first?.ciphertext == current.ciphertext else {
                throw VaultDatabaseError.versionNotKept(fileID)
            }
            file.size = size
            file.updated = now.wholeSeconds
            try replace(FileRow(record: file, ciphertext: ciphertext), in: connection)
            return ContentChange(file: file, version: version)
        }
    }

    private func freshVersionID(_ connection: SQLiteConnection) throws -> String {
        while true {
            let id = VaultID.make()
            if try connection.query("SELECT 1 FROM versions WHERE id = ?", [.text(id)]).isEmpty { return id }
        }
    }

    /// Removes the versions of `fileIDs`, or of every file when `fileIDs` is nil. Returns the removed versions.
    @discardableResult
    public func purgeVersions(fileIDs: [String]?) throws -> [VaultVersion] {
        try write(.unchanged) { connection in
            let removed = try versionRows(connection).map(\.record).filter { fileIDs?.contains($0.fileID) ?? true }
            for version in removed { try connection.run("DELETE FROM versions WHERE id = ?", [.text(version.id)]) }
            return removed
        }
    }

    @discardableResult
    public func updateLink(id: String, path: String, device: Int64?, inode: Int64?, seen: Date?) throws -> VaultLink {
        try write(.unchanged) { connection in
            guard var link = try linkRows(connection, id: id).first?.record else { throw VaultDatabaseError.linkNotFound(id) }
            link.path = path
            link.device = device
            link.inode = inode
            link.seen = seen?.wholeSeconds
            try replace(LinkRow(record: link), in: connection)
            return link
        }
    }

    /// Marks a file deleted. With `removingLink`, also removes that link and the file's `file_groups` rows in the same
    /// transaction (used by unprotect).
    @discardableResult
    public func markDeleted(fileID: String, removingLink linkID: String? = nil, now: Date = Date()) throws -> VaultFile {
        try write(.revoke(fileID, linkID == nil ? .deleted : .unprotected)) { connection in
            var file = try requireFile(connection, id: fileID).record
            if let linkID {
                guard let link = try linkRows(connection, id: linkID).first, link.record.fileID == fileID else {
                    throw VaultDatabaseError.linkNotFound(linkID)
                }
                try connection.run("DELETE FROM links WHERE id = ?", [.text(linkID)])
                try connection.run("DELETE FROM file_groups WHERE file_id = ?", [.text(fileID)])
                file.groups = []
            }
            if file.state == .active {
                file.state = .deleted
                file.deletedAt = now.wholeSeconds
                try replace(FileRow(record: file, ciphertext: try requireFile(connection, id: fileID).ciphertext), in: connection)
            }
            return file
        }
    }

    /// Marks a file deleted because its link was removed or moved to a Trash. The link row stays with its last path
    /// outside a Trash, so `undelete` can put the link back there; its device and inode are cleared.
    @discardableResult
    public func markRemoved(fileID: String, linkID: String, now: Date = Date()) throws -> VaultFile {
        try write(.revoke(fileID, .deleted)) { connection in
            let row = try requireFile(connection, id: fileID)
            guard var link = try linkRows(connection, id: linkID).first?.record, link.fileID == fileID else {
                throw VaultDatabaseError.linkNotFound(linkID)
            }
            link.device = nil
            link.inode = nil
            link.seen = now.wholeSeconds
            try replace(LinkRow(record: link), in: connection)
            var file = row.record
            guard file.state == .active else { return file }
            file.state = .deleted
            file.deletedAt = now.wholeSeconds
            try replace(FileRow(record: file, ciphertext: row.ciphertext), in: connection)
            return file
        }
    }

    @discardableResult
    public func markActive(fileID: String, now: Date = Date()) throws -> VaultFile {
        try write(.unchanged) { connection in
            let row = try requireFile(connection, id: fileID)
            var file = row.record
            guard file.state == .deleted else { return file }
            file.state = .active
            file.deletedAt = nil
            file.updated = now.wholeSeconds
            try replace(FileRow(record: file, ciphertext: row.ciphertext), in: connection)
            return file
        }
    }

    /// Removes a deleted file, its links, its versions, its group memberships and its ciphertext. Refuses an active file.
    public func purge(fileID: String) throws {
        try write(.revoke(fileID, .deleted)) { connection in
            let file = try requireFile(connection, id: fileID).record
            guard file.state == .deleted else { throw VaultDatabaseError.fileActive(fileID) }
            try connection.run("DELETE FROM links WHERE file_id = ?", [.text(fileID)])
            try connection.run("DELETE FROM file_groups WHERE file_id = ?", [.text(fileID)])
            try connection.run("DELETE FROM versions WHERE file_id = ?", [.text(fileID)])
            try connection.run("DELETE FROM files WHERE id = ?", [.text(fileID)])
        }
    }

    /// Removes a file whose links were never placed on disk: the rows of a `protect` that did not finish.
    /// `restoring` puts back the links of deleted files that the `protect` replaced.
    @discardableResult
    func discardUnplaced(fileID: String, restoring replaced: [VaultLink] = []) throws -> Bool {
        try write(.unchanged) { connection in
            let links = try connection.query("SELECT dev, ino FROM links WHERE file_id = ?", [.text(fileID)])
            guard links.allSatisfy({ $0[0] == .null || $0[1] == .null }) else { return false }
            try connection.run("DELETE FROM links WHERE file_id = ?", [.text(fileID)])
            try connection.run("DELETE FROM file_groups WHERE file_id = ?", [.text(fileID)])
            let removed = try connection.run("DELETE FROM files WHERE id = ?", [.text(fileID)]) > 0
            for link in replaced where try fileRows(connection, id: link.fileID).first != nil {
                try Self.insert(LinkRow(record: link), into: connection, key: key)
            }
            return removed
        }
    }

    /// Puts each file in `group`. A file that is already in it is left as it is. Returns the ids of the files that were
    /// not in it before. Refuses an id whose `files` row is absent or fails its MAC check; then nothing changes.
    @discardableResult
    public func addFiles(_ fileIDs: [String], toGroup group: String) throws -> [String] {
        try write(.unchanged) { connection in
            var added: [String] = []
            for fileID in Set(fileIDs).sorted() {
                guard try !requireFile(connection, id: fileID).record.groups.contains(group) else { continue }
                try connection.run("DELETE FROM file_groups WHERE file_id = ? AND grp = ?", [.text(fileID), .text(group)])
                try Self.insert(FileGroupRow(owner: fileID, group: group), into: connection, key: key)
                added.append(fileID)
            }
            return added
        }
    }

    /// Takes each file out of `group`. Returns the ids of the files that were in it.
    @discardableResult
    public func removeFiles(_ fileIDs: [String], fromGroup group: String) throws -> [String] {
        try write(.unchanged) { connection in
            try Set(fileIDs).sorted().filter { fileID in
                let rows = try connection.query("SELECT grp FROM file_groups WHERE file_id = ?", [.text(fileID)])
                let names = Self.groupSpellings(in: rows, matching: group)
                for name in names {
                    try connection.run("DELETE FROM file_groups WHERE file_id = ? AND grp = ?", [.text(fileID), .text(name)])
                }
                return !names.isEmpty
            }
        }
    }

    /// Sets or clears the unlock-together mark of `group`, in its `groups` row. The group needs no members. When the
    /// mark is already as asked, nothing changes and the current row is returned.
    @discardableResult
    public func setUnlockTogether(_ unlockTogether: Bool, group: String, now: Date = Date()) throws -> VaultGroup {
        try write(.unchanged) { connection in
            let current = try groupRows(connection).first { $0.record.name == group }?.record
            if let current, current.unlockTogether == unlockTogether {
                return current
            }
            let record = VaultGroup(name: current?.name ?? group, unlockTogether: unlockTogether, changed: now)
            let rows = try connection.query("SELECT name FROM groups")
            for name in Self.groupSpellings(in: rows, matching: group) {
                try connection.run("DELETE FROM groups WHERE name = ?", [.text(name)])
            }
            try Self.insert(GroupRow(record: record), into: connection, key: key)
            return record
        }
    }

    public func deleteGroup(_ group: String) throws {
        try write(.unchanged) { connection in
            let rows = try connection.query("""
                SELECT grp FROM file_groups
                UNION SELECT grp FROM folder_groups
                UNION SELECT name FROM groups
                """)
            for name in Self.groupSpellings(in: rows, matching: group) {
                try connection.run("DELETE FROM file_groups WHERE grp = ?", [.text(name)])
                try connection.run("DELETE FROM folder_groups WHERE grp = ?", [.text(name)])
                try connection.run("DELETE FROM groups WHERE name = ?", [.text(name)])
            }
        }
    }

    private static func groupSpellings(in rows: [[SQLiteValue]], matching group: String) -> [String] {
        rows.compactMap { row in
            guard case .text(let name) = row[0], name == group else { return nil }
            return name
        }
    }

    private func requireFile(_ connection: SQLiteConnection, id: String) throws -> FileRow {
        guard let row = try fileRows(connection, id: id).first else { throw VaultDatabaseError.fileNotFound(id) }
        return row
    }

    func mac(_ row: some MACRow) -> Data {
        RowMAC.compute(table: type(of: row).table, columns: row.columns, key: key)
    }

    func replace<Row: MACRow>(_ row: Row, in connection: SQLiteConnection) throws {
        let columns = row.columns
        let assignments = Row.columnNames.dropFirst().map { "\($0) = ?" }.joined(separator: ", ")
        try connection.run(
            "UPDATE \(Row.table) SET \(assignments), mac = ? WHERE \(Row.columnNames[0]) = ?",
            Array(columns.dropFirst()) + [.blob(mac(row)), columns[0]]
        )
    }
}

enum Schema {
    static let create = """
        CREATE TABLE meta (
            k TEXT PRIMARY KEY NOT NULL,
            v BLOB NOT NULL,
            mac BLOB NOT NULL
        ) STRICT;
        CREATE TABLE keys (
            role TEXT PRIMARY KEY NOT NULL CHECK (role IN ('device', 'recovery')),
            type TEXT NOT NULL,
            mlkem_public BLOB NOT NULL,
            ec_public BLOB NOT NULL,
            added INTEGER NOT NULL,
            mac BLOB NOT NULL
        ) STRICT;
        CREATE TABLE files (
            id TEXT PRIMARY KEY NOT NULL,
            name TEXT NOT NULL,
            size INTEGER NOT NULL,
            mode INTEGER NOT NULL,
            added INTEGER NOT NULL,
            updated INTEGER NOT NULL,
            state TEXT NOT NULL CHECK (state IN ('active', 'deleted')),
            deleted_at INTEGER,
            ciphertext BLOB NOT NULL,
            mac BLOB NOT NULL
        ) STRICT;
        CREATE TABLE links (
            id TEXT PRIMARY KEY NOT NULL,
            file_id TEXT NOT NULL REFERENCES files(id),
            path TEXT NOT NULL,
            dev INTEGER,
            ino INTEGER,
            added INTEGER NOT NULL,
            seen INTEGER,
            mac BLOB NOT NULL
        ) STRICT;
        CREATE INDEX links_file_id ON links(file_id);
        CREATE TABLE folders (
            id TEXT PRIMARY KEY NOT NULL,
            path TEXT NOT NULL UNIQUE,
            added INTEGER NOT NULL,
            mac BLOB NOT NULL
        ) STRICT;
        """ + versions + groups

    static let versionsTable = "versions"

    /// The tables that a store of `format` must have before it is opened or moved to the next format.
    static func requiredTables(format: Int) -> [String] {
        switch format {
        case 4: [versionsTable]
        case 5: [versionsTable, FileGroupRow.table, FolderGroupRow.table, GroupRow.table]
        default: []
        }
    }

    static let formatFourFolders = """
        CREATE TABLE folders (
            id TEXT PRIMARY KEY NOT NULL,
            path TEXT NOT NULL UNIQUE,
            grp TEXT,
            added INTEGER NOT NULL,
            mac BLOB NOT NULL
        ) STRICT;
        """

    static let versions = """
        CREATE TABLE versions (
            id TEXT PRIMARY KEY NOT NULL,
            file_id TEXT NOT NULL REFERENCES files(id),
            size INTEGER NOT NULL,
            stored INTEGER NOT NULL,
            replaced INTEGER NOT NULL,
            cause TEXT NOT NULL CHECK (cause IN ('reimport', 'update')),
            ciphertext BLOB NOT NULL,
            mac BLOB NOT NULL
        ) STRICT;
        CREATE INDEX versions_file_id ON versions(file_id);
        """

    static let groups = """
        CREATE TABLE file_groups (
            file_id TEXT NOT NULL REFERENCES files(id),
            grp TEXT NOT NULL,
            mac BLOB NOT NULL,
            PRIMARY KEY (file_id, grp)
        ) STRICT;
        CREATE TABLE folder_groups (
            folder_id TEXT NOT NULL REFERENCES folders(id),
            grp TEXT NOT NULL,
            mac BLOB NOT NULL,
            PRIMARY KEY (folder_id, grp)
        ) STRICT;
        CREATE TABLE groups (
            name TEXT PRIMARY KEY NOT NULL,
            unlock_together INTEGER NOT NULL CHECK (unlock_together IN (0, 1)),
            changed INTEGER NOT NULL,
            mac BLOB NOT NULL
        ) STRICT;
        """
}

protocol MACRow {
    static var table: String { get }
    static var columnNames: [String] { get }
    static var keyColumnCount: Int { get }
    var columns: [SQLiteValue] { get }
    init?(_ row: [SQLiteValue])
}

extension MACRow {
    static var columnList: String { columnNames.joined(separator: ", ") }
    static var columnCount: Int { columnNames.count }
    static var keyColumnCount: Int { 1 }
}

struct MetaRow: MACRow {
    static let table = "meta"
    static let columnNames = ["k", "v"]

    let k: String
    let v: Data

    init(k: String, v: Data) {
        self.k = k
        self.v = v
    }

    init?(_ row: [SQLiteValue]) {
        guard row.count >= 2, case .text(let k) = row[0], case .blob(let v) = row[1] else { return nil }
        self.init(k: k, v: v)
    }

    var columns: [SQLiteValue] { [.text(k), .blob(v)] }
}

struct KeyRow: MACRow {
    static let table = "keys"
    static let columnNames = ["role", "type", "mlkem_public", "ec_public", "added"]
    static let deviceRole = "device"
    static let recoveryRole = "recovery"

    let role: String
    let type: String
    let mlkemPublic: Data
    let ecPublic: Data
    let added: Int64

    init(device: DevicePublicKeys, added: Int64) {
        role = Self.deviceRole
        type = device.provider.tag
        mlkemPublic = device.mlkem.rawRepresentation
        ecPublic = device.p256.x963Representation
        self.added = added
    }

    init(recovery: RecoveryPublicKeys, added: Int64) {
        role = Self.recoveryRole
        type = RecipientType.recoveryMLKEMX25519
        mlkemPublic = recovery.mlkem.rawRepresentation
        ecPublic = recovery.x25519.rawRepresentation
        self.added = added
    }

    init?(_ row: [SQLiteValue]) {
        guard row.count >= 5, case .text(let role) = row[0], case .text(let type) = row[1], case .blob(let mlkem) = row[2],
              case .blob(let ec) = row[3], case .integer(let added) = row[4]
        else { return nil }
        self.role = role
        self.type = type
        mlkemPublic = mlkem
        ecPublic = ec
        self.added = added
    }

    var columns: [SQLiteValue] { [.text(role), .text(type), .blob(mlkemPublic), .blob(ecPublic), .integer(added)] }

    func devicePublicKeys() throws -> DevicePublicKeys {
        guard let provider = DeviceKeyProvider.from(tag: type) else {
            throw VaultDatabaseError.malformedRow(table: Self.table, key: role)
        }
        do {
            return DevicePublicKeys(mlkem: try MLKEM1024.PublicKey(rawRepresentation: mlkemPublic),
                                    p256: try P256.KeyAgreement.PublicKey(x963Representation: ecPublic), provider: provider)
        } catch {
            throw VaultDatabaseError.invalidPublicKey
        }
    }

    func recoveryPublicKeys() throws -> RecoveryPublicKeys {
        do {
            return RecoveryPublicKeys(mlkem: try MLKEM1024.PublicKey(rawRepresentation: mlkemPublic),
                                      x25519: try Curve25519.KeyAgreement.PublicKey(rawRepresentation: ecPublic))
        } catch {
            throw VaultDatabaseError.invalidPublicKey
        }
    }
}

struct FileRow: MACRow {
    static let table = "files"
    static let columnNames = ["id", "name", "size", "mode", "added", "updated", "state", "deleted_at", "ciphertext"]

    let record: VaultFile
    let ciphertext: Data

    init(record: VaultFile, ciphertext: Data) {
        self.record = record
        self.ciphertext = ciphertext
    }

    init?(_ row: [SQLiteValue]) {
        guard row.count >= 9, case .text(let id) = row[0], case .text(let name) = row[1], case .integer(let size) = row[2],
              case .integer(let mode) = row[3], case .integer(let added) = row[4], case .integer(let updated) = row[5],
              case .text(let stateText) = row[6], let state = FileState(rawValue: stateText), let deletedAt = row[7].optionalInteger,
              case .blob(let ciphertext) = row[8], size >= 0, (0...0o7777).contains(mode)
        else { return nil }
        record = VaultFile(id: id, name: name, size: Int(size), mode: UInt16(mode), added: Date(epochSeconds: added),
                           updated: Date(epochSeconds: updated), state: state, deletedAt: deletedAt.map(Date.init(epochSeconds:)))
        self.ciphertext = ciphertext
    }

    var columns: [SQLiteValue] {
        [
            .text(record.id), .text(record.name), .integer(Int64(record.size)), .integer(Int64(record.mode)),
            .integer(record.added.epochSeconds), .integer(record.updated.epochSeconds),
            .text(record.state.rawValue), record.deletedAt.map { .integer($0.epochSeconds) } ?? .null, .blob(ciphertext),
        ]
    }
}

struct LinkRow: MACRow {
    static let table = "links"
    static let columnNames = ["id", "file_id", "path", "dev", "ino", "added", "seen"]

    let record: VaultLink

    init(record: VaultLink) {
        self.record = record
    }

    init?(_ row: [SQLiteValue]) {
        guard row.count >= 7, case .text(let id) = row[0], case .text(let fileID) = row[1], case .text(let path) = row[2],
              case .integer(let added) = row[5],
              let device = row[3].optionalInteger, let inode = row[4].optionalInteger, let seen = row[6].optionalInteger
        else { return nil }
        record = VaultLink(id: id, fileID: fileID, path: path, device: device, inode: inode, added: Date(epochSeconds: added),
                           seen: seen.map(Date.init(epochSeconds:)))
    }

    var columns: [SQLiteValue] {
        [
            .text(record.id), .text(record.fileID), .text(record.path), record.device.map(SQLiteValue.integer) ?? .null,
            record.inode.map(SQLiteValue.integer) ?? .null, .integer(record.added.epochSeconds),
            record.seen.map { .integer($0.epochSeconds) } ?? .null,
        ]
    }
}

struct FolderRow: MACRow {
    static let table = "folders"
    static let columnNames = ["id", "path", "added"]

    let record: VaultFolder

    init(record: VaultFolder) {
        self.record = record
    }

    init?(_ row: [SQLiteValue]) {
        guard row.count >= 3, case .text(let id) = row[0], case .text(let path) = row[1], case .integer(let added) = row[2]
        else { return nil }
        record = VaultFolder(id: id, path: path, added: Date(epochSeconds: added))
    }

    var columns: [SQLiteValue] {
        [.text(record.id), .text(record.path), .integer(record.added.epochSeconds)]
    }
}

/// A row of `file_groups` or `folder_groups`: `owner` (a file or folder id) is in `group`.
protocol MembershipRow: MACRow {
    var owner: String { get }
    var group: String { get }
    init(owner: String, group: String)
}

extension MembershipRow {
    static var keyColumnCount: Int { 2 }

    init?(_ row: [SQLiteValue]) {
        guard row.count >= 2, case .text(let owner) = row[0], case .text(let group) = row[1] else { return nil }
        self.init(owner: owner, group: group)
    }

    var columns: [SQLiteValue] { [.text(owner), .text(group)] }
}

struct FileGroupRow: MembershipRow {
    static let table = "file_groups"
    static let columnNames = ["file_id", "grp"]

    let owner: String
    let group: String
}

struct FolderGroupRow: MembershipRow {
    static let table = "folder_groups"
    static let columnNames = ["folder_id", "grp"]

    let owner: String
    let group: String
}

struct GroupRow: MACRow {
    static let table = "groups"
    static let columnNames = ["name", "unlock_together", "changed"]

    let record: VaultGroup

    init(record: VaultGroup) {
        self.record = record
    }

    init?(_ row: [SQLiteValue]) {
        guard row.count >= 3, case .text(let name) = row[0], case .integer(let flag) = row[1], (0...1).contains(flag),
              case .integer(let changed) = row[2]
        else { return nil }
        record = VaultGroup(name: name, unlockTogether: flag == 1, changed: Date(epochSeconds: changed))
    }

    var columns: [SQLiteValue] {
        [.text(record.name), .integer(record.unlockTogether ? 1 : 0), .integer(record.changed.epochSeconds)]
    }
}

struct VersionRow: MACRow {
    static let table = "versions"
    static let columnNames = ["id", "file_id", "size", "stored", "replaced", "cause", "ciphertext"]

    let record: VaultVersion
    let ciphertext: Data

    init(record: VaultVersion, ciphertext: Data) {
        self.record = record
        self.ciphertext = ciphertext
    }

    init?(_ row: [SQLiteValue]) {
        guard row.count >= 7, case .text(let id) = row[0], case .text(let fileID) = row[1], case .integer(let size) = row[2],
              case .integer(let stored) = row[3], case .integer(let replaced) = row[4], case .text(let causeText) = row[5],
              let cause = VersionCause(rawValue: causeText), case .blob(let ciphertext) = row[6], size >= 0
        else { return nil }
        record = VaultVersion(id: id, fileID: fileID, size: Int(size), stored: Date(epochSeconds: stored),
                              replaced: Date(epochSeconds: replaced), cause: cause)
        self.ciphertext = ciphertext
    }

    var columns: [SQLiteValue] {
        [
            .text(record.id), .text(record.fileID), .integer(Int64(record.size)), .integer(record.stored.epochSeconds),
            .integer(record.replaced.epochSeconds), .text(record.cause.rawValue), .blob(ciphertext),
        ]
    }
}

extension SQLiteValue {
    var textValue: String? {
        if case .text(let text) = self { return text }
        return nil
    }

    var optionalText: String?? {
        switch self {
        case .null: return .some(nil)
        case .text(let value): return .some(value)
        default: return nil
        }
    }

    var optionalInteger: Int64?? {
        switch self {
        case .null: return .some(nil)
        case .integer(let value): return .some(value)
        default: return nil
        }
    }
}
