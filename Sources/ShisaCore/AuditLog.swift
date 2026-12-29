import Darwin
import Foundation
import Synchronization

/// Audit events (spec 4.13).
public enum AuditEvent: String, Codable, Sendable, CaseIterable {
    case prompt
    case approved
    case denied
    case timeout
    case cooloffReject = "cooloff_reject"
    case openServed = "open_served"
    case grantEnd = "grant_end"
    case leaseStart = "lease_start"
    case leaseEnd = "lease_end"
    case protect
    case update
    case unprotect
    case delete
    case undelete
    case purge
    case lock
    case linkReplaced = "link_replaced"
    case linkMoved = "link_moved"
    case linkMissing = "link_missing"
    case linkWrongTarget = "link_wrong_target"
    case linkReimportFailed = "link_reimport_failed"
    case integrityFailure = "integrity_failure"
    case foreignUIDReject = "foreign_uid_reject"
    case daemonStart = "daemon_start"
    case daemonStop = "daemon_stop"
    case close
    case volumeMount = "volume_mount"
    case volumeLost = "volume_lost"
    case moduleOff = "module_off"
    case moduleWrongCopy = "module_wrong_copy"
    case mountFailed = "mount_failed"
    case updateHoldWait = "update_hold_wait"
    case updateHoldTimeout = "update_hold_timeout"
    case moduleTurnedOff = "module_turned_off"
    case moduleTurnedOn = "module_turned_on"
    case runtimeCheck = "runtime_check"
    case epochChange = "epoch_change"
    case folderWatch = "folder_watch"
    case folderUnwatch = "folder_unwatch"
    case folderSkip = "folder_skip"
    case groupAdd = "group_add"
    case groupRemove = "group_remove"
    case groupDelete = "group_delete"
    case groupSet = "group_set"
    case backupEnabled = "backup_enabled"
    case backupConfigured = "backup_configured"
    case backupDisabled = "backup_disabled"
    case backupSaved = "backup_saved"
    case backupSkipped = "backup_skipped"
    case backupRemoved = "backup_removed"
    case backupFailed = "backup_failed"
    case initialize = "init"
}

/// The caller whose request runs now. Each audit line that the request writes names its role.
public enum AuditCaller {
    @TaskLocal public static var role: CallerRole?
}

/// The append-only JSON Lines audit log, rotated by size. Never give it file content.
public final class AuditLog: Sendable {
    public static let defaultMaxBytes = 5 << 20
    public static let defaultKeepFiles = 3

    public let url: URL
    let maxBytes: Int
    let keepFiles: Int
    private let clock: any TimeSource
    private let writing = Mutex(())

    /// `keepFiles` counts the live file: with 3, the log is `audit.jsonl`, `audit.jsonl.1` and `audit.jsonl.2`.
    public init(url: URL, maxBytes: Int = AuditLog.defaultMaxBytes, keepFiles: Int = AuditLog.defaultKeepFiles,
                clock: any TimeSource = SystemTimeSource()) {
        self.url = url
        self.maxBytes = max(maxBytes, 1)
        self.keepFiles = max(keepFiles, 1)
        self.clock = clock
    }

    /// Appends one line. `file` is the path in `~` form. Returns false when the line could not be written.
    @discardableResult
    public func record(_ event: AuditEvent, file: String? = nil, _ fields: [String: JSONValue] = [:]) -> Bool {
        var object = fields
        object["ts"] = .string(clock.now().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true)))
        object["event"] = .string(event.rawValue)
        if let file { object["file"] = .string(file) }
        if let role = AuditCaller.role { object["role"] = .string(role.description) }
        guard var line = try? ShisaJSON.encoder(pretty: false).encode(JSONValue.object(object)) else { return false }
        line.append(0x0A)
        return writing.withLock { _ in append(line) }
    }

    private func append(_ line: Data) -> Bool {
        let path = url.path(percentEncoded: false)
        do {
            try FileIO.ensureDirectory(url.deletingLastPathComponent())
        } catch {
            return false
        }
        var info = stat()
        if lstat(path, &info) == 0, info.st_size > 0, Int(info.st_size) + line.count > maxBytes {
            rotate()
        }
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, FileIO.fileMode)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return (try? line.withUnsafeBytes { try FileIO.writeAll(fd: fd, bytes: $0, path: path) }) != nil
    }

    private func rotate() {
        func rotated(_ n: Int) -> String { Self.generation(n, of: url).path(percentEncoded: false) }
        unlink(rotated(keepFiles - 1))
        if keepFiles > 1 {
            for n in stride(from: keepFiles - 2, through: 0, by: -1) {
                Darwin.rename(rotated(n), rotated(n + 1))
            }
        }
    }

    /// The live log for generation 0, then `audit.jsonl.1`, `audit.jsonl.2` and so on, newest first.
    public static func generation(_ n: Int, of url: URL) -> URL {
        n == 0 ? url : url.deletingLastPathComponent().appending(path: "\(url.lastPathComponent).\(n)")
    }

    /// The last `count` lines across the live log and its rotated files, oldest first.
    public static func latestLines(at url: URL, count: Int, keepFiles: Int = defaultKeepFiles) -> [Data] {
        var lines: [Data] = []
        for n in 0..<max(keepFiles, 1) where lines.count < count {
            guard let data = try? FileIO.readFile(generation(n, of: url), limit: 64 << 20) else { break }
            lines.insert(contentsOf: data.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }, at: 0)
        }
        return Array(lines.suffix(count))
    }

    /// Reads the live log file into one object per line, skipping lines that do not parse.
    public static func entries(at url: URL) -> [[String: JSONValue]] {
        guard let data = try? FileIO.readFile(url, limit: 64 << 20) else { return [] }
        return data.split(separator: 0x0A).compactMap { line in
            guard case .object(let object)? = try? ShisaJSON.decoder().decode(JSONValue.self, from: Data(line)) else { return nil }
            return object
        }
    }
}
