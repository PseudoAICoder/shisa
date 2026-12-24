import Darwin
import Foundation

public enum FileIOError: Error, Equatable, Sendable {
    case posix(operation: String, path: String, errno: Int32)
    case tooLarge(path: String)
}

public enum FileIO {
    public static let directoryMode: mode_t = 0o700
    public static let fileMode: mode_t = 0o600

    /// Creates `url` and any missing parents with mode 0700. Existing directories get their mode tightened to 0700.
    public static func ensureDirectory(_ url: URL) throws {
        let path = url.path(percentEncoded: false)
        var info = stat()
        if lstat(path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR else {
                throw FileIOError.posix(operation: "mkdir", path: path, errno: ENOTDIR)
            }
            if (info.st_mode & 0o777) != directoryMode, chmod(path, directoryMode) != 0 {
                throw FileIOError.posix(operation: "chmod", path: path, errno: errno)
            }
            return
        }
        let parent = url.deletingLastPathComponent()
        if parent.path(percentEncoded: false) != path {
            try ensureDirectory(parent)
        }
        if mkdir(path, directoryMode) != 0 && errno != EEXIST {
            throw FileIOError.posix(operation: "mkdir", path: path, errno: errno)
        }
        if chmod(path, directoryMode) != 0 {
            throw FileIOError.posix(operation: "chmod", path: path, errno: errno)
        }
    }

    /// Writes `data` to `url` atomically: temp file in the same directory, write, fsync, rename, fsync directory. Mode 0600.
    public static func atomicWrite(_ data: Data, to url: URL) throws {
        try data.withUnsafeBytes { try atomicWrite(bytes: $0, to: url) }
    }

    public static func atomicWrite(bytes: UnsafeRawBufferPointer, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        let tempURL = directory.appending(path: ".\(url.lastPathComponent).tmp-\(randomHex(byteCount: 6))")
        let tempPath = tempURL.path(percentEncoded: false)
        do {
            try writeNew(bytes: bytes, to: tempURL)
            try rename(from: tempURL, to: url)
        } catch {
            unlink(tempPath)
            throw error
        }
        try fsyncDirectory(directory)
    }

    /// Creates a new file (fails if it exists), writes `bytes`, fsyncs it. Mode 0600.
    public static func writeNew(bytes: UnsafeRawBufferPointer, to url: URL) throws {
        let path = url.path(percentEncoded: false)
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, fileMode)
        guard fd >= 0 else { throw FileIOError.posix(operation: "open", path: path, errno: errno) }
        defer { close(fd) }
        try writeAll(fd: fd, bytes: bytes, path: path)
        guard fsync(fd) == 0 else { throw FileIOError.posix(operation: "fsync", path: path, errno: errno) }
    }

    public static func rename(from: URL, to: URL) throws {
        let fromPath = from.path(percentEncoded: false)
        guard Darwin.rename(fromPath, to.path(percentEncoded: false)) == 0 else {
            throw FileIOError.posix(operation: "rename", path: fromPath, errno: errno)
        }
    }

    /// Renames `from` and fails when `to` exists.
    public static func renameExclusively(from: URL, to: URL) throws {
        let fromPath = from.path(percentEncoded: false)
        guard renamex_np(fromPath, to.path(percentEncoded: false), UInt32(RENAME_EXCL)) == 0 else {
            throw FileIOError.posix(operation: "rename", path: fromPath, errno: errno)
        }
    }

    public static func fsyncDirectory(_ url: URL) throws {
        let path = url.path(percentEncoded: false)
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw FileIOError.posix(operation: "open", path: path, errno: errno) }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw FileIOError.posix(operation: "fsync", path: path, errno: errno) }
    }

    /// Reads a whole regular file without following a final symlink, refusing files larger than `limit`.
    public static func readFile(_ url: URL, limit: Int) throws -> Data {
        let path = url.path(percentEncoded: false)
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw FileIOError.posix(operation: "open", path: path, errno: errno) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw FileIOError.posix(operation: "fstat", path: path, errno: errno) }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw FileIOError.posix(operation: "read", path: path, errno: EINVAL)
        }
        guard info.st_size <= limit else { throw FileIOError.tooLarge(path: path) }
        var data = Data(count: Int(info.st_size))
        var total = 0
        try data.withUnsafeMutableBytes { buffer in
            while total < buffer.count {
                let n = read(fd, buffer.baseAddress! + total, buffer.count - total)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw FileIOError.posix(operation: "read", path: path, errno: errno)
                }
                if n == 0 { break }
                total += n
            }
        }
        if total < data.count { data.removeSubrange(total...) }
        return data
    }

    static func writeAll(fd: Int32, bytes: UnsafeRawBufferPointer, path: String) throws {
        var offset = 0
        while offset < bytes.count {
            let n = write(fd, bytes.baseAddress! + offset, bytes.count - offset)
            if n < 0 {
                if errno == EINTR { continue }
                throw FileIOError.posix(operation: "write", path: path, errno: errno)
            }
            offset += n
        }
    }

    static func randomHex(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        arc4random_buf(&bytes, byteCount)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
