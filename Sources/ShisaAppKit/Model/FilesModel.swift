import Foundation
import Observation
import ShisaClient
import ShisaCore

/// The sheet or the question that is open over the Files or the Groups part.
public enum FilesDialog: Equatable, Identifiable, Sendable {
    public enum Target: Equatable, Sendable {
        case file(path: String)
        case group(String)

        public var name: String {
            switch self {
            case .file(let path): path
            case .group(let name): "the group \(GroupName.display(name))"
            }
        }
    }

    case protect(path: String, isFolder: Bool)
    case approve(Target)
    case editGroups([FileRow])
    /// Puts files in a group: a new one when the name is nil.
    case fillGroup(String?)

    public var id: String { String(describing: self) }
}

/// What the app asks before it removes something for good, as the CLI does.
public enum PurgeQuestion: Equatable, Sendable {
    case files([FileEntry])
    case versions([ListItem])

    public var isEmpty: Bool {
        switch self {
        case .files(let entries): entries.isEmpty
        case .versions(let items): items.isEmpty
        }
    }

    public var title: String {
        switch self {
        case .files: "Remove for good?"
        case .versions: "Remove the old versions for good?"
        }
    }

    public var lines: [String] {
        switch self {
        case .files(let entries): PurgeText.fileLines(entries)
        case .versions(let items): PurgeText.versionLines(items)
        }
    }
}

/// The actions of the Files and the Groups part (Mac app spec 5.8). Each one sends the request of its CLI command, and the
/// daemon asks for Touch ID where it does for the CLI.
@MainActor
@Observable
public final class FilesModel {
    public var showsDeleted = false
    public var search = ""
    public var dialog: FilesDialog?
    public var question: PurgeQuestion?

    @ObservationIgnored private let model: AppModel
    @ObservationIgnored private let actions: ActionRunner
    @ObservationIgnored private let platform: any AppPlatform

    public init(model: AppModel, actions: ActionRunner, platform: any AppPlatform) {
        self.model = model
        self.actions = actions
        self.platform = platform
    }

    private var client: VaultClient { model.client }
    public var rows: [FileRow] { FileList.rows(model.state, showsDeleted: showsDeleted, search: search) }

    // MARK: The menu of a row

    public func choose(_ item: RowMenuItem, _ row: FileRow) async {
        guard item.isEnabled else { return }
        switch (item.action, row.kind) {
        case (.editGroups, _): editGroups([row])
        case (.unprotectFolder, _):
            if let folder = item.folder { await unprotectFolder(folder) }
        case (.purgeFile, .deleted(let file)): await askToPurge(file.entry.file.id)
        case (.purgeOldVersions, .file(let file)), (.purgeOldVersions, .deleted(let file)):
            await askToPurgeVersions(file.entry.file.id)
        case (.restoreFile, .deleted(let file)): await run(.restoreFile, "Restore") { try $0.undelete(.id(file.entry.file.id)).lines }
        case (.deleteFile, .file(let file)): await run(.deleteFile, "Delete") { try $0.delete(.id(file.entry.file.id)).lines }
        case (_, _):
            if let path = row.path { await choose(item.action, path) }
        }
    }

    private func choose(_ action: AppAction, _ path: String) async {
        switch action {
        case .approveFile: dialog = .approve(.file(path: path))
        case .replaceContent: await replaceContent(path)
        case .unprotectFile: await run(.unprotectFile, "Remove Protection") { try $0.unprotect([$0.url(path)]).lines }
        case .revealInFinder: platform.reveal(client.url(path))
        default: break
        }
    }

    private func unprotectFolder(_ path: String) async {
        await run(.unprotectFolder, "Remove Protection of \(path)") { try $0.unprotect([], folders: [$0.url(path)]).lines }
    }

    private func replaceContent(_ path: String) async {
        guard let source = await platform.chooseFile(title: "Choose the file with the new content of \(path)", button: "Replace Content", folders: false) else { return }
        await run(.replaceContent, "Replace Content") { try $0.update($0.url(path), from: source).lines }
    }

    // MARK: Protect

    public func protectFile() async {
        guard let url = await platform.chooseFile(title: "Choose a file to protect", button: "Choose", folders: false) else { return }
        dialog = .protect(path: client.paths.tildePath(url), isFolder: false)
    }

    public func protectFolder() async {
        guard let url = await platform.chooseFile(title: "Choose a folder to protect and watch", button: "Choose", folders: true) else { return }
        dialog = .protect(path: client.paths.tildePath(url), isFolder: true)
    }

    public func protect(path: String, isFolder: Bool, group: String) async {
        dialog = nil
        let groups = group.isEmpty ? [] : [group]
        if isFolder {
            await run(.protectFolder, "Protect \(path)") { try $0.protectFolder($0.url(path), groups: groups).lines }
        } else {
            await run(.protectFile, "Protect \(path)") { try $0.protectFile($0.url(path), groups: groups).lines }
        }
    }

    // MARK: Approve

    public func approve(_ target: FilesDialog.Target, time: String) async {
        dialog = nil
        switch target {
        case .file(let path):
            await run(.approveFile, "Approve \(path)") { try $0.approve(VaultClient.selection([$0.url(path)]), seconds: DurationParser.seconds(time)).lines }
        case .group(let name):
            await run(.approveGroup, "Approve the group \(GroupName.display(name))") { try $0.approve(VaultClient.selection(groups: [name]), seconds: DurationParser.seconds(time)).lines }
        }
    }

    /// Why `text` is not a time, in the words of the CLI, or nil when it is one.
    public static func timeError(_ text: String) -> String? {
        do {
            _ = try DurationParser.seconds(text)
            return nil
        } catch {
            return ActionRunner.message(error)
        }
    }

    // MARK: Groups

    /// The protected files that `group` does not have yet.
    public func candidates(for group: String?) -> [String] {
        model.state.activeItems.filter { item in group.map { !item.entry.file.groups.contains($0) } ?? true }
            .compactMap { $0.entry.links.first?.path }.sorted()
    }

    /// The files of `group`.
    public func members(of group: String) -> [ListItem] {
        model.state.activeItems.filter { $0.entry.file.groups.contains(group) }.sorted { $0.entry.displayPath < $1.entry.displayPath }
    }

    struct GroupSection: Identifiable {
        let group: GroupInfo
        let members: [ListItem]

        var id: String { group.name }
    }

    func groupSections(matching search: String) -> [GroupSection] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.state.groups.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.compactMap { group in
            let members = members(of: group.name)
            let matches = query.isEmpty || group.name.localizedCaseInsensitiveContains(query) || members.contains { item in
                item.entry.links.contains { $0.path.localizedCaseInsensitiveContains(query) }
            }
            return matches ? GroupSection(group: group, members: members) : nil
        }
    }

    public func editGroups(_ rows: [FileRow]) {
        let eligible = rows.filter { row in
            guard case .file = row.kind else { return false }
            return row.path != nil
        }
        guard !eligible.isEmpty, eligible.count == rows.count else { return }
        dialog = .editGroups(eligible)
    }

    func saveGroups(_ draft: GroupMembershipDraft) async {
        guard !actions.isBusy else { return }
        dialog = nil
        let changes = draft.changes
        guard !changes.isEmpty else { return }
        await run(.editGroups, "Save Groups") { client in
            var lines: [String] = []
            for change in changes {
                do {
                    let urls = change.paths.map(client.url)
                    let result = switch change.kind {
                    case .add: try client.addToGroup(change.group, urls)
                    case .remove: try client.removeFromGroup(change.group, urls)
                    }
                    lines.append(contentsOf: result.lines)
                } catch {
                    let action = switch change.kind {
                    case .add: "add files to"
                    case .remove: "remove files from"
                    }
                    let group = GroupName.display(change.group)
                    throw GroupMembershipSaveError(lines: lines + ["Could not \(action) the group \(group).", ActionRunner.message(error)])
                }
            }
            return lines
        }
    }

    public func addToGroup(_ group: String, paths: [String]) async {
        dialog = nil
        guard GroupName.isValid(group), !paths.isEmpty else { return }
        await run(.addToGroup, "Add to the group \(GroupName.display(group))") { client in try client.addToGroup(group, paths.map(client.url)).lines }
    }

    public func removeFromGroup(_ group: String, path: String) async {
        dialog = nil
        await run(.removeFromGroup, "Remove from the group \(GroupName.display(group))") { try $0.removeFromGroup(group, [$0.url(path)]).lines }
    }

    public func deleteGroup(_ group: String) async {
        await run(.deleteGroup, "Delete the group \(GroupName.display(group))") { try $0.deleteGroup(group).lines }
    }

    public func setUnlockTogether(_ group: String, _ together: Bool) async {
        await run(together ? .unlockGroupTogether : .unlockGroupSeparately, "Change the group \(GroupName.display(group))") { try $0.setGroup(group, unlockTogether: together).lines }
    }

    /// Why `name` cannot name a group, or nil when it can.
    public static func groupError(_ name: String) -> String? {
        do {
            try GroupName.validate(name)
            return nil
        } catch {
            return String(describing: error)
        }
    }

    // MARK: Remove for good

    private func askToPurge(_ id: String) async {
        await ask(.purgeFile, "Remove for Good") { .files(try $0.purgeableFiles(ids: [id])) }
    }

    private func askToPurgeVersions(_ id: String) async {
        await ask(.purgeOldVersions, "Remove Old Versions") { .versions(try $0.filesWithOldVersions(ids: [id])) }
    }

    private func ask(_ action: AppAction, _ title: String, _ read: @escaping @Sendable (VaultClient) throws -> PurgeQuestion) async {
        let client = client
        do {
            question = try await OffMain.run { try read(client) }
        } catch {
            actions.outcome = ActionOutcome(action: action, title: title, lines: [ActionRunner.message(error)], failed: true)
        }
    }

    /// Removes exactly what the question showed.
    public func purge(_ question: PurgeQuestion) async {
        self.question = nil
        switch question {
        case .files(let entries): await run(.purgeFile, "Remove for Good") { try $0.purge(entries).lines }
        case .versions(let items): await run(.purgeOldVersions, "Remove Old Versions") { try $0.purgeVersions(items).lines }
        }
    }

    private func run(_ action: AppAction, _ title: String, _ work: @escaping @Sendable (VaultClient) throws -> [String]) async {
        let client = client
        await actions.run(action, title) { try work(client) }
    }
}

private struct GroupMembershipSaveError: LocalizedError {
    let lines: [String]

    var errorDescription: String? { lines.joined(separator: "\n") }
}
