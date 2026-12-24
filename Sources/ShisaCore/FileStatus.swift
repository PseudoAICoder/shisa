import Darwin
import Foundation

/// What the location check needs to know about one path, from `lstat` (a symlink is not followed).
public struct FileStatus: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case directory
        case file
        case symlink
        case other
    }

    public var owner: uid_t
    public var mode: mode_t
    public var kind: Kind

    public init(owner: uid_t, mode: mode_t, kind: Kind) {
        self.owner = owner
        self.mode = mode
        self.kind = kind
    }

    public var groupOrOtherCanWrite: Bool { mode & 0o022 != 0 }
}

public protocol FileStatusProvider: Sendable {
    func status(_ path: String) -> FileStatus?
    /// Every path inside `folder`, without following symlinks; nil when the folder cannot be read.
    func entries(under folder: String) -> [String]?
}

public struct FileStatusReader: FileStatusProvider {
    public init() {}

    public func status(_ path: String) -> FileStatus? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        let kind: FileStatus.Kind
        switch info.st_mode & S_IFMT {
        case S_IFDIR: kind = .directory
        case S_IFREG: kind = .file
        case S_IFLNK: kind = .symlink
        default: kind = .other
        }
        return FileStatus(owner: info.st_uid, mode: info.st_mode & 0o7777, kind: kind)
    }

    public func entries(under folder: String) -> [String]? {
        guard let enumerator = FileManager.default.enumerator(atPath: folder) else { return nil }
        var paths: [String] = []
        while let relative = enumerator.nextObject() as? String {
            paths.append(folder + "/" + relative)
        }
        return paths
    }

    public static func resolved(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }
}
