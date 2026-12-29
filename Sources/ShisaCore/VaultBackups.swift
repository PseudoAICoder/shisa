import CryptoKit
import Darwin
import Foundation
import Synchronization

struct BackupSchedule {
    private var first: Date?
    private var last: Date?
    private var pending: Data?

    mutating func due(_ revision: Data, saved: Data, now: Date) -> Bool {
        guard revision != saved else {
            self = Self()
            return false
        }
        if pending != revision {
            pending = revision
            first = first ?? now
            last = now
        }
        guard let first, let last else { return false }
        return now.timeIntervalSince(last) >= 300 || now.timeIntervalSince(first) >= 3600
    }
}

package enum BackupFailure: String, LocalizedError {
    case mismatch = "The recovery key does not belong to this vault."
    case settings = "Backup settings could not be verified. Set up backups again."
    case folder = "Open the original backup folder or choose another folder."
    case watched = "Choose a backup folder that Shisa does not watch for new files."
    case disabled = "Enable automatic backups first."
    case save = "Cannot save the backup. Check the folder permissions and available space."
    package var errorDescription: String? { rawValue }
}

private struct BackupSettings: Codable {
    let destination: String
    let inode: UInt64
    let volume: String
    var saved = Data()

    init(destination: String, paths: VaultPaths) throws {
        guard destination.hasPrefix("/"), !destination.utf8.contains(0) else { throw BackupFailure.folder }
        let folder = URL(filePath: destination).resolvingSymlinksInPath()
        for excluded in [paths.supportDirectory, paths.mountPoint] {
            let path = excluded.resolvingSymlinksInPath().path(percentEncoded: false)
            guard folder.path != path, !folder.path.hasPrefix(path + "/") else { throw BackupFailure.folder }
        }
        self.destination = folder.path(percentEncoded: false)
        var info = stat()
        guard lstat(self.destination, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw BackupFailure.folder }
        inode = info.st_ino
        volume = try folder.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString ?? String(info.st_dev)
    }

    func withFolder<T>(_ body: (Int32) throws -> T) throws -> T {
        let fd = open(destination, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw BackupFailure.folder }
        defer { close(fd) }
        var info = stat()
        let uuid = try URL(filePath: destination).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        guard fstat(fd, &info) == 0, info.st_ino == inode, (uuid ?? String(info.st_dev)) == volume else {
            throw BackupFailure.folder
        }
        return try body(fd)
    }

    func publish(_ data: Data, date: Date) throws {
        try withFolder { folder in
            let id = UUID().uuidString
            let temporary = ".\(id).partial"
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.timeZone = TimeZone(secondsFromGMT: 0)
            format.dateFormat = "yyyy-MM-dd HH-mm-ss.SSS 'UTC'"
            let name = "Shisa \(format.string(from: date)) \(id).shisabackup"
            let fd = openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw BackupFailure.save }
            defer { close(fd); unlinkat(folder, temporary, 0) }
            try data.withUnsafeBytes { try FileIO.writeAll(fd: fd, bytes: $0, path: destination) }
            guard fsync(fd) == 0,
                  renameatx_np(folder, temporary, folder, name, UInt32(RENAME_EXCL)) == 0 else {
                throw BackupFailure.save
            }
        }
    }

    func files() throws -> [String] {
        try withFolder { _ in
            let folder = URL(filePath: destination)
            return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey])
                .filter { url in
                    let name = url.deletingPathExtension().lastPathComponent
                    return name.hasPrefix("Shisa ") && UUID(uuidString: String(name.suffix(36))) != nil
                        && ["sqlite", "shisabackup"].contains(url.pathExtension)
                        && (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                }.map { $0.path(percentEncoded: false) }.sorted(by: >)
        }
    }
}

package final class VaultBackups: Sendable {
    private struct State {
        var schedule = BackupSchedule()
        var failure: String?
        var changeCount: Int64?
        var revision = Data()
        var stopped = false
    }

    private let state = Mutex(State())
    private let database: VaultDatabase
    private let paths: VaultPaths
    private var settingsURL: URL { paths.supportDirectory.appending(path: "backups.json") }

    package init(database: VaultDatabase, paths: VaultPaths) {
        self.database = database
        self.paths = paths
    }

    package func start() {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.tick(now: Date()) else { return }
            self.start()
        }
    }

    package func stop() {
        state.withLock { $0.stopped = true }
    }

    @discardableResult
    func tick(now: Date) -> Bool {
        state.withLock { state in
            guard !state.stopped else { return false }
            do {
                guard let settings = try load() else { return true }
                let changes = try database.connection.query("SELECT total_changes()")
                guard case .integer(let count) = changes.first?.first else { throw BackupFailure.save }
                if count != state.changeCount {
                    state.revision = try revision(of: database.connection)
                    state.changeCount = count
                }
                let revision = state.revision
                if state.schedule.due(revision, saved: settings.saved, now: now) {
                    _ = try save(settings, now: now)
                    state = State()
                }
            } catch {
                state.failure = (error as? BackupFailure ?? .save).rawValue
            }
            return true
        }
    }

    package func perform(_ action: BackupAction) throws -> BackupReport {
        try state.withLock { state in
            guard !state.stopped else { throw BackupFailure.disabled }
            let settings: BackupSettings
            switch action {
            case .disable:
                guard unlink(settingsURL.path) == 0 || errno == ENOENT else { throw BackupFailure.settings }
                state = State()
                return BackupReport()
            case .enable(let destination, let verification):
                if let verification, verification != database.recipients.recovery { throw BackupFailure.mismatch }
                settings = try save(BackupSettings(destination: destination, paths: paths), now: Date())
                state = State()
            case .now:
                guard let current = try load() else { throw BackupFailure.disabled }
                settings = try save(current, now: Date())
                state = State()
            case .status, .list:
                guard let current = try load() else { return BackupReport() }
                settings = current
            }
            let files = try? settings.files()
            return BackupReport(destination: settings.destination, encrypted: true,
                                files: action == .list ? (files ?? []) : Array((files ?? []).prefix(1)),
                                failure: files == nil ? BackupFailure.folder.rawValue : state.failure)
        }
    }

    private struct SignedSettings: Codable {
        let payload: Data
        let mac: Data
    }

    private func load() throws -> BackupSettings? {
        do {
            let bytes = try FileIO.readFile(settingsURL, limit: 65536)
            let signed = try JSONDecoder().decode(SignedSettings.self, from: bytes)
            guard RowMAC.verify(signed.mac, table: "backup-settings-v1", columns: [.blob(signed.payload)], key: database.key)
            else { throw BackupFailure.settings }
            return try JSONDecoder().decode(BackupSettings.self, from: signed.payload)
        } catch FileIOError.posix(_, _, ENOENT) {
            return nil
        } catch {
            throw BackupFailure.settings
        }
    }

    private func revision(of connection: SQLiteConnection) throws -> Data {
        var hash = SHA256()
        for table in ["meta", "keys", "files", "links", "folders", "versions", "groups", "file_groups", "folder_groups"] {
            for row in try connection.query("SELECT mac FROM \(table) ORDER BY rowid") {
                guard case .blob(let mac) = row.first else { throw BackupFailure.save }
                hash.update(data: mac)
            }
        }
        return Data(hash.finalize())
    }

    private func save(_ settings: BackupSettings, now: Date) throws -> BackupSettings {
        let destination = URL(filePath: settings.destination)
        let watched = try database.catalog().folders
        guard !watched.contains(where: { paths.expand($0.path).resolvingSymlinksInPath().path == destination.path })
        else { throw BackupFailure.watched }
        var settings = settings
        let staging = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }
        let snapshot = staging.appending(path: "vault.sqlite")
        try database.connection.copySnapshot(to: snapshot)
        let copy = try SQLiteConnection(url: snapshot, mode: .readOnlyImmutable)
        let recipients = try VaultDatabase.snapshot(of: copy, key: database.key).recipients
        guard recipients == database.recipients else { throw BackupFailure.mismatch }
        settings.saved = try revision(of: copy)
        let data = try Data(contentsOf: snapshot)
        try settings.publish(BackupEncryption.seal(data, recipient: recipients.recovery), date: now)
        let payload = try JSONEncoder().encode(settings)
        let mac = RowMAC.compute(table: "backup-settings-v1", columns: [.blob(payload)], key: database.key)
        try FileIO.atomicWrite(JSONEncoder().encode(SignedSettings(payload: payload, mac: mac)), to: settingsURL)
        return settings
    }
}
