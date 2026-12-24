import Darwin
import Foundation

public enum FileState: String, Codable, Sendable {
    case active
    case deleted
}

/// One row of the `files` table (spec 4.4a) without its ciphertext.
public struct VaultFile: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var size: Int
    public var mode: UInt16
    public var groups: [String] {
        didSet { groups = GroupName.normalized(groups) }
    }
    public var added: Date
    public var updated: Date
    public var state: FileState
    public var deletedAt: Date?

    public init(
        id: String, name: String, size: Int, mode: UInt16, groups: [String] = [], added: Date, updated: Date? = nil,
        state: FileState = .active, deletedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.size = size
        self.mode = mode & 0o7777
        self.groups = GroupName.normalized(groups)
        self.added = added.wholeSeconds
        self.updated = (updated ?? added).wholeSeconds
        self.state = state
        self.deletedAt = deletedAt?.wholeSeconds
    }
}

/// One row of the `links` table (spec 4.4a): a symlink at `path` (`~`-form) to `mnt/<id>/<name>`. `device` and `inode`
/// identify the symlink itself, so a moved link can be found again.
public struct VaultLink: Codable, Equatable, Sendable {
    public var id: String
    public var fileID: String
    public var path: String
    public var device: Int64?
    public var inode: Int64?
    public var added: Date
    public var seen: Date?

    public init(id: String, fileID: String, path: String, device: Int64? = nil, inode: Int64? = nil, added: Date, seen: Date? = nil) {
        self.id = id
        self.fileID = fileID
        self.path = path
        self.device = device
        self.inode = inode
        self.added = added.wholeSeconds
        self.seen = seen?.wholeSeconds
    }

    public var isPlaced: Bool { device != nil && inode != nil }
}

/// One row of the `folders` table: a folder (`~`-form path) whose top-level files the daemon protects as they appear.
/// `groups` (its `folder_groups` rows) are given to each file it protects.
public struct VaultFolder: Codable, Equatable, Sendable {
    public var id: String
    public var path: String
    public var groups: [String] {
        didSet { groups = GroupName.normalized(groups) }
    }
    public var added: Date

    public init(id: String, path: String, groups: [String] = [], added: Date) {
        self.id = id
        self.path = path
        self.groups = GroupName.normalized(groups)
        self.added = added.wholeSeconds
    }
}

/// One row of the `groups` table: the settings of a group. A group with no row has the defaults (not marked).
/// With `unlockTogether`, unlocking a file of the group also unlocks the other active files of the group.
public struct VaultGroup: Codable, Equatable, Sendable {
    public var name: String
    public var unlockTogether: Bool
    public var changed: Date

    public init(name: String, unlockTogether: Bool, changed: Date) {
        self.name = name
        self.unlockTogether = unlockTogether
        self.changed = changed.wholeSeconds
    }
}

/// Why newer content replaced a version: a re-import of a plain file at a link path, or `shisa update`.
public enum VersionCause: String, Codable, Sendable {
    case reimport
    case update
}

/// One row of the `versions` table (spec 4.4a) without its ciphertext: content of `fileID` that newer content replaced.
/// The ciphertext is the old document unchanged, so it stays bound to `fileID`.
public struct VaultVersion: Codable, Equatable, Sendable {
    public var id: String
    public var fileID: String
    public var size: Int
    public var stored: Date
    public var replaced: Date
    public var cause: VersionCause

    public init(id: String, fileID: String, size: Int, stored: Date, replaced: Date, cause: VersionCause) {
        self.id = id
        self.fileID = fileID
        self.size = size
        self.stored = stored.wholeSeconds
        self.replaced = replaced.wholeSeconds
        self.cause = cause
    }
}

/// The verified rows of `files`, `links`, `folders`, `versions` and `groups`, as the daemon serves them. The group
/// memberships are in `VaultFile.groups` and `VaultFolder.groups`.
public struct VaultCatalog: Equatable, Sendable {
    public var files: [VaultFile]
    public var links: [VaultLink]
    public var folders: [VaultFolder]
    public var versions: [VaultVersion]
    public var groups: [VaultGroup]

    public init(
        files: [VaultFile] = [], links: [VaultLink] = [], folders: [VaultFolder] = [], versions: [VaultVersion] = [],
        groups: [VaultGroup] = []
    ) {
        self.files = files
        self.links = links.filter { link in files.contains { $0.id == link.fileID } }
        self.folders = folders
        self.versions = versions.filter { version in files.contains { $0.id == version.fileID } }
        self.groups = groups.sorted { $0.name < $1.name }
    }

    /// The settings of `name`, or nil when the group has no `groups` row.
    public func group(named name: String) -> VaultGroup? {
        groups.first { $0.name == name }
    }

    public func isMarked(_ name: String) -> Bool {
        group(named: name)?.unlockTogether ?? false
    }

    /// Every group name in the vault: of a file, of a watched folder, or with a `groups` row. Sorted.
    public var groupNames: [String] {
        GroupName.normalized(files.flatMap(\.groups) + folders.flatMap(\.groups) + groups.map(\.name))
    }

    /// The files in `name`, active and deleted.
    public func members(of name: String) -> [VaultFile] {
        files.filter { $0.groups.contains(name) }
    }

    public func activeMembers(of name: String) -> [VaultFile] {
        members(of: name).filter { $0.state == .active }
    }

    /// The groups of `fileID` that are marked to unlock together.
    public func markedGroups(of fileID: String) -> [String] {
        file(id: fileID)?.groups.filter(isMarked) ?? []
    }

    /// The files that unlock with `fileID`: the active members of its marked groups, without `fileID`. Not transitive:
    /// the other groups of those members are not followed.
    public func companions(of fileID: String) -> [VaultFile] {
        let marked = Set(markedGroups(of: fileID))
        guard !marked.isEmpty else { return [] }
        return files.filter { $0.id != fileID && $0.state == .active && !marked.isDisjoint(with: $0.groups) }
    }

    /// What unlocking all of `fileIDs` adds: the companions of each of them, each once and none of `fileIDs`, in catalog
    /// order. Each member names the first of `fileIDs` that brings it in. `groups` are the marked groups of `fileIDs` that
    /// bring in at least one member.
    public func companions(of fileIDs: [String]) -> CompanionSet {
        let named = Set(fileIDs)
        var bringer: [String: String] = [:]
        var groups = Set<String>()
        for id in fileIDs {
            let marked = Set(markedGroups(of: id))
            for companion in companions(of: id) where !named.contains(companion.id) {
                if bringer[companion.id] == nil { bringer[companion.id] = id }
                groups.formUnion(marked.intersection(companion.groups))
            }
        }
        let members = files.compactMap { file in bringer[file.id].map { CompanionSet.Member(file: file, with: $0) } }
        return CompanionSet(members: members, groups: GroupName.normalized(groups))
    }

    public func versions(of fileID: String) -> [VaultVersion] {
        versions.filter { $0.fileID == fileID }
    }

    public func folder(path: String) -> VaultFolder? {
        folders.first { $0.path == path }
    }

    /// The watched folder that holds `path` (`~`-form) directly, if any.
    public func watchedFolder(holding path: String) -> VaultFolder? {
        folder(path: FolderRules.parent(of: path))
    }

    public func file(id: String) -> VaultFile? {
        files.first { $0.id == id }
    }

    public func link(id: String) -> VaultLink? {
        links.first { $0.id == id }
    }

    public func link(path: String) -> VaultLink? {
        links.first { $0.path == path }
    }

    /// The link at `path` whose file is active, if any.
    public func activeLink(path: String) -> VaultLink? {
        links.first { $0.path == path && file(id: $0.fileID)?.state == .active }
    }

    /// The deleted file whose link is at `path`, the most recently deleted first.
    public func deletedFile(linkPath path: String) -> VaultFile? {
        deletedLinks(path: path).compactMap { file(id: $0.fileID) }
            .max { ($0.deletedAt ?? .distantPast) < ($1.deletedAt ?? .distantPast) }
    }

    /// The links at `path` whose files are deleted.
    public func deletedLinks(path: String) -> [VaultLink] {
        links.filter { $0.path == path && file(id: $0.fileID)?.state == .deleted }
    }

    public func links(of fileID: String) -> [VaultLink] {
        links.filter { $0.fileID == fileID }
    }

    public var activeLinks: [VaultLink] {
        let active = Set(files.filter { $0.state == .active }.map(\.id))
        return links.filter { active.contains($0.fileID) }
    }

    public func reference(for link: VaultLink) -> FileRef? {
        file(id: link.fileID).map { FileRef(id: $0.id, path: link.path, groups: $0.groups) }
    }

    public func displayPath(fileID: String) -> String? {
        links(of: fileID).first?.path ?? file(id: fileID)?.name
    }
}

/// The files that unlock with others because they share a marked group (`VaultCatalog.companions(of:)`).
public struct CompanionSet: Equatable, Sendable {
    public struct Member: Equatable, Sendable {
        public var file: VaultFile
        /// The id of the file whose marked group brings this one in.
        public var with: String
    }

    public var members: [Member]
    public var groups: [String]
}

public enum VaultID {
    public static func isValid(_ id: String) -> Bool {
        id.utf8.count == 16 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    public static func make() -> String {
        FileIO.randomHex(byteCount: 8)
    }
}

extension Date {
    var wholeSeconds: Date {
        Date(timeIntervalSince1970: timeIntervalSince1970.rounded(.down))
    }

    var epochSeconds: Int64 {
        Int64(timeIntervalSince1970.rounded(.down))
    }

    init(epochSeconds: Int64) {
        self.init(timeIntervalSince1970: TimeInterval(epochSeconds))
    }
}
