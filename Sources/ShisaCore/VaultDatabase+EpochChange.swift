import CryptoKit
import Darwin
import Foundation

/// Every row of a store, each checked against its MAC: what an epoch change rewraps, and what it compares between the
/// live store and its copy (install spec 7.4).
public struct StoreSnapshot: Equatable, Sendable {
    public let epoch: Int
    public let recipients: RecipientPublicKeys
    public let files: [String: Data]
    public let links: [String: String]
    public let versions: [String: SealedVersion]

    /// Every sealed document of the store: file rows and version rows.
    public var sealedRows: [SealedRow] {
        files.keys.sorted().map { SealedRow(kind: .file, id: $0, fileID: $0, ciphertext: files[$0]!) }
            + versions.keys.sorted().map { SealedRow(kind: .version, id: $0, fileID: versions[$0]!.fileID, ciphertext: versions[$0]!.ciphertext) }
    }

    public func ciphertext(of kind: SealedRow.Kind, id: String) -> Data? {
        switch kind {
        case .file: files[id]
        case .version: versions[id]?.ciphertext
        }
    }
}

/// The ciphertext of a `versions` row and the file it belongs to; the document is bound to that file's id.
public struct SealedVersion: Equatable, Sendable {
    public let fileID: String
    public let ciphertext: Data
}

/// One sealed document of the store, in a `files` or a `versions` row. `fileID` is the id the document is bound to.
public struct SealedRow: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case file
        case version
    }

    public let kind: Kind
    public let id: String
    public let fileID: String
    public let ciphertext: Data
}

public enum StoreCopyError: Error, Equatable, Sendable, CustomStringConvertible {
    case integrityCheck(String)
    case badRow(table: String, key: String)
    case storeChanged(String)
    case differs(String)

    public var description: String {
        switch self {
        case .integrityCheck(let result): "SQLite integrity_check: \(result)"
        case .badRow(let table, let key): "the \(table) row \(key) fails its MAC check or does not parse"
        case .storeChanged(let what): "the store changed during the epoch change: \(what)"
        case .differs(let what): "the copy differs from the store: \(what)"
        }
    }
}

/// One file or version row of an epoch change: the ciphertext that is in the store and the one that replaces it.
public struct RewrappedFile: Equatable, Sendable {
    public let kind: SealedRow.Kind
    public let id: String
    public let original: Data
    public let replacement: Data

    public init(kind: SealedRow.Kind = .file, id: String, original: Data, replacement: Data) {
        self.kind = kind
        self.id = id
        self.original = original
        self.replacement = replacement
    }
}

extension VaultDatabase {
    /// The `epoch` row of a store, read without its MAC. Use it only to choose a message when no integrity key can be
    /// read, never to open the store.
    public static func unverifiedEpoch(at url: URL) -> Int? {
        guard let connection = try? SQLiteConnection(url: url, mode: .readOnlyImmutable),
              let rows = try? connection.query("SELECT v FROM meta WHERE k = 'epoch'"),
              case .blob(let value)? = rows.first?.first
        else { return nil }
        return Int(String(decoding: value, as: UTF8.self))
    }

    /// All rows, each with a correct MAC. A row that fails stops the snapshot: an epoch change never leaves a row behind.
    public func snapshot() throws -> StoreSnapshot {
        try read { try Self.snapshot(of: $0, key: key) }
    }

    static func snapshot(of connection: SQLiteConnection, key: SymmetricKey) throws -> StoreSnapshot {
        var epoch: Int?
        for row in try wrap({ try connection.query("SELECT k, v, mac FROM meta") }) {
            guard let parsed = MetaRow(row), case .blob(let mac) = row[2],
                  RowMAC.verify(mac, table: MetaRow.table, columns: parsed.columns, key: key)
            else { throw StoreCopyError.badRow(table: MetaRow.table, key: row.first?.textValue ?? "") }
            if parsed.k == "epoch" { epoch = Int(String(decoding: parsed.v, as: UTF8.self)) }
        }
        guard let epoch else { throw StoreCopyError.badRow(table: MetaRow.table, key: "epoch") }
        let recipients: RecipientPublicKeys
        do {
            recipients = try readRecipients(connection, key: key)
        } catch {
            throw StoreCopyError.badRow(table: KeyRow.table, key: "device/recovery")
        }
        var files: [String: Data] = [:]
        for row in try wrap({ try connection.query("SELECT \(FileRow.columnList), mac FROM files") }) {
            guard let parsed = FileRow(row), case .blob(let mac) = row[FileRow.columnCount],
                  RowMAC.verify(mac, table: FileRow.table, columns: parsed.columns, key: key)
            else { throw StoreCopyError.badRow(table: FileRow.table, key: row.first?.textValue ?? "") }
            files[parsed.record.id] = parsed.ciphertext
        }
        var links: [String: String] = [:]
        for row in try wrap({ try connection.query("SELECT \(LinkRow.columnList), mac FROM links") }) {
            guard let parsed = LinkRow(row), case .blob(let mac) = row[LinkRow.columnCount],
                  RowMAC.verify(mac, table: LinkRow.table, columns: parsed.columns, key: key)
            else { throw StoreCopyError.badRow(table: LinkRow.table, key: row.first?.textValue ?? "") }
            links[parsed.record.id] = parsed.record.fileID
        }
        var versions: [String: SealedVersion] = [:]
        for row in try wrap({ try connection.query("SELECT \(VersionRow.columnList), mac FROM versions") }) {
            guard let parsed = VersionRow(row), case .blob(let mac) = row[VersionRow.columnCount],
                  RowMAC.verify(mac, table: VersionRow.table, columns: parsed.columns, key: key)
            else { throw StoreCopyError.badRow(table: VersionRow.table, key: row.first?.textValue ?? "") }
            versions[parsed.record.id] = SealedVersion(fileID: parsed.record.fileID, ciphertext: parsed.ciphertext)
        }
        return StoreSnapshot(epoch: epoch, recipients: recipients, files: files, links: links, versions: versions)
    }

    /// Writes a copy of the store to `destination` and never replaces a file there: `VACUUM INTO` a new file beside it
    /// in the 0700 vault folder, mode 0600 and `fsync`, then a rename that fails when `destination` exists.
    public func writeCopy(to destination: URL) throws {
        try Self.writeCopy(of: connection, to: destination)
    }

    static func writeCopy(of connection: SQLiteConnection, to destination: URL) throws {
        let destinationPath = SQLiteConnection.resolvingFolder(of: destination)
        let folder = URL(filePath: destinationPath).deletingLastPathComponent()
        let temporaryPath = folder.appending(path: ".\(destination.lastPathComponent).tmp-\(FileIO.randomHex(byteCount: 6))")
            .path(percentEncoded: false)
        do {
            _ = try Self.wrap { try connection.run("VACUUM INTO ?", [.text(temporaryPath)]) }
            guard chmod(temporaryPath, FileIO.fileMode) == 0 else {
                throw FileIOError.posix(operation: "chmod", path: temporaryPath, errno: errno)
            }
            let written = Darwin.open(temporaryPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard written >= 0 else { throw FileIOError.posix(operation: "open", path: temporaryPath, errno: errno) }
            defer { Darwin.close(written) }
            guard fsync(written) == 0 else { throw FileIOError.posix(operation: "fsync", path: temporaryPath, errno: errno) }
            guard renamex_np(temporaryPath, destinationPath, UInt32(RENAME_EXCL)) == 0 else {
                throw FileIOError.posix(operation: "rename", path: destinationPath, errno: errno)
            }
            try FileIO.fsyncDirectory(folder)
        } catch {
            Darwin.unlink(temporaryPath)
            throw error
        }
    }

    /// Checks a copy of a store: SQLite's `integrity_check`, then the MAC of every row. Opens it read-only.
    public static func inspectCopy(at url: URL, integrityKey: SymmetricKey) throws -> StoreSnapshot {
        let path = url.path(percentEncoded: false)
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw VaultDatabaseError.missing(path) }
        let connection = try wrap { try SQLiteConnection(url: url, mode: .readOnlyImmutable) }
        let result = try wrap { try connection.query("PRAGMA integrity_check") }
        let lines = result.compactMap { $0.first?.textValue }
        guard lines == ["ok"] else { throw StoreCopyError.integrityCheck(lines.prefix(3).joined(separator: "; ")) }
        return try snapshot(of: connection, key: integrityKey)
    }

    /// One transaction: replaces the ciphertext of every file and version row, the device public keys and the epoch.
    /// Refuses when the store is not at `from`, or when any row differs from `original` or is not in `files`, so a
    /// store that changed is never half rewritten.
    public func changeEpoch(from: Int, to: Int, device: DevicePublicKeys, files: [RewrappedFile], now: Date = Date()) throws {
        try write(.unchanged) { connection in
            let current = try connection.query("SELECT v FROM meta WHERE k = 'epoch'").first?.first
            guard case .blob(let value)? = current, Int(String(decoding: value, as: UTF8.self)) == from else {
                throw StoreCopyError.storeChanged("the epoch is not \(from)")
            }
            for (table, kind) in [(FileRow.table, SealedRow.Kind.file), (VersionRow.table, .version)] {
                let count = try connection.query("SELECT COUNT(*) FROM \(table)").first?.first
                guard count == .integer(Int64(files.count { $0.kind == kind })) else {
                    throw StoreCopyError.storeChanged("the number of \(table) rows")
                }
            }
            for file in files {
                switch file.kind {
                case .file:
                    guard let row = try fileRows(connection, id: file.id).first, row.ciphertext == file.original else {
                        throw StoreCopyError.storeChanged("file \(file.id)")
                    }
                    try replace(FileRow(record: row.record, ciphertext: file.replacement), in: connection)
                case .version:
                    guard let row = try versionRows(connection, id: file.id).first, row.ciphertext == file.original else {
                        throw StoreCopyError.storeChanged("version \(file.id)")
                    }
                    try replace(VersionRow(record: row.record, ciphertext: file.replacement), in: connection)
                }
            }
            let keyRow = KeyRow(device: device, added: now.epochSeconds)
            let keyChanged = try connection.run(
                "UPDATE keys SET type = ?, mlkem_public = ?, ec_public = ?, added = ?, mac = ? WHERE role = ?",
                Array(keyRow.columns.dropFirst()) + [.blob(mac(keyRow)), .text(KeyRow.deviceRole)]
            )
            guard keyChanged == 1 else { throw StoreCopyError.storeChanged("the device key row") }
            let epochRow = MetaRow(k: "epoch", v: Data("\(to)".utf8))
            let epochChanged = try connection.run("UPDATE meta SET v = ?, mac = ? WHERE k = 'epoch'",
                                                  [.blob(epochRow.v), .blob(mac(epochRow))])
            guard epochChanged == 1 else { throw StoreCopyError.storeChanged("the epoch row") }
        }
    }
}
