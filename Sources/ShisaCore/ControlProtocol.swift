import Foundation

public let controlProtocolVersion = 6

/// Which files a request names: explicit paths (`~`-form), groups, folders, or everything. A folder names the files
/// whose links lie directly in it.
public struct FileSelection: Codable, Equatable, Sendable {
    public var paths: [String]
    public var groups: [String]
    public var folders: [String]
    public var all: Bool

    public init(paths: [String] = [], groups: [String] = [], folders: [String] = [], all: Bool = false) {
        self.paths = paths
        self.groups = groups
        self.folders = folders
        self.all = all
    }
}

/// A file in a watched folder that the vault did not take in, and why.
public struct FolderSkip: Codable, Equatable, Sendable {
    public enum Reason: String, Codable, Sendable {
        case tooLarge = "too_large"
        case unreadable
        case failed
        /// The person refused, or did not answer, the prompt to protect it.
        case refused
        /// It waits for the prompt to protect it.
        case awaitingApproval = "awaiting_approval"
        /// It has more than one hard link, so zeroing it would change the content of the other links.
        case hardLinked = "hard_linked"
    }

    public var path: String
    public var reason: Reason
    public var detail: String

    public init(path: String, reason: Reason, detail: String) {
        self.path = path
        self.reason = reason
        self.detail = detail
    }
}

/// The answer to `protectFolder`: the watched folder, the files protected now, the files left plain, and the names of the
/// folder's subfolders, whose files are not watched.
public struct FolderReport: Codable, Equatable, Sendable {
    public var folder: VaultFolder
    public var protected: [FileEntry]
    public var skipped: [FolderSkip]
    public var subfolders: [String]

    public init(folder: VaultFolder, protected: [FileEntry], skipped: [FolderSkip], subfolders: [String] = []) {
        self.folder = folder
        self.protected = protected
        self.skipped = skipped
        self.subfolders = subfolders
    }

    enum CodingKeys: String, CodingKey {
        case folder, protected, skipped, subfolders
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(folder: try c.decode(VaultFolder.self, forKey: .folder), protected: try c.decode([FileEntry].self, forKey: .protected),
                  skipped: try c.decode([FolderSkip].self, forKey: .skipped),
                  subfolders: try c.decodeIfPresent([String].self, forKey: .subfolders) ?? [])
    }
}

/// Names a file or a link: by its id, or by the path of one of its links.
public enum ItemRef: Codable, Equatable, Sendable {
    case id(String)
    case path(String)

    enum CodingKeys: String, CodingKey {
        case id, path
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let id = try c.decodeIfPresent(String.self, forKey: .id) {
            self = .id(id)
        } else {
            self = .path(try c.decode(String.self, forKey: .path))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .id(let id): try c.encode(id, forKey: .id)
        case .path(let path): try c.encode(path, forKey: .path)
        }
    }
}

public enum ControlRequest: Equatable, Sendable {
    case backup(BackupAction)
    case status
    case list
    case protect(path: String, groups: [String], content: Data)
    case update(path: String, content: Data)
    case protectFolder(path: String, groups: [String])
    case delete(ItemRef)
    case undelete(ItemRef)
    case purge(fileIDs: [String], allDeleted: Bool)
    case purgeVersions(fileIDs: [String])
    case unprotect(selection: FileSelection)
    case approve(selection: FileSelection, seconds: Int?, endOnLock: Bool = true)
    case lease(selection: FileSelection, seconds: Int?, endOnLock: Bool, command: [String])
    case lock
    case reload
    case initialize(replaceKeys: Bool)
    case groupList
    case groupAdd(group: String, paths: [String])
    case groupRemove(group: String, paths: [String])
    case groupDelete(group: String)
    case groupSet(group: String, unlockTogether: Bool)
    /// Opens the event stream. With `after`, the daemon sends retained events with a larger ID first.
    case subscribe(after: Int?)
    /// The app's answer to an `attention` event: whether the user can see it.
    case shown(id: Int, visible: Bool)
}

/// The `op` value of each control request. The role table is made of these (contract spec 3.2).
public enum ControlOperation: String, Codable, Sendable, CaseIterable {
    case backup, status, list, protect, update, delete, undelete, purge, unprotect, approve, lease, lock, reload
    case protectFolder = "protect_folder"
    case purgeVersions = "purge_versions"
    case initialize = "init"
    case groupList = "group_list"
    case groupAdd = "group_add"
    case groupRemove = "group_remove"
    case groupDelete = "group_delete"
    case groupSet = "group_set"
    case subscribe
    case shown

    /// The requests that a client may send on a long-lived connection (contract spec 4.2).
    public static let onStream: Set<ControlOperation> = [.shown]
}

extension ControlRequest {
    public var operation: ControlOperation {
        switch self {
        case .backup: .backup
        case .status: .status
        case .list: .list
        case .protect: .protect
        case .update: .update
        case .protectFolder: .protectFolder
        case .delete: .delete
        case .undelete: .undelete
        case .purge: .purge
        case .purgeVersions: .purgeVersions
        case .unprotect: .unprotect
        case .approve: .approve
        case .lease: .lease
        case .lock: .lock
        case .reload: .reload
        case .initialize: .initialize
        case .groupList: .groupList
        case .groupAdd: .groupAdd
        case .groupRemove: .groupRemove
        case .groupDelete: .groupDelete
        case .groupSet: .groupSet
        case .subscribe: .subscribe
        case .shown: .shown
        }
    }
}

public struct LinkProblem: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case missing
        case replaced
        case wrongTarget = "wrong_target"
        case folderMissing = "folder_missing"
        case volumeMissing = "volume_missing"
    }

    public var linkID: String
    public var fileID: String
    public var path: String
    public var kind: Kind

    public init(linkID: String, fileID: String, path: String, kind: Kind) {
        self.linkID = linkID
        self.fileID = fileID
        self.path = path
        self.kind = kind
    }
}

public struct StatusReport: Codable, Equatable, Sendable {
    /// Whether the vault is open, and if not, why.
    public var vault: VaultStatus
    public var mounted: Bool
    /// The file system module is off in System Settings. A mounted vault stays mounted, but macOS refuses the next mount.
    public var fileSystemOff: Bool
    public var gateMode: GateMode
    public var grants: [GrantInfo]
    public var problems: [LinkProblem]
    public let checks: [CheckResult]
    public package(set) var nativeCheck: RuntimeCheck?
    public var missingFolders: [String]
    /// Files in watched folders that the daemon left plain at its last scan.
    public var skippedFiles: [FolderSkip]
    public var groups: [GroupInfo]
    /// Neutral reasons why an update or a stop of the daemon must wait. Empty when it can go on.
    public var holdReasons: [String]

    public init(vault: VaultStatus = .open, mounted: Bool, fileSystemOff: Bool = false, gateMode: GateMode, grants: [GrantInfo], problems: [LinkProblem], checks: [CheckResult] = [],
                missingFolders: [String] = [], skippedFiles: [FolderSkip] = [], groups: [GroupInfo] = [], holdReasons: [String] = []) {
        self.vault = vault
        self.mounted = mounted
        self.fileSystemOff = fileSystemOff
        self.gateMode = gateMode
        self.grants = grants
        self.problems = problems
        var active: [CheckResult] = []
        if let cause = vault.check, checks.first(where: { $0.status == .fail }) != cause { active.append(cause) }
        if fileSystemOff && !checks.contains(where: { $0.reference.knownID == .fileSystemOff }) { active.append(.fileSystemOff(mounted: mounted)) }
        var seen = Set<CheckReference>()
        self.checks = (active + checks).filter { $0.status != .pass && seen.insert($0.reference).inserted }
        self.missingFolders = missingFolders
        self.skippedFiles = skippedFiles
        self.groups = groups
        self.holdReasons = holdReasons
    }

    /// The report of a daemon whose vault is not open.
    public init(closed vault: VaultStatus, checks: [CheckResult] = [], holdReasons: [String] = []) {
        self.init(vault: vault, mounted: false, gateMode: Config().gateMode, grants: [], problems: [], checks: checks, holdReasons: holdReasons)
    }

    enum CodingKeys: String, CodingKey {
        case vault, mounted, fileSystemOff, gateMode, grants, problems, checks, missingFolders, skippedFiles, groups
        case holdReasons = "hold_reasons"
    }

    private struct Vault: Codable {
        let state: VaultStatus.State
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let state = try c.decode(Vault.self, forKey: .vault).state
        let checks = try c.decode([CheckResult].self, forKey: .checks)
        let holds = try c.decode([String].self, forKey: .holdReasons)
        guard checks.allSatisfy({ $0.status != .pass }), Set(checks.map(\.reference)).count == checks.count,
              state != .closed || checks.contains(where: { $0.status == .fail }) else {
            throw DecodingError.dataCorruptedError(forKey: .checks, in: c, debugDescription: "invalid status checks")
        }
        guard state == .open else {
            let failure = state == .closed ? checks.first { $0.status == .fail } : nil
            self.init(closed: VaultStatus(state: state, check: failure), checks: checks, holdReasons: holds)
            return
        }
        self.init(mounted: try c.decode(Bool.self, forKey: .mounted), fileSystemOff: try c.decode(Bool.self, forKey: .fileSystemOff),
                  gateMode: try c.decode(GateMode.self, forKey: .gateMode), grants: try c.decode([GrantInfo].self, forKey: .grants),
                  problems: try c.decode([LinkProblem].self, forKey: .problems), checks: checks,
                  missingFolders: try c.decode([String].self, forKey: .missingFolders),
                  skippedFiles: try c.decode([FolderSkip].self, forKey: .skippedFiles),
                  groups: try c.decode([GroupInfo].self, forKey: .groups), holdReasons: holds)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Vault(state: vault.state), forKey: .vault)
        try c.encode(checks, forKey: .checks)
        try c.encode(holdReasons, forKey: .holdReasons)
        guard vault.state == .open else { return }
        try c.encode(mounted, forKey: .mounted)
        try c.encode(fileSystemOff, forKey: .fileSystemOff)
        try c.encode(gateMode, forKey: .gateMode)
        try c.encode(grants, forKey: .grants)
        try c.encode(problems, forKey: .problems)
        try c.encode(missingFolders, forKey: .missingFolders)
        try c.encode(skippedFiles, forKey: .skippedFiles)
        try c.encode(groups, forKey: .groups)
    }
}

/// A group as `list`, `status` and the group requests report it: its mark and how many active files it has.
public struct GroupInfo: Codable, Equatable, Sendable {
    public var name: String
    public var unlockTogether: Bool
    public var files: Int

    public init(name: String, unlockTogether: Bool, files: Int) {
        self.name = name
        self.unlockTogether = unlockTogether
        self.files = files
    }

    public init(_ name: String, in catalog: VaultCatalog) {
        self.init(name: name, unlockTogether: catalog.isMarked(name), files: catalog.activeMembers(of: name).count)
    }

    /// Every group of `catalog`: of a file, of a watched folder, or with a mark. Sorted by name.
    public static func all(in catalog: VaultCatalog) -> [GroupInfo] {
        catalog.groupNames.map { GroupInfo($0, in: catalog) }
    }
}

/// The answer to `groupAdd`, `groupRemove` and `groupSet`: the group after the change, and the paths (`~`-form) of the
/// files that went in or out. A file that was already as asked is not in `changed`.
public struct GroupReport: Codable, Equatable, Sendable {
    public var group: GroupInfo
    public var changed: [String]

    public init(group: GroupInfo, changed: [String] = []) {
        self.group = group
        self.changed = changed
    }
}

public struct ListItem: Codable, Equatable, Sendable {
    public var entry: FileEntry
    public var readableUntil: Date?
    /// Old content of the file, kept until `shisa purge --versions`.
    public var versions: [VaultVersion]

    public init(entry: FileEntry, readableUntil: Date?, versions: [VaultVersion] = []) {
        self.entry = entry
        self.readableUntil = readableUntil
        self.versions = versions
    }

    enum CodingKeys: String, CodingKey {
        case entry, readableUntil, versions
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(entry: try c.decode(FileEntry.self, forKey: .entry), readableUntil: try c.decodeIfPresent(Date.self, forKey: .readableUntil),
                  versions: try c.decodeIfPresent([VaultVersion].self, forKey: .versions) ?? [])
    }
}

public enum ControlErrorCode: String, Codable, Sendable {
    case failure
    case usage
    case denied
    case notFound = "not_found"
    case exists
    case unsupportedVersion = "unsupported_version"
}

public enum ControlResponse: Equatable, Sendable {
    case backup(BackupReport)
    case status(StatusReport)
    case list([ListItem], folders: [VaultFolder], groups: [GroupInfo])
    case folder(FolderReport)
    case group(GroupReport)
    case groups([GroupInfo])
    case entry(FileEntry)
    case unprotected([FileEntry])
    case purged([FileEntry])
    case purgedVersions([VaultVersion])
    case granted([GrantInfo])
    case leaseEnded(reason: GrantEndReason)
    case initialized(recoveryKey: String)
    case subscribed
    case event(Event)
    case ok
    case error(code: ControlErrorCode, message: String, check: CheckReference? = nil)
}

extension StatusReport {
    package var clientRefusal: (code: ControlErrorCode, message: String)? {
        guard let refusal = vault.refusal else { return nil }
        guard let nativeCheck, nativeCheck.blocksMount, nativeCheck.result == vault.check else { return refusal }
        return (refusal.code, [nativeCheck.detail, nativeCheck.fix].compactMap { $0 }.joined(separator: " "))
    }
}

extension ControlResponse {
    /// Why the daemon did not do a request. A `status` of a vault that is not open counts as a refusal too: it carries
    /// the error that each other request gets.
    public var refusal: (code: ControlErrorCode, message: String)? {
        switch self {
        case .error(let code, let message, _): (code, message)
        case .status(let report): report.clientRefusal
        default: nil
        }
    }
}

extension ControlRequest: Codable {
    enum CodingKeys: String, CodingKey {
        case backup, op, id, visible, after, path, paths, group, groups, content, selection, seconds
        case endOnLock = "end_on_lock"
        case unlockTogether = "unlock_together"
        case command
        case fileIDs = "file_ids"
        case allDeleted = "all_deleted"
        case target
        case replaceKeys = "replace_keys"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(ControlOperation.self, forKey: .op) {
        case .backup: self = .backup(try c.decode(BackupAction.self, forKey: .backup))
        case .status: self = .status
        case .list: self = .list
        case .protect:
            self = .protect(path: try c.decode(String.self, forKey: .path),
                            groups: try c.decode([String].self, forKey: .groups),
                            content: try c.decode(Data.self, forKey: .content))
        case .update:
            self = .update(path: try c.decode(String.self, forKey: .path),
                           content: try c.decode(Data.self, forKey: .content))
        case .protectFolder:
            self = .protectFolder(path: try c.decode(String.self, forKey: .path), groups: try c.decode([String].self, forKey: .groups))
        case .delete:
            self = .delete(try c.decode(ItemRef.self, forKey: .target))
        case .undelete:
            self = .undelete(try c.decode(ItemRef.self, forKey: .target))
        case .purge:
            self = .purge(fileIDs: try c.decode([String].self, forKey: .fileIDs),
                          allDeleted: try c.decodeIfPresent(Bool.self, forKey: .allDeleted) ?? false)
        case .purgeVersions:
            self = .purgeVersions(fileIDs: try c.decode([String].self, forKey: .fileIDs))
        case .unprotect:
            self = .unprotect(selection: try c.decode(FileSelection.self, forKey: .selection))
        case .approve:
            self = .approve(selection: try c.decode(FileSelection.self, forKey: .selection),
                            seconds: try c.decodeIfPresent(Int.self, forKey: .seconds),
                            endOnLock: try c.decodeIfPresent(Bool.self, forKey: .endOnLock) ?? true)
        case .lease:
            self = .lease(selection: try c.decode(FileSelection.self, forKey: .selection),
                          seconds: try c.decodeIfPresent(Int.self, forKey: .seconds),
                          endOnLock: try c.decodeIfPresent(Bool.self, forKey: .endOnLock) ?? false,
                          command: try c.decode([String].self, forKey: .command))
        case .lock: self = .lock
        case .reload: self = .reload
        case .initialize: self = .initialize(replaceKeys: try c.decode(Bool.self, forKey: .replaceKeys))
        case .groupList: self = .groupList
        case .groupAdd:
            self = .groupAdd(group: try c.decode(String.self, forKey: .group), paths: try c.decode([String].self, forKey: .paths))
        case .groupRemove:
            self = .groupRemove(group: try c.decode(String.self, forKey: .group), paths: try c.decode([String].self, forKey: .paths))
        case .groupDelete:
            self = .groupDelete(group: try c.decode(String.self, forKey: .group))
        case .groupSet:
            self = .groupSet(group: try c.decode(String.self, forKey: .group), unlockTogether: try c.decode(Bool.self, forKey: .unlockTogether))
        case .subscribe: self = .subscribe(after: try c.decodeIfPresent(Int.self, forKey: .after))
        case .shown: self = .shown(id: try c.decode(Int.self, forKey: .id), visible: try c.decode(Bool.self, forKey: .visible))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(operation, forKey: .op)
        switch self {
        case .backup(let action): try c.encode(action, forKey: .backup)
        case .status, .list, .lock, .reload, .groupList:
            break
        case .protect(let path, let groups, let content):
            try c.encode(path, forKey: .path)
            try c.encode(groups, forKey: .groups)
            try c.encode(content, forKey: .content)
        case .update(let path, let content):
            try c.encode(path, forKey: .path)
            try c.encode(content, forKey: .content)
        case .protectFolder(let path, let groups):
            try c.encode(path, forKey: .path)
            try c.encode(groups, forKey: .groups)
        case .delete(let target):
            try c.encode(target, forKey: .target)
        case .undelete(let target):
            try c.encode(target, forKey: .target)
        case .purge(let fileIDs, let allDeleted):
            try c.encode(fileIDs, forKey: .fileIDs)
            try c.encode(allDeleted, forKey: .allDeleted)
        case .purgeVersions(let fileIDs):
            try c.encode(fileIDs, forKey: .fileIDs)
        case .unprotect(let selection):
            try c.encode(selection, forKey: .selection)
        case .approve(let selection, let seconds, let endOnLock):
            try c.encode(selection, forKey: .selection)
            try c.encodeIfPresent(seconds, forKey: .seconds)
            if !endOnLock { try c.encode(false, forKey: .endOnLock) }
        case .lease(let selection, let seconds, let endOnLock, let command):
            try c.encode(selection, forKey: .selection)
            try c.encodeIfPresent(seconds, forKey: .seconds)
            try c.encode(endOnLock, forKey: .endOnLock)
            try c.encode(command, forKey: .command)
        case .initialize(let replaceKeys):
            try c.encode(replaceKeys, forKey: .replaceKeys)
        case .groupAdd(let group, let paths):
            try c.encode(group, forKey: .group)
            try c.encode(paths, forKey: .paths)
        case .groupRemove(let group, let paths):
            try c.encode(group, forKey: .group)
            try c.encode(paths, forKey: .paths)
        case .groupDelete(let group):
            try c.encode(group, forKey: .group)
        case .groupSet(let group, let unlockTogether):
            try c.encode(group, forKey: .group)
            try c.encode(unlockTogether, forKey: .unlockTogether)
        case .subscribe(let after):
            if let after, !(0...Event.maximumID).contains(after) { throw ControlCodingError.malformed }
            try c.encodeIfPresent(after, forKey: .after)
        case .shown(let id, let visible):
            guard (1...Event.maximumID).contains(id) else { throw ControlCodingError.malformed }
            try c.encode(id, forKey: .id)
            try c.encode(visible, forKey: .visible)
        }
    }
}

extension ControlResponse: Codable {
    enum CodingKeys: String, CodingKey {
        case backup, kind, status, items, folders, folder, group, groups, entry, entries, versions, grants, reason, code, message, check, event
        case recoveryKey = "recovery_key"
    }

    enum Kind: String, Codable {
        case backup, status, list, folder, group, groups, entry, unprotected, purged, granted
        case purgedVersions = "purged_versions"
        case leaseEnded = "lease_ended"
        case initialized
        case subscribed, event
        case ok, error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .backup: self = .backup(try c.decode(BackupReport.self, forKey: .backup))
        case .status: self = .status(try c.decode(StatusReport.self, forKey: .status))
        case .list:
            self = .list(try c.decode([ListItem].self, forKey: .items), folders: try c.decode([VaultFolder].self, forKey: .folders),
                         groups: try c.decode([GroupInfo].self, forKey: .groups))
        case .folder: self = .folder(try c.decode(FolderReport.self, forKey: .folder))
        case .group: self = .group(try c.decode(GroupReport.self, forKey: .group))
        case .groups: self = .groups(try c.decode([GroupInfo].self, forKey: .groups))
        case .entry: self = .entry(try c.decode(FileEntry.self, forKey: .entry))
        case .unprotected: self = .unprotected(try c.decode([FileEntry].self, forKey: .entries))
        case .purged: self = .purged(try c.decode([FileEntry].self, forKey: .entries))
        case .purgedVersions: self = .purgedVersions(try c.decode([VaultVersion].self, forKey: .versions))
        case .granted: self = .granted(try c.decode([GrantInfo].self, forKey: .grants))
        case .leaseEnded: self = .leaseEnded(reason: try c.decode(GrantEndReason.self, forKey: .reason))
        case .initialized: self = .initialized(recoveryKey: try c.decode(String.self, forKey: .recoveryKey))
        case .subscribed: self = .subscribed
        case .event: self = .event(try c.decode(Event.self, forKey: .event))
        case .ok: self = .ok
        case .error:
            self = .error(code: try c.decode(ControlErrorCode.self, forKey: .code),
                          message: try c.decode(String.self, forKey: .message),
                          check: try c.decodeIfPresent(CheckReference.self, forKey: .check))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .backup(let report):
            try c.encode(Kind.backup, forKey: .kind)
            try c.encode(report, forKey: .backup)
        case .status(let report):
            try c.encode(Kind.status, forKey: .kind)
            try c.encode(report, forKey: .status)
        case .list(let items, let folders, let groups):
            try c.encode(Kind.list, forKey: .kind)
            try c.encode(items, forKey: .items)
            try c.encode(folders, forKey: .folders)
            try c.encode(groups, forKey: .groups)
        case .folder(let report):
            try c.encode(Kind.folder, forKey: .kind)
            try c.encode(report, forKey: .folder)
        case .group(let report):
            try c.encode(Kind.group, forKey: .kind)
            try c.encode(report, forKey: .group)
        case .groups(let groups):
            try c.encode(Kind.groups, forKey: .kind)
            try c.encode(groups, forKey: .groups)
        case .entry(let entry):
            try c.encode(Kind.entry, forKey: .kind)
            try c.encode(entry, forKey: .entry)
        case .unprotected(let entries):
            try c.encode(Kind.unprotected, forKey: .kind)
            try c.encode(entries, forKey: .entries)
        case .purged(let entries):
            try c.encode(Kind.purged, forKey: .kind)
            try c.encode(entries, forKey: .entries)
        case .purgedVersions(let versions):
            try c.encode(Kind.purgedVersions, forKey: .kind)
            try c.encode(versions, forKey: .versions)
        case .granted(let grants):
            try c.encode(Kind.granted, forKey: .kind)
            try c.encode(grants, forKey: .grants)
        case .leaseEnded(let reason):
            try c.encode(Kind.leaseEnded, forKey: .kind)
            try c.encode(reason, forKey: .reason)
        case .initialized(let recoveryKey):
            try c.encode(Kind.initialized, forKey: .kind)
            try c.encode(recoveryKey, forKey: .recoveryKey)
        case .subscribed:
            try c.encode(Kind.subscribed, forKey: .kind)
        case .event(let event):
            guard (1...Event.maximumID).contains(event.id) else { throw ControlCodingError.malformed }
            try c.encode(Kind.event, forKey: .kind)
            try c.encode(event, forKey: .event)
        case .ok:
            try c.encode(Kind.ok, forKey: .kind)
        case .error(let code, let message, let check):
            try c.encode(Kind.error, forKey: .kind)
            try c.encode(code, forKey: .code)
            guard code != .unsupportedVersion else { throw ControlCodingError.malformed }
            try c.encode(message, forKey: .message)
            try c.encodeIfPresent(check, forKey: .check)
        }
    }
}

public struct FileRef: Codable, Hashable, Sendable {
    public var id: String
    public var path: String
    public var groups: [String]

    public init(id: String, path: String, groups: [String] = []) {
        self.id = id
        self.path = path
        self.groups = groups
    }
}

public enum Reason: Codable, Equatable, Sendable {
    case open
    case approve(endOnLock: Bool? = nil)
    case unprotect
    case run(commandLine: [String], endOnLock: Bool? = nil)
    case update
    /// Make plain files the new content of protected files. `revived` are the IDs of the deleted files among them: they
    /// become active again and go back in their groups.
    case reimport(revived: [String])
    case delete
    case purge
    case purgeVersions
    /// Put protected files in a group that they were not in.
    case addToGroup(group: String)
    /// Take protected files out of a group.
    case removeFromGroup(group: String)
    case deleteGroup(group: String, deletedFiles: [String]? = nil, folders: [String]? = nil)
    /// Mark a group, so that its files unlock together. `ApprovalRequest.files` are its active files, possibly none.
    case markGroup(group: String)
    /// Remove the mark of a group. `ApprovalRequest.files` are its active files, possibly none.
    case unmarkGroup(group: String)
    /// Protect the plain file at `path` and put it in `groups`, possibly none. `ApprovalRequest.files` is empty: the file
    /// has no ID yet.
    case protectFile(path: String, groups: [String])
    /// Watch `folder`, protect the `plainFiles` plain files in it, and give `groups` to them and to the protected files in
    /// it. `ApprovalRequest.files` are the protected files in it that are not in all of `groups` yet, possibly none.
    /// `plainPaths` lists the plain files when the request supplies their paths.
    case watch(folder: String, groups: [String], plainFiles: Int, plainPaths: [String]? = nil)
    /// Protect new plain files that the watched `folder` found, at `paths`, and put them in `groups`, possibly none.
    /// `ApprovalRequest.files` is empty: the files have no IDs yet.
    case protectNewFiles(folder: String, paths: [String], groups: [String])
    /// Undelete a file and put it back in `groups`, possibly none.
    case undelete(groups: [String])
    /// Replace a vault that has no entry, its device key and its recovery key with new ones. `ApprovalRequest.files` is empty.
    case replaceEmptyVault
    case backupSettings(String)
}

/// The files that a request also unlocks because they are in a marked group of a file in `ApprovalRequest.files`,
/// and the marked groups that bring them in.
public struct Companions: Codable, Equatable, Sendable {
    public var files: [FileRef]
    public var groups: [String]

    public init(files: [FileRef] = [], groups: [String] = []) {
        self.files = files
        self.groups = GroupName.normalized(groups)
    }

    public static let none = Companions()

    public var isEmpty: Bool { files.isEmpty }

    /// Without the files in `ids`, and without the groups that then bring in no file.
    public func removing(_ ids: Set<String>) -> Companions {
        let kept = files.filter { !ids.contains($0.id) }
        return Companions(files: kept, groups: groups.filter { group in kept.contains { $0.groups.contains(group) } })
    }
}

public struct ApprovalRequest: Codable, Equatable, Sendable {
    public let id: UUID
    public let files: [FileRef]
    public let companions: Companions
    public let reason: Reason
    public let requestedSeconds: Int
    public let maximumSeconds: Int?
    public let created: Date
    /// Folder watches that the same unprotect approval stops.
    public let foldersToUnwatch: [String]?

    public init(id: UUID = UUID(), files: [FileRef], companions: Companions = .none, reason: Reason, requestedSeconds: Int,
                created: Date, maximumSeconds: Int? = nil, foldersToUnwatch: [String]? = nil) {
        self.id = id
        self.files = files
        self.companions = companions
        self.reason = reason
        self.requestedSeconds = requestedSeconds
        self.maximumSeconds = maximumSeconds
        self.created = created
        self.foldersToUnwatch = foldersToUnwatch
    }

    /// `files` and then the companions: every file that the request unlocks.
    public var allFiles: [FileRef] { files + companions.files }
}

public enum ApprovalResult: Codable, Equatable, Sendable {
    case approved
    case denied
    case screenLocked
    case cancelled
    case timedOut
    case failed(message: String)
}

/// The single approval path. Phase 1 has only a local Touch ID approver. A remote approver is a paired key, not an implementation of this protocol.
public protocol Approver: Sendable {
    func approve(_ request: ApprovalRequest) async -> ApprovalResult
}
