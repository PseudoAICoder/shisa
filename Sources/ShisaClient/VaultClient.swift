import Foundation
import ShisaCore

/// What an action did, and the lines that the CLI prints for it.
public struct ActionResult<Value: Sendable>: Sendable {
    public let value: Value
    public let lines: [String]

    public init(_ value: Value, lines: [String]) {
        self.value = value
        self.lines = lines
    }
}

extension ActionResult: Equatable where Value: Equatable {}

/// The actions of Shisa, one function for each. The CLI commands and the Mac app call the same functions.
///
/// Each function opens its own connection and blocks until the daemon answers; a change waits for the Touch ID prompt
/// that the daemon shows. Call them off the main actor. Nothing is written to standard output.
/// Errors are `ClientError`.
public struct VaultClient: Sendable {
    public typealias Connector = @Sendable () throws -> any ControlClient

    public let paths: VaultPaths
    let connector: Connector

    public init(paths: VaultPaths = ClientPaths.current(), connect: @escaping Connector = { try DaemonClient.connect() }) {
        self.paths = paths
        connector = connect
    }

    /// The absolute location of a path as a person types it, or in the `~` form that the daemon reports.
    public func url(_ path: String) -> URL {
        ClientPaths.absolute(path, paths: paths)
    }

    public func connect() throws -> any ControlClient {
        try connector()
    }

    func withConnection<Value>(_ body: (any ControlClient) throws -> Value) throws -> Value {
        let client = try connect()
        defer { client.close() }
        return try body(client)
    }

    static func unexpected(_ action: String) -> ClientError {
        .failure("unexpected reply to \(action)")
    }

    static func text(_ url: URL) -> String {
        url.path(percentEncoded: false)
    }
}

// MARK: State

/// The answer to `status`: the daemon's report, and the files that its ids name.
public struct StatusSnapshot: Equatable, Sendable {
    public var report: StatusReport
    public var items: [ListItem]

    public init(report: StatusReport, items: [ListItem]) {
        self.report = report
        self.items = items
    }
}

public struct ListSnapshot: Equatable, Sendable {
    public var catalog: Catalog
    /// The paths of the watched folders that are missing on disk.
    public var missingFolders: Set<String>

    public init(catalog: Catalog, missingFolders: Set<String> = []) {
        self.catalog = catalog
        self.missingFolders = missingFolders
    }
}

extension VaultClient {
    /// `shisa status`. Throws `ClientError.daemonNotRunning` when no genuine daemon answers;
    /// `StatusReportText.notRunningLines` has the text for that state.
    public func status(includingClosed: Bool = false) throws -> ActionResult<StatusSnapshot> {
        try withConnection { client in
            let report = try client.report()
            if let refusal = report.vault.refusal {
                guard includingClosed else {
                    throw ClientError(code: refusal.code, message: refusal.message, check: report.vault.check?.reference)
                }
                return ActionResult(StatusSnapshot(report: report, items: []), lines: [refusal.message])
            }
            let snapshot = StatusSnapshot(report: report, items: try client.catalog().items)
            return ActionResult(snapshot, lines: StatusReportText.lines(report: report, items: snapshot.items))
        }
    }

    /// `shisa list`
    public func list(timeout: TimeInterval? = nil) throws -> ActionResult<ListSnapshot> {
        try withConnection { client in
            let catalog = try client.catalog(timeout: timeout)
            let missing = FolderText.missing(catalog.folders, paths: paths)
            return ActionResult(
                ListSnapshot(catalog: catalog, missingFolders: missing),
                lines: ListText.lines(items: catalog.items, folders: catalog.folders, groups: catalog.groups, missing: missing))
        }
    }

    /// `shisa lock`
    public func lock() throws -> ActionResult<Void> {
        try withConnection { client in
            guard case .ok = try client.call(.lock) else { throw Self.unexpected("lock") }
            return ActionResult((), lines: ["All approvals ended."])
        }
    }

    public func reload(timeout: TimeInterval? = nil) throws -> ActionResult<Void> {
        try withConnection { client in
            guard case .ok = try client.call(.reload, timeout: timeout) else { throw Self.unexpected("reload") }
            return ActionResult((), lines: ["Settings and file list reloaded."])
        }
    }
}

// MARK: Files and folders

public struct ProtectedFile: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case new
        /// The plain file replaced the link of a protected file, and is now its new content.
        case reimported
        /// The path belonged to a deleted file, which is active again with the plain file as its new content.
        case undeleted
    }

    public var entry: FileEntry
    public var kind: Kind
}

public enum Protected: Equatable, Sendable {
    case file(ProtectedFile)
    case folder(FolderReport)
}

public struct UnprotectReport: Equatable, Sendable {
    public var stoppedFolders: [VaultFolder]
    public var entries: [FileEntry]
}

extension VaultClient {
    /// `shisa protect PATH`: a file, or a folder to protect and watch.
    public func protect(_ url: URL, groups: [String] = []) throws -> ActionResult<Protected> {
        if FolderText.isFolder(url) {
            let result = try protectFolder(url, groups: groups)
            return ActionResult(.folder(result.value), lines: result.lines)
        }
        let result = try protectFile(url, groups: groups)
        return ActionResult(.file(result.value), lines: result.lines)
    }

    public func protectFile(_ url: URL, groups: [String] = []) throws -> ActionResult<ProtectedFile> {
        let tilde = paths.tildePath(url)
        let content = try PlainFile.read(
            url, display: tilde, linkAdvice: groups.isEmpty ? nil : "to put a protected file in a group, run `shisa groups add`")
        return try withConnection { client in
            let holders = try client.catalog().items.filter { item in item.entry.links.contains { $0.path == tilde } }
            let kind: ProtectedFile.Kind = holders.isEmpty ? .new
                : holders.contains { $0.entry.file.state == .active } ? .reimported : .undeleted
            guard case .entry(let entry) = try client.call(.protect(path: Self.text(url), groups: groups, content: content)) else {
                throw Self.unexpected("protect")
            }
            let file = ProtectedFile(entry: entry, kind: kind)
            return ActionResult(file, lines: FileText.protectLines(file, path: tilde, groups: groups))
        }
    }

    public func protectFolder(_ url: URL, groups: [String] = []) throws -> ActionResult<FolderReport> {
        try withConnection { client in
            guard case .folder(let report) = try client.call(.protectFolder(path: Self.text(url), groups: groups)) else {
                throw Self.unexpected("protect")
            }
            return ActionResult(report, lines: FolderText.protectLines(report))
        }
    }

    /// `shisa update PATH --from FILE`
    public func update(_ url: URL, from source: URL) throws -> ActionResult<FileEntry> {
        try update(url, content: try PlainFile.read(source, display: paths.tildePath(source)))
    }

    /// `shisa update PATH -`
    public func update(_ url: URL, content: Data) throws -> ActionResult<FileEntry> {
        guard content.count <= VaultStore.maxFileSize else {
            throw ClientError.usage(describeVaultError(VaultStoreError.tooLarge(paths.tildePath(url))))
        }
        return try withConnection { client in
            guard case .entry(let entry) = try client.call(.update(path: Self.text(url), content: content)) else {
                throw Self.unexpected("update")
            }
            return ActionResult(entry, lines: [
                "Updated \(paths.tildePath(url)) (\(Format.bytes(entry.file.size))). Any live approval of it has ended.",
            ])
        }
    }

    /// `shisa unprotect PATH -d FOLDER`. A path can also be a watched folder.
    public func unprotect(_ urls: [URL] = [], folders: [URL] = []) throws -> ActionResult<UnprotectReport> {
        try withConnection { client in
            let watched = try client.catalog().folders
            let selection = FileSelection(paths: urls.map(Self.text), folders: folders.map(Self.text))
            guard case .unprotected(let entries) = try client.call(.unprotect(selection: selection)) else {
                throw Self.unexpected("unprotect")
            }
            let stopped = FolderText.stopped(naming: (urls + folders).map(paths.tildePath), in: watched)
            return ActionResult(UnprotectReport(stoppedFolders: stopped, entries: entries),
                                lines: FolderText.unprotectLines(stopped: stopped, entries: entries))
        }
    }

    /// `shisa approve`. Without `seconds`, the approval lasts for the normal window.
    public func approve(_ selection: FileSelection, seconds: Int? = nil, endOnLock: Bool = true) throws -> ActionResult<[GrantInfo]> {
        try withConnection { client in
            guard case .granted(let grants) = try client.call(.approve(selection: selection, seconds: seconds, endOnLock: endOnLock)) else {
                throw Self.unexpected("approve")
            }
            let names = ListText.names(try client.catalog().items)
            return ActionResult(grants, lines: grants.map {
                "Approved \(names[$0.fileID] ?? $0.fileID) until \(Format.until($0.until))."
            })
        }
    }

    /// The files of `shisa approve PATH -g GROUP -d FOLDER` and `shisa run`.
    public static func selection(_ urls: [URL] = [], groups: [String] = [], folders: [URL] = [], all: Bool = false) -> FileSelection {
        FileSelection(paths: urls.map(text), groups: groups, folders: folders.map(text), all: all)
    }

    /// `shisa delete`
    public func delete(_ target: ItemRef) throws -> ActionResult<FileEntry> {
        try withConnection { client in
            guard case .entry(let entry) = try client.call(.delete(target)) else { throw Self.unexpected("delete") }
            return ActionResult(entry, lines: [
                "Marked file \(entry.file.id) (\(entry.displayPath)) deleted. Its encrypted copy stays until "
                    + "`shisa purge \(entry.file.id)`; `shisa undelete \(entry.file.id)` brings it back.",
            ])
        }
    }

    /// `shisa undelete`
    public func undelete(_ target: ItemRef) throws -> ActionResult<FileEntry> {
        try withConnection { client in
            guard case .entry(let entry) = try client.call(.undelete(target)) else { throw Self.unexpected("undelete") }
            return ActionResult(entry, lines: ["File \(entry.file.id) (\(entry.displayPath)) is active again."])
        }
    }
}

// MARK: Purge

extension VaultClient {
    /// The deleted files that `shisa purge` would remove: the named ones, or all. Show them with
    /// `PurgeText.fileLines`, ask the person, then give them to `purge`.
    public func purgeableFiles(ids: [String] = [], allDeleted: Bool = false) throws -> [FileEntry] {
        let entries = try withConnection { try $0.catalog().items.map(\.entry) }
        let deleted = entries.filter { $0.file.state == .deleted }
        for id in ids where !deleted.contains(where: { $0.file.id == id }) {
            guard entries.contains(where: { $0.file.id == id }) else { throw ClientError.notFound("file \(id) is not in the vault") }
            throw ClientError.conflict("file \(id) is not a deleted file; only deleted files can be purged")
        }
        return allDeleted ? deleted : deleted.filter { ids.contains($0.file.id) }
    }

    /// `shisa purge`: removes `entries` for good. With no entries it asks the daemon for nothing.
    public func purge(_ entries: [FileEntry]) throws -> ActionResult<[FileEntry]> {
        guard !entries.isEmpty else { return ActionResult([], lines: ["No deleted files to purge."]) }
        return try withConnection { client in
            guard case .purged(let purged) = try client.call(.purge(fileIDs: entries.map(\.file.id), allDeleted: false)) else {
                throw Self.unexpected("purge")
            }
            return ActionResult(purged, lines: purged.map { "Purged file \($0.file.id) (\($0.displayPath))." })
        }
    }

    /// The files whose old versions `shisa purge --versions` would remove: the named ones, or all that have some.
    /// Show them with `PurgeText.versionLines`, ask the person, then give them to `purgeVersions`.
    public func filesWithOldVersions(ids: [String] = []) throws -> [ListItem] {
        let items = try withConnection { try $0.catalog().items }
        for id in ids where !items.contains(where: { $0.entry.file.id == id }) {
            throw ClientError.notFound("file \(id) is not in the vault")
        }
        return items.filter { (ids.isEmpty || ids.contains($0.entry.file.id)) && !$0.versions.isEmpty }
    }

    /// `shisa purge --versions`: removes the old versions of `items` for good. With no items it asks the daemon for nothing.
    public func purgeVersions(_ items: [ListItem]) throws -> ActionResult<[VaultVersion]> {
        guard !items.isEmpty else { return ActionResult([], lines: ["No old versions to purge."]) }
        return try withConnection { client in
            guard case .purgedVersions(let removed) = try client.call(.purgeVersions(fileIDs: items.map(\.entry.file.id))) else {
                throw Self.unexpected("purge")
            }
            return ActionResult(removed, lines: items.map { item in
                let count = removed.count { $0.fileID == item.entry.file.id }
                return "Purged \(count) old version\(count == 1 ? "" : "s") of file \(item.entry.file.id) (\(item.entry.displayPath))."
            })
        }
    }
}

// MARK: Groups

extension VaultClient {
    /// `shisa groups list`
    public func groups() throws -> ActionResult<[GroupInfo]> {
        try withConnection { client in
            guard case .groups(let groups) = try client.call(.groupList) else { throw Self.unexpected("groups list") }
            return ActionResult(groups, lines: GroupText.listLines(groups))
        }
    }

    /// `shisa groups add`
    public func addToGroup(_ group: String, _ urls: [URL]) throws -> ActionResult<GroupReport> {
        try withConnection { client in
            guard case .group(let report) = try client.call(.groupAdd(group: group, paths: urls.map(Self.text))) else {
                throw Self.unexpected("groups add")
            }
            return ActionResult(report, lines: GroupChangeText.lines(
                report, verb: "Added", preposition: "to", nothing: "every file was already in the group"))
        }
    }

    /// `shisa groups remove`
    public func removeFromGroup(_ group: String, _ urls: [URL]) throws -> ActionResult<GroupReport> {
        try withConnection { client in
            guard case .group(let report) = try client.call(.groupRemove(group: group, paths: urls.map(Self.text))) else {
                throw Self.unexpected("groups remove")
            }
            return ActionResult(report, lines: GroupChangeText.lines(
                report, verb: "Removed", preposition: "from", nothing: "none of the files was in the group"))
        }
    }

    public func deleteGroup(_ group: String) throws -> ActionResult<Void> {
        try withConnection { client in
            guard case .ok = try client.call(.groupDelete(group: group)) else { throw Self.unexpected("groups delete") }
            return ActionResult((), lines: ["Deleted the group \(GroupName.display(group))."])
        }
    }

    /// `shisa groups set --unlock-together` and `--no-unlock-together`
    public func setGroup(_ group: String, unlockTogether: Bool) throws -> ActionResult<GroupReport> {
        try withConnection { client in
            guard case .group(let report) = try client.call(.groupSet(group: group, unlockTogether: unlockTogether)) else {
                throw Self.unexpected("groups set")
            }
            return ActionResult(report, lines: [GroupChangeText.markLine(report.group)])
        }
    }
}

// MARK: Setup

/// The answer to `shisa init`. The recovery key is shown once and is stored nowhere, so it is not in the result lines.
public struct NewVault: Equatable, Sendable {
    public var recoveryKey: String

    public init(recoveryKey: String) {
        self.recoveryKey = recoveryKey
    }
}

extension VaultClient {
    /// `shisa init`. With `replaceKeys`, it first deletes the keys of an earlier vault; ask the person before, with
    /// `InitText.replaceKeysWarning`.
    public func initialize(replaceKeys: Bool = false) throws -> ActionResult<NewVault> {
        try withConnection { client in
            guard case .initialized(let recoveryKey) = try client.call(.initialize(replaceKeys: replaceKeys)) else {
                throw Self.unexpected("init")
            }
            return ActionResult(NewVault(recoveryKey: recoveryKey), lines: InitText.nextSteps)
        }
    }

    /// `shisa doctor`
    public func doctor(platform: (any PlatformChecks)? = nil) -> DoctorReport {
        DoctorReport(checks: Doctor.runChecks(paths: paths, environment: DoctorEnvironment(connect: connector), platform: platform))
    }

    /// `shisa doctor --wait`: waits until the daemon answers and the vault is mounted. `progress` gets a line at the
    /// start, each 10 seconds and at the end.
    @discardableResult
    public func waitForVault(seconds: Int, progress: (String) -> Void) -> Bool {
        var wait = VaultWait.current(paths: paths, connect: connector)
        wait.seconds = seconds
        guard wait.wait(progress: progress) else { return false }
        progress("The daemon answers and the vault is mounted at \(paths.tildePath(paths.mountPoint)).")
        return true
    }

    /// The part of `shisa uninstall` that needs no administrator. `progress` gets a line for each step that was done.
    /// `UninstallText` has the administrator step and the note about the vault, which stays.
    public func uninstall(progress: @escaping (String) -> Void) throws {
        try Uninstaller(paths: paths, item: BackgroundItem.current(), mountedPaths: MountInfo.mountedPaths,
                        connect: connector, out: progress).run()
    }

    /// True when the app can be removed and no protected file needs it: there is no vault, or `uninstall` restored all
    /// files and the vault did not change after that.
    public func nothingNeedsTheApp() -> Bool {
        RestoredRecord.provesThatNothingIsProtected(paths)
    }
}
