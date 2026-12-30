import Foundation
import SQLite3

public struct SQLiteError: Error, Equatable, Sendable, CustomStringConvertible {
    public let code: Int32
    public let message: String

    public var description: String { "SQLite error \(code): \(message)" }

    var isConstraintViolation: Bool { code & 0xFF == SQLITE_CONSTRAINT }
}

enum SQLiteValue: Equatable, Sendable {
    case null
    case integer(Int64)
    case text(String)
    case blob(Data)
}

enum SQLiteOpenMode {
    case readWriteCreate
    case readWrite
    case readOnlyImmutable
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// One SQLite connection. Every call holds `lock`, and `transaction` holds it for the whole transaction.
final class SQLiteConnection: @unchecked Sendable {
    static let closedError = SQLiteError(code: SQLITE_MISUSE, message: "the store is closed")

    private var openHandle: OpaquePointer?
    private let lock = NSRecursiveLock()
    private var notifications: [@Sendable () -> Void]?

    init(url: URL, mode: SQLiteOpenMode) throws {
        let path = Self.resolvingFolder(of: url)
        let name: String
        var flags = SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW
        switch mode {
        case .readWriteCreate:
            name = path
            flags |= SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        case .readWrite:
            name = path
            flags |= SQLITE_OPEN_READWRITE
        case .readOnlyImmutable:
            var components = URLComponents()
            components.scheme = "file"
            components.path = path
            components.queryItems = [URLQueryItem(name: "immutable", value: "1"), URLQueryItem(name: "mode", value: "ro")]
            name = components.string ?? "file:\(path)?immutable=1&mode=ro"
            flags |= SQLITE_OPEN_READONLY | SQLITE_OPEN_URI
        }
        var opened: OpaquePointer?
        let result = sqlite3_open_v2(name, &opened, flags, nil)
        guard result == SQLITE_OK, let opened else {
            let message = opened.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            sqlite3_close_v2(opened)
            throw SQLiteError(code: result, message: message)
        }
        openHandle = opened
        sqlite3_extended_result_codes(opened, 1)
    }

    deinit {
        sqlite3_close_v2(openHandle)
    }

    /// After this each call throws `closedError`.
    func close() {
        lock.lock()
        defer { lock.unlock() }
        sqlite3_close_v2(openHandle)
        openHandle = nil
    }

    /// Closes the connection and leaves the database as one file that needs no `-wal` file. Throws when SQLite could not
    /// move each change into that file. macOS turns `SQLITE_FCNTL_PERSIST_WAL` on, so a plain `close` leaves an empty
    /// `-wal` file and a `-shm` file.
    func closeAsOneFile() throws {
        lock.lock()
        defer { lock.unlock() }
        let handle = try requireHandle()
        var keepsSideFiles: Int32 = 0
        let control = sqlite3_file_control(handle, "main", SQLITE_FCNTL_PERSIST_WAL, &keepsSideFiles)
        guard control == SQLITE_OK else { throw SQLiteError(code: control, message: "cannot turn the persistent -wal file off") }
        let mode = try query("PRAGMA journal_mode=DELETE").first?.first
        guard mode == .text("delete") else { throw SQLiteError(code: SQLITE_BUSY, message: "the -wal file is still in use") }
        let closed = sqlite3_close(handle)
        guard closed == SQLITE_OK else { throw SQLiteError(code: closed, message: String(cString: sqlite3_errmsg(handle))) }
        openHandle = nil
    }

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return openHandle == nil
    }

    private func requireHandle() throws -> OpaquePointer {
        guard let openHandle else { throw Self.closedError }
        return openHandle
    }

    /// `SQLITE_OPEN_NOFOLLOW` refuses a symbolic link anywhere in the path, and macOS paths often pass through one
    /// (`/var` is a link to `/private/var`). Resolve the folder, and leave the file name for `NOFOLLOW` to check.
    static func resolvingFolder(of url: URL) -> String {
        let folder = url.deletingLastPathComponent().path(percentEncoded: false)
        guard let resolved = realpath(folder, nil) else { return url.path(percentEncoded: false) }
        defer { free(resolved) }
        let base = String(cString: resolved)
        return (base.hasSuffix("/") ? base : base + "/") + url.lastPathComponent
    }

    func execute(_ sql: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var errorMessage: UnsafeMutablePointer<CChar>?
        let handle = try requireHandle()
        let result = sqlite3_exec(handle, sql, nil, nil, &errorMessage)
        guard result == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(handle))
            sqlite3_free(errorMessage)
            throw SQLiteError(code: result, message: message)
        }
    }

    @discardableResult
    func run(_ sql: String, _ arguments: [SQLiteValue] = []) throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        _ = try query(sql, arguments)
        return Int(sqlite3_changes(try requireHandle()))
    }

    func query(_ sql: String, _ arguments: [SQLiteValue] = []) throws -> [[SQLiteValue]] {
        lock.lock()
        defer { lock.unlock() }
        let handle = try requireHandle()
        func error(_ code: Int32) -> SQLiteError {
            let extended = sqlite3_extended_errcode(handle)
            return SQLiteError(code: extended != 0 ? extended : code, message: String(cString: sqlite3_errmsg(handle)))
        }
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard prepared == SQLITE_OK, let statement else { throw error(prepared) }
        defer { sqlite3_finalize(statement) }
        for (offset, argument) in arguments.enumerated() {
            let position = Int32(offset + 1)
            let bound: Int32
            switch argument {
            case .null:
                bound = sqlite3_bind_null(statement, position)
            case .integer(let value):
                bound = sqlite3_bind_int64(statement, position, value)
            case .text(let value):
                bound = sqlite3_bind_text(statement, position, value, -1, sqliteTransient)
            case .blob(let value):
                bound = value.withUnsafeBytes { bytes in
                    sqlite3_bind_blob(statement, position, bytes.baseAddress ?? UnsafeRawPointer(bitPattern: 1), Int32(bytes.count), sqliteTransient)
                }
            }
            guard bound == SQLITE_OK else { throw error(bound) }
        }
        var rows: [[SQLiteValue]] = []
        while true {
            let stepped = sqlite3_step(statement)
            if stepped == SQLITE_DONE { break }
            guard stepped == SQLITE_ROW else { throw error(stepped) }
            let count = sqlite3_column_count(statement)
            rows.append((0..<count).map { column(statement, $0) })
        }
        return rows
    }

    func truncateWAL() throws {
        try lock.withLock {
            let handle = try requireHandle()
            let result = sqlite3_wal_checkpoint_v2(handle, "main", SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
            guard result == SQLITE_OK else {
                throw SQLiteError(code: result, message: String(cString: sqlite3_errmsg(handle)))
            }
        }
    }

    func afterTransaction(_ notify: @escaping @Sendable () -> Void) {
        let queued = lock.withLock {
            guard notifications != nil else { return false }
            notifications?.append(notify)
            return true
        }
        if !queued { notify() }
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        do {
            try execute("BEGIN IMMEDIATE")
        } catch {
            lock.unlock()
            throw error
        }
        notifications = []
        defer {
            let pending = notifications
            notifications = nil
            lock.unlock()
            pending?.forEach { $0() }
        }
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func column(_ statement: OpaquePointer, _ index: Int32) -> SQLiteValue {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER:
            return .integer(sqlite3_column_int64(statement, index))
        case SQLITE_TEXT:
            return .text(sqlite3_column_text(statement, index).map { String(cString: $0) } ?? "")
        case SQLITE_BLOB:
            let count = Int(sqlite3_column_bytes(statement, index))
            guard count > 0, let bytes = sqlite3_column_blob(statement, index) else { return .blob(Data()) }
            return .blob(Data(bytes: bytes, count: count))
        default:
            return .null
        }
    }
}

extension SQLiteConnection {
    func copySnapshot(to url: URL) throws {
        let destination = try SQLiteConnection(url: url, mode: .readWriteCreate)
        try lock.withLock {
            let source = try requireHandle()
            let target = try destination.requireHandle()
            guard let copy = sqlite3_backup_init(target, "main", source, "main") else {
                throw SQLiteError(code: sqlite3_errcode(target), message: "cannot start vault backup")
            }
            let step = sqlite3_backup_step(copy, -1)
            let result = sqlite3_backup_finish(copy)
            guard step == SQLITE_DONE, result == SQLITE_OK else {
                throw SQLiteError(code: result == SQLITE_OK ? step : result, message: "cannot copy vault")
            }
        }
        guard try destination.query("PRAGMA quick_check") == [[.text("ok")]],
              try destination.query("PRAGMA foreign_key_check").isEmpty else {
            throw SQLiteError(code: SQLITE_CORRUPT, message: "invalid vault backup")
        }
        try destination.closeAsOneFile()
    }
}
