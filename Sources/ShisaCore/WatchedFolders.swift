import Darwin
import Foundation

/// The size, modification and status-change times, device, inode and link count of a file, as `lstat` or `fstat` give
/// them. Two equal stamps mean the same file with no change in between: an in-place write moves the status-change
/// time also when a program sets the modification time back.
public struct FileStamp: Equatable, Sendable {
    public var size: Int64
    public var modified: TimeInterval
    public var inode: UInt64
    public var changed: TimeInterval
    public var device: UInt64
    public var linkCount: UInt64

    public init(size: Int64, modified: TimeInterval, inode: UInt64 = 0, changed: TimeInterval = 0, device: UInt64 = 0, linkCount: UInt64 = 1) {
        self.size = size
        self.modified = modified
        self.inode = inode
        self.changed = changed
        self.device = device
        self.linkCount = linkCount
    }

    init(_ info: stat) {
        size = Int64(info.st_size)
        modified = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
        inode = UInt64(info.st_ino)
        changed = TimeInterval(info.st_ctimespec.tv_sec) + TimeInterval(info.st_ctimespec.tv_nsec) / 1_000_000_000
        device = UInt64(UInt32(bitPattern: info.st_dev))
        linkCount = UInt64(info.st_nlink)
    }

    /// The stamp of the regular file at `url`, or nil when there is none.
    public static func of(_ url: URL) -> FileStamp? {
        var info = stat()
        guard lstat(url.path(percentEncoded: false), &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return FileStamp(info)
    }
}

/// A file that a watched folder may take in: a regular file directly in the folder whose name is not ignored.
public struct FolderCandidate: Equatable, Sendable {
    public var name: String
    public var stamp: FileStamp
}

/// Which files a watched folder takes in, and when.
public enum FolderRules {
    /// A file is taken in only when it has not changed for this long. Events are debounced by the same time.
    public static let quietSeconds: TimeInterval = 2

    /// Temporary files of editors and of Shisa itself.
    public static func isIgnored(name: String) -> Bool {
        name == ".DS_Store" || name.hasPrefix("._") || name.hasPrefix(".#") || name.contains(".shisa-")
            || name.hasSuffix("~") || name.hasSuffix(".swp") || name.hasSuffix(".swx")
            || (name.count > 1 && name.hasPrefix("#") && name.hasSuffix("#"))
    }

    /// The candidates directly in `directory`. Subfolders, symbolic links, sockets and fifos are left out.
    public static func candidates(in directory: URL) throws -> [FolderCandidate] {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))
        return names.sorted().compactMap { name in
            guard !isIgnored(name: name) else { return nil }
            var info = stat()
            guard lstat(directory.appending(path: name).path(percentEncoded: false), &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG
            else { return nil }
            return FolderCandidate(name: name, stamp: FileStamp(info))
        }
    }

    /// The names of the folders directly in `directory`, whose files are not watched. Symbolic links are left out.
    public static func subfolders(in directory: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        return names.sorted().filter { isFolder(directory.appending(path: $0)) }
    }

    public static func isFolder(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path(percentEncoded: false), &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// The folder part of a `~`-form or absolute path.
    public static func parent(of path: String) -> String {
        let trimmed = path.trimmingTrailingSlash
        guard let slash = trimmed.lastIndex(of: "/") else { return trimmed }
        return slash == trimmed.startIndex ? "/" : String(trimmed[..<slash])
    }
}

/// What the watcher remembers between scans: the last look at each candidate, for the quiet period, the skips
/// already reported, so each is reported once until the file changes or is fixed and breaks again, the current
/// skips, until the file is taken in, removed, or its folder is no longer watched, and the files that wait for a prompt.
public struct FolderIntakeState: Sendable {
    private var looks: [String: FileStamp] = [:]
    private var reportedSkips: [String: FileStamp] = [:]
    private var currentSkips: [String: FolderSkip] = [:]
    public var queue = IntakeQueue()

    public init() {}

    /// The candidates left plain, by path: those of their last scan, those whose prompt the person refused, and those
    /// that wait for a prompt.
    public var skips: [FolderSkip] {
        (Array(currentSkips.values) + queue.skips.filter { currentSkips[$0.path] == nil }).sorted { $0.path < $1.path }
    }

    /// Records this look at `path`. True when the file has been quiet for `FolderRules.quietSeconds` and did not change
    /// since the previous look.
    public mutating func isSettled(_ path: String, _ stamp: FileStamp, now: Date) -> Bool {
        let previous = looks.updateValue(stamp, forKey: path)
        let quiet = now.timeIntervalSince1970 - stamp.modified >= FolderRules.quietSeconds
        return quiet && (previous == nil || previous == stamp)
    }

    /// Records `skip` as current. True when this skip at `stamp` was not reported yet.
    public mutating func recordSkip(_ skip: FolderSkip, _ stamp: FileStamp) -> Bool {
        currentSkips[skip.path] = skip
        queue.forget { $0 == skip.path }
        return reportedSkips.updateValue(stamp, forKey: skip.path) != stamp
    }

    public mutating func taken(_ path: String) {
        looks[path] = nil
        reportedSkips[path] = nil
        currentSkips[path] = nil
        queue.forget { $0 == path }
    }

    /// True when protecting `path` failed after an approval and the file has not changed since: it gets no new prompt.
    public func hasFailed(_ path: String, _ stamp: FileStamp) -> Bool {
        currentSkips[path]?.reason == .failed && reportedSkips[path] == stamp
    }

    /// Clears a skip of `path` that its last scan found, when the file is fine now.
    public mutating func clearSkip(_ path: String) {
        currentSkips[path] = nil
    }

    /// Forgets the files of `folder` that were not seen in its last scan.
    public mutating func retain(_ seen: Set<String>, in folder: String) {
        let keep = { (path: String) in FolderRules.parent(of: path) != folder || seen.contains(path) }
        forget { !keep($0) }
    }

    /// Forgets the files of folders that are no longer watched.
    public mutating func retainFolders(_ folders: Set<String>) {
        forget { !folders.contains(FolderRules.parent(of: $0)) }
    }

    private mutating func forget(where drop: (String) -> Bool) {
        looks = looks.filter { !drop($0.key) }
        reportedSkips = reportedSkips.filter { !drop($0.key) }
        currentSkips = currentSkips.filter { !drop($0.key) }
        queue.forget(where: drop)
    }
}

/// The result of one scan of watched folders.
public struct FolderIntake: Equatable, Sendable {
    /// New files protected.
    public var protected: [FileEntry] = []
    /// Every candidate left plain by this scan.
    public var skipped: [FolderSkip] = []
    /// The skips not reported before: announce these.
    public var newSkips: [FolderSkip] = []
    /// Candidates still changing; scan again after the quiet period.
    public var waiting: [String] = []
    /// The links of deleted files whose paths new files took: these wait for an approval from the link settle.
    public var revivals: [String] = []
    /// When the next intake prompt may start, or nil when no file waits for one.
    public var nextAsk: Date?

    public init() {}

    public mutating func append(_ other: FolderIntake) {
        if let next = other.nextAsk { nextAsk = min(nextAsk ?? next, next) }
        protected += other.protected
        skipped += other.skipped
        newSkips += other.newSkips
        waiting += other.waiting
        revivals += other.revivals
    }
}

/// The text of the notifications about watched folders. Never includes file content.
public enum FolderNotice {
    public static func protected(_ path: String) -> String {
        "Protected \(name(path)). Programs now need your approval to read it."
    }

    public static func skipped(_ skip: FolderSkip) -> String {
        switch skip.reason {
        case .tooLarge: "\(name(skip.path)) is larger than \(VaultStore.maxFileSizeText), so Shisa left it unprotected. Move it out of the folder."
        case .unreadable: "Shisa cannot read \(name(skip.path)), so it left it unprotected. Make it readable to you."
        case .failed: "Shisa could not protect \(name(skip.path)): \(skip.detail)"
        case .refused, .awaitingApproval: "\(name(skip.path)) is not protected yet."
        case .hardLinked: "\(name(skip.path)) has more than one hard link, so Shisa left it unprotected. Copy it to a new file."
        }
    }

    /// After a refused, timed-out or failed prompt for the new files at `paths` in `folder`: they stay plain.
    public static func notProtected(_ paths: [String], in folder: String) -> String {
        guard let first = paths.first, paths.count == 1 else {
            return "Shisa did not protect \(paths.count) new files in \(folder). They stay plain files. `shisa status` lists them."
        }
        let fix = ShellText.pathWord(first).map { "To protect it, run `shisa protect \($0)`." } ?? "`shisa status` lists it."
        return "Shisa did not protect \(name(first)) in \(folder). It stays a plain file. \(fix)"
    }

    private static func name(_ path: String) -> String {
        String(path.split(separator: "/").last ?? Substring(path))
    }
}
