import Darwin
import Foundation

package final class EventIDStore: Sendable {
    static let blockSize = 4096

    enum Failure: Error {
        case alreadyOwned
        case invalidCounter
        case exhausted
    }

    private struct Counter: Codable, Sendable {
        let installation: UUID
        let upperBound: Int
    }

    private let file: URL
    private let lockPath: String
    private let lock: Int32

    package init(paths: VaultPaths) throws {
        let directory = paths.eventIDDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: Int(FileIO.directoryMode)])
        try FileIO.ensureDirectory(directory)
        file = directory.appending(path: "counter.json")
        lockPath = directory.appending(path: "lock").path(percentEncoded: false)
        let fd = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, FileIO.fileMode)
        guard fd >= 0 else { throw FileIOError.posix(operation: "open", path: lockPath, errno: errno) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            if code == EWOULDBLOCK { throw Failure.alreadyOwned }
            throw FileIOError.posix(operation: "flock", path: lockPath, errno: code)
        }
        lock = fd
    }

    deinit {
        flock(lock, LOCK_UN)
        close(lock)
    }

    package static func installation(paths: VaultPaths) throws -> UUID? {
        try read(paths.eventIDDirectory.appending(path: "counter.json"))?.installation
    }

    private static func read(_ file: URL) throws -> Counter? {
        let data: Data
        do {
            data = try FileIO.readFile(file, limit: 256)
        } catch FileIOError.posix(operation: "open", path: _, errno: ENOENT) {
            return nil
        }
        guard let counter = try? JSONDecoder().decode(Counter.self, from: data),
              (2...Event.maximumID + 1).contains(counter.upperBound)
        else { throw Failure.invalidCounter }
        return counter
    }

    package func reserve(after current: Int?) throws -> Range<Int> {
        var marker = stat()
        guard fstat(lock, &marker) == 0 else { throw posix("fstat") }
        guard (marker.st_mode & S_IFMT) == S_IFREG else { throw Failure.invalidCounter }
        if current == nil {
            var directory = file.deletingLastPathComponent()
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
            try FileIO.fsyncDirectory(directory.deletingLastPathComponent())
        }
        let prior = try Self.read(file)
        if current != nil || marker.st_size != 0 {
            guard let prior, prior.upperBound >= (current ?? 1) else { throw Failure.invalidCounter }
        }
        let storedBound = prior?.upperBound ?? 1
        let lowerBound = current ?? storedBound
        guard lowerBound <= Event.maximumID else { throw Failure.exhausted }
        let upperBound = min(storedBound + Self.blockSize, Event.maximumID + 1)
        let counter = Counter(installation: prior?.installation ?? UUID(), upperBound: upperBound)
        try FileIO.atomicWrite(JSONEncoder().encode(counter), to: file)
        if current == nil {
            if marker.st_size == 0 {
                var initialized: UInt8 = 1
                guard pwrite(lock, &initialized, 1, 0) == 1 else { throw posix("pwrite") }
            }
            guard fsync(lock) == 0 else { throw posix("fsync") }
        }
        return lowerBound..<upperBound
    }

    private func posix(_ operation: String) -> FileIOError {
        .posix(operation: operation, path: lockPath, errno: errno)
    }
}
