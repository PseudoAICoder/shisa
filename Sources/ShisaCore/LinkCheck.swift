import Darwin
import Foundation

/// What happened to a link, as the disk shows it now (spec 4.12, link events). Tested in this order: our symlink at
/// the stored path; a plain file there (a tool replaced the link); the link's own inode somewhere else, in a Trash or
/// not; another entry at the stored path; and, with nothing there, the volume or the folder that is gone.
public enum LinkFate: Equatable, Sendable {
    case inPlace(LinkPlacement)
    case moved(LinkPlacement)
    case trashed(LinkPlacement)
    case replaced(FileStamp)
    case wrongTarget
    case removed
    case folderMissing
    case volumeMissing
}

/// A symlink into the mount found on disk: its `~`-form path and the identity of the symlink itself.
public struct LinkPlacement: Equatable, Sendable {
    public let path: String
    public let device: Int64
    public let inode: Int64
}

/// Finds a link at its stored path, or by its device and inode with `fsgetpath` after the user moved it.
public struct LinkLocator: Sendable {
    public let paths: VaultPaths
    public let trash: TrashLocator

    public init(paths: VaultPaths, trash: TrashLocator? = nil) {
        self.paths = paths
        self.trash = trash ?? TrashLocator(home: paths.home)
    }

    public func locate(_ link: VaultLink, name: String) -> LinkFate {
        let expected = paths.mountedFile(linkID: link.id, name: name).path(percentEncoded: false)
        let stored = paths.expand(link.path).path(percentEncoded: false)
        if let placement = placement(at: stored, expected: expected) { return .inPlace(placement) }
        var info = stat()
        let present = lstat(stored, &info) == 0
        if present, info.st_mode & S_IFMT == S_IFREG { return .replaced(FileStamp(info)) }
        if let device = link.device, let inode = link.inode, let current = Self.currentPath(device: device, inode: inode),
           current != stored, let placement = placement(at: current, expected: expected), placement.inode == inode {
            return trash.isInTrash(current) ? .trashed(placement) : .moved(placement)
        }
        if present { return .wrongTarget }
        return absence(of: stored)
    }

    private func absence(of path: String) -> LinkFate {
        let folder = FolderRules.parent(of: path)
        guard !FolderRules.isFolder(URL(filePath: folder)) else { return .removed }
        return Self.volumeOf(path).map { !MountInfo.mountedPaths().contains($0) } == true ? .volumeMissing : .folderMissing
    }

    private static func volumeOf(_ path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2, parts[0] == "Volumes" else { return nil }
        return "/Volumes/\(parts[1])"
    }

    /// The path for prompts and status: where the link is now, or its last known path.
    public func currentPath(_ link: VaultLink, name: String) -> String {
        switch locate(link, name: name) {
        case .inPlace(let placement), .moved(let placement): placement.path
        case .trashed, .replaced, .wrongTarget, .removed, .folderMissing, .volumeMissing: link.path
        }
    }

    public func placement(at path: String, expected: String) -> LinkPlacement? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFLNK,
              (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) == expected
        else { return nil }
        return LinkPlacement(path: tildePath(path), device: Int64(info.st_dev), inode: Int64(bitPattern: info.st_ino))
    }

    private func tildePath(_ path: String) -> String {
        let direct = paths.tildePath(URL(filePath: path))
        guard direct.hasPrefix("/"), let realHome = TrashLocator.realPath(paths.home.path(percentEncoded: false)),
              path.hasPrefix(realHome + "/")
        else { return direct }
        return "~" + path.dropFirst(realHome.count)
    }

    static func currentPath(device: Int64, inode: Int64) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        for var fsid in fileSystemIDs(device: device) {
            let length = fsgetpath(&buffer, buffer.count, &fsid, UInt64(bitPattern: inode))
            if length > 0 {
                return buffer.withUnsafeBufferPointer { pointer in
                    String(decoding: UnsafeRawBufferPointer(start: pointer.baseAddress, count: length).prefix { $0 != 0 },
                           as: UTF8.self)
                }
            }
        }
        return nil
    }

    private static func fileSystemIDs(device: Int64) -> [fsid_t] {
        let short = fsid_t(val: (Int32(truncatingIfNeeded: device), 0))
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [short] }
        var buffer = [Darwin.statfs](repeating: Darwin.statfs(), count: Int(count) + 8)
        let filled = buffer.withUnsafeMutableBufferPointer { pointer in
            getfsstat(pointer.baseAddress, Int32(pointer.count * MemoryLayout<Darwin.statfs>.stride), MNT_NOWAIT)
        }
        let matching = buffer.prefix(Int(max(filled, 0))).map(\.f_fsid).filter { $0.val.0 == Int32(truncatingIfNeeded: device) }
        return matching + [short]
    }
}

/// A link that moved since the store last recorded it.
public struct MovedLink: Equatable, Sendable {
    public let linkID: String
    public let placement: LinkPlacement

    public init(linkID: String, placement: LinkPlacement) {
        self.linkID = linkID
        self.placement = placement
    }
}

/// The fate of one active link.
public struct LinkReading: Equatable, Sendable {
    public let link: VaultLink
    public let file: VaultFile
    public let fate: LinkFate
}

public struct LinkScan: Equatable, Sendable {
    public var readings: [LinkReading] = []

    /// Links found at a new place outside a Trash, and links in place whose device or inode changed.
    public var moved: [MovedLink] {
        readings.compactMap { reading in
            switch reading.fate {
            case .moved(let placement): MovedLink(linkID: reading.link.id, placement: placement)
            case .inPlace(let placement) where placement.device != reading.link.device || placement.inode != reading.link.inode:
                MovedLink(linkID: reading.link.id, placement: placement)
            default: nil
            }
        }
    }

    public var problems: [LinkProblem] {
        readings.compactMap { reading in
            LinkProblem.Kind(reading.fate).map {
                LinkProblem(linkID: reading.link.id, fileID: reading.file.id, path: reading.link.path, kind: $0)
            }
        }
    }

    /// Links that are not in place: they need a classification after the settle delay.
    public var unsettled: [String] {
        readings.filter { if case .inPlace = $0.fate { false } else { true } }.map(\.link.id)
    }
}

extension LinkProblem.Kind {
    init?(_ fate: LinkFate) {
        switch fate {
        case .inPlace, .moved: return nil
        case .trashed, .removed: self = .missing
        case .replaced: self = .replaced
        case .wrongTarget: self = .wrongTarget
        case .folderMissing: self = .folderMissing
        case .volumeMissing: self = .volumeMissing
        }
    }
}

/// Checks that each link of an active file still holds the symlink into the mount, and finds links that moved.
public enum LinkCheck {
    public static func scan(_ catalog: VaultCatalog, paths: VaultPaths, trash: TrashLocator? = nil) -> LinkScan {
        let locator = LinkLocator(paths: paths, trash: trash)
        var scan = LinkScan()
        for link in catalog.activeLinks {
            guard let file = catalog.file(id: link.fileID) else { continue }
            scan.readings.append(LinkReading(link: link, file: file, fate: locator.locate(link, name: file.name)))
        }
        return scan
    }

    public static func problems(_ catalog: VaultCatalog, paths: VaultPaths) -> [LinkProblem] {
        scan(catalog, paths: paths).problems
    }
}

/// The mount table, read without touching any mounted volume.
public enum MountInfo {
    public struct Mount: Equatable, Sendable {
        public var path: String
        public var type: String
    }

    public static func mountedPaths() -> [String] {
        mounts().map(\.path)
    }

    public static func mounts() -> [Mount] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        var buffer = [Darwin.statfs](repeating: Darwin.statfs(), count: Int(count) + 8)
        let filled = buffer.withUnsafeMutableBufferPointer { pointer in
            getfsstat(pointer.baseAddress, Int32(pointer.count * MemoryLayout<Darwin.statfs>.stride), MNT_NOWAIT)
        }
        guard filled > 0 else { return [] }
        return buffer.prefix(Int(filled)).map { entry in
            var name = entry.f_mntonname
            var type = entry.f_fstypename
            return Mount(path: text(&name), type: text(&type))
        }
    }

    private static func text<T>(_ field: inout T) -> String {
        withUnsafeBytes(of: &field) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    public static func resolvedPath(_ url: URL) -> String? {
        guard let resolved = realpath(url.path(percentEncoded: false), nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
