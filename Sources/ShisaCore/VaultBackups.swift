import CryptoKit
import Darwin
import Foundation
import Synchronization

extension RecoveryPublicKeys {
    var backupIdentifier: String {
        let digest = SHA256.hash(data: mlkem.rawRepresentation + x25519.rawRepresentation)
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

private struct BackupCopy: Codable {
    let name: String
    let version: Int64
    let digest: Data

    func matches(in folder: Int32) throws -> Bool {
        let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT || errno == ELOOP { return false }
            throw BackupFailure.folder
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw BackupFailure.folder }
        guard info.st_mode & S_IFMT == S_IFREG else { return false }
        var hash = SHA256()
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        var current = stat()
        guard fstatat(folder, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              current.st_ino == info.st_ino, current.st_dev == info.st_dev else { return false }
        return Data(hash.finalize()) == digest
    }
}

package enum BackupFailure: String, LocalizedError {
    case policy = "Choose an interval of 1 to 48 hours and keep 1 to 30 backups."
    case retention = "Shisa could not remove an older backup. Check the folder permissions."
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
    var enabled: Bool?
    var policy: BackupPolicy?
    var lastCheck: Date?
    var history: [String: [BackupCopy]]?

    var schedule: BackupPolicy { policy ?? BackupPolicy() }
    var folderID: String { "\(volume):\(inode)" }
    var copies: [BackupCopy] {
        get { history?[folderID] ?? [] }
        set {
            if history == nil { history = [:] }
            let id = folderID
            history?[id] = newValue
        }
    }

    func due(at now: Date) -> Bool {
        guard let lastCheck else { return true }
        let elapsed = now.timeIntervalSince(lastCheck)
        return elapsed < 0 || elapsed >= Double(schedule.intervalHours) * 3600
    }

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

    func publish(_ data: Data, date: Date, vault: String, version: Int64) throws -> BackupCopy {
        try withFolder { folder in
            let id = UUID().uuidString
            let temporary = ".\(id).partial"
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.timeZone = TimeZone(secondsFromGMT: 0)
            format.dateFormat = "yyyy-MM-dd HH-mm-ss.SSS 'UTC'"
            let name = "Shisa \(format.string(from: date)) \(vault) \(id).shisabackup"
            let fd = openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw BackupFailure.save }
            defer { close(fd); unlinkat(folder, temporary, 0) }
            try data.withUnsafeBytes { try FileIO.writeAll(fd: fd, bytes: $0, path: destination) }
            guard fsync(fd) == 0,
                  renameatx_np(folder, temporary, folder, name, UInt32(RENAME_EXCL)) == 0 else {
                throw BackupFailure.save
            }
            guard fsync(folder) == 0 else { throw BackupFailure.save }
            return BackupCopy(name: name, version: version, digest: Data(SHA256.hash(data: data)))
        }
    }

    func existingCopies() throws -> [BackupCopy] {
        try withFolder { folder in
            try copies.filter { copy in
                var info = stat()
                guard fstatat(folder, copy.name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    if errno == ENOENT { return false }
                    throw BackupFailure.folder
                }
                return info.st_mode & S_IFMT == S_IFREG
            }
        }
    }

    mutating func rotate() throws {
        let present = try existingCopies()
        let keep = schedule.retentionCount
        guard present.count > keep else {
            copies = present
            return
        }
        try withFolder { folder in
            guard try present[0].matches(in: folder) else { throw BackupFailure.retention }
            for copy in present.dropFirst(keep).reversed() {
                guard try copy.matches(in: folder) else { continue }
                guard unlinkat(folder, copy.name, 0) == 0 || errno == ENOENT else { throw BackupFailure.retention }
            }
        }
        copies = Array(present.prefix(keep))
    }
}

package final class VaultBackups: Sendable {
    private struct State {
        var failure: String?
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
                guard var settings = try load(), settings.enabled != false else { return true }
                if settings.copies.count > settings.schedule.retentionCount {
                    try settings.rotate()
                    try store(settings)
                    state.failure = nil
                }
                guard settings.due(at: now) else { return true }
                _ = try save(settings, now: now, scheduled: true)
                state.failure = nil
            } catch {
                state.failure = (error as? BackupFailure ?? .save).rawValue
            }
            return true
        }
    }

    package func perform(_ action: BackupAction) throws -> BackupReport {
        try state.withLock { state in
            guard !state.stopped else { throw BackupFailure.disabled }
            var settings: BackupSettings
            var skipped = false
            switch action {
            case .disable:
                if var current = try load() {
                    current.enabled = false
                    try store(current)
                }
                state.failure = nil
                return BackupReport()
            case .enable(let destination, let verification, let policy):
                guard policy.isValid else { throw BackupFailure.policy }
                if let verification, verification != database.recipients.recovery { throw BackupFailure.mismatch }
                var next = try BackupSettings(destination: destination, paths: paths)
                next.history = try load()?.history
                next.policy = policy
                (settings, skipped) = try save(next, now: Date(), scheduled: true)
                state.failure = nil
            case .configure(let policy):
                guard policy.isValid else { throw BackupFailure.policy }
                guard var current = try load(), current.enabled != false else { throw BackupFailure.disabled }
                current.policy = policy
                try current.rotate()
                try store(current)
                settings = current
                state.failure = nil
            case .now:
                guard let current = try load(), current.enabled != false else { throw BackupFailure.disabled }
                (settings, skipped) = try save(current, now: Date(), scheduled: false)
                state.failure = nil
            case .status, .list:
                guard let current = try load(), current.enabled != false else { return BackupReport() }
                settings = current
            }
            let files = try? settings.existingCopies().map { URL(filePath: settings.destination).appending(path: $0.name).path }
            return BackupReport(destination: settings.destination, encrypted: true,
                                files: action == .list ? (files ?? []) : Array((files ?? []).prefix(1)),
                                failure: files == nil ? BackupFailure.folder.rawValue : state.failure,
                                policy: settings.schedule, skipped: skipped)
        }
    }

    private struct SignedSettings: Codable {
        let payload: Data
        let mac: Data
    }

    private func load() throws -> BackupSettings? {
        do {
            let bytes = try FileIO.readFile(settingsURL, limit: 4 * 1024 * 1024)
            let signed = try JSONDecoder().decode(SignedSettings.self, from: bytes)
            guard RowMAC.verify(signed.mac, table: "backup-settings-v1", columns: [.blob(signed.payload)], key: database.key)
            else { throw BackupFailure.settings }
            let settings = try JSONDecoder().decode(BackupSettings.self, from: signed.payload)
            guard settings.schedule.isValid else { throw BackupFailure.settings }
            return settings
        } catch FileIOError.posix(_, _, ENOENT) {
            return nil
        } catch {
            throw BackupFailure.settings
        }
    }

    private func save(_ settings: BackupSettings, now: Date, scheduled: Bool) throws -> (BackupSettings, Bool) {
        var settings = settings
        settings.copies = try settings.existingCopies()
        let version = try VaultDatabase.backupVersion(of: database.connection)
        if let latest = settings.copies.first, latest.version == version,
           try settings.withFolder({ try latest.matches(in: $0) }) {
            if scheduled { settings.lastCheck = now }
            try settings.rotate()
            try store(settings)
            return (settings, true)
        }
        let destination = URL(filePath: settings.destination)
        let watched = try database.catalog().folders
        guard !watched.contains(where: { paths.expand($0.path).resolvingSymlinksInPath().path == destination.path })
        else { throw BackupFailure.watched }
        let staging = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }
        let snapshot = staging.appending(path: "vault.sqlite")
        try database.connection.copySnapshot(to: snapshot)
        let copy = try SQLiteConnection(url: snapshot, mode: .readOnlyImmutable)
        let recipients = try VaultDatabase.snapshot(of: copy, key: database.key).recipients
        guard recipients == database.recipients else { throw BackupFailure.mismatch }
        let snapshotVersion = try VaultDatabase.backupVersion(of: copy)
        let data = try Data(contentsOf: snapshot)
        let archive = try BackupEncryption.seal(data, recipient: recipients.recovery)
        let published = try settings.publish(archive, date: now, vault: recipients.recovery.backupIdentifier, version: snapshotVersion)
        settings.copies.insert(published, at: 0)
        settings.lastCheck = now
        try store(settings)
        if settings.copies.count > settings.schedule.retentionCount {
            try settings.rotate()
            try store(settings)
        }
        return (settings, false)
    }

    private func store(_ settings: BackupSettings) throws {
        let payload = try JSONEncoder().encode(settings)
        let mac = RowMAC.compute(table: "backup-settings-v1", columns: [.blob(payload)], key: database.key)
        let signed = try JSONEncoder().encode(SignedSettings(payload: payload, mac: mac))
        guard signed.count <= 4 * 1024 * 1024 else { throw BackupFailure.settings }
        try FileIO.atomicWrite(signed, to: settingsURL)
    }
}
