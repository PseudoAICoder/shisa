import Foundation
import ShisaClient
import ShisaCore

/// One row of the Files part: a protected file, a watched folder or a deleted file (Mac app spec 5.8).
public struct FileRow: Equatable, Identifiable, Sendable {
    public enum Kind: Equatable, Sendable {
        case file(ListItem)
        case deleted(ListItem)
        case folder(VaultFolder, isMissing: Bool, skipped: [FolderSkip])
    }

    public var kind: Kind
    /// The watched folder that this file is in.
    public var watchedFolder: String?
    /// The files of a watched folder.
    public var children: [FileRow] = []
    public var state: String
    /// Programs can read the file now.
    public var isOpen = false

    public var id: String {
        switch kind {
        case .file(let item), .deleted(let item): "file:\(item.entry.file.id)"
        case .folder(let folder, _, _): "folder:\(folder.id)"
        }
    }

    public var name: String {
        switch kind {
        case .file(let item), .deleted(let item): item.entry.displayPath
        case .folder(let folder, _, _): folder.path
        }
    }

    /// The path that the commands use, or nil for a file with no link.
    public var path: String? {
        switch kind {
        case .file(let item), .deleted(let item): item.entry.links.first?.path
        case .folder(let folder, _, _): folder.path
        }
    }

    public var groups: [String] {
        switch kind {
        case .file(let item), .deleted(let item): item.entry.file.groups
        case .folder(let folder, _, _): folder.groups
        }
    }

    var groupNames: String { groups.joined(separator: ", ") }

    var oldVersionCount: Int {
        switch kind {
        case .file(let item), .deleted(let item): item.versions.count
        case .folder: 0
        }
    }

    public var symbol: String {
        switch kind {
        case .file: isOpen ? "lock.open" : "lock"
        case .deleted: "trash"
        case .folder(_, let isMissing, _): isMissing ? "questionmark.folder" : "folder"
        }
    }
}

public enum FileList {
    /// The watched folders with their files, then the other files, then the deleted files when `showsDeleted`.
    public static func rows(_ state: AppState, showsDeleted: Bool = false, search: String = "") -> [FileRow] {
        let watched = Set(state.folders.map(\.path))
        var inFolder: [String: [FileRow]] = [:]
        var others: [FileRow] = []
        for item in state.items where item.entry.file.state == .active {
            let folder = item.entry.links.lazy.map { FolderRules.parent(of: $0.path) }.first(where: watched.contains)
            let row = FileRow(kind: .file(item), watchedFolder: folder, state: text(item, now: state.now), isOpen: item.isOpen(at: state.now))
            if let folder { inFolder[folder, default: []].append(row) } else { others.append(row) }
        }
        let skips = Dictionary(grouping: state.report?.skippedFiles ?? []) { FolderRules.parent(of: $0.path) }
        let folders = state.folders.map { folder in
            let isMissing = state.missingFolders.contains(folder.path), skipped = skips[folder.path] ?? []
            return FileRow(kind: .folder(folder, isMissing: isMissing, skipped: skipped), children: sorted(inFolder[folder.path] ?? []),
                           state: isMissing ? "Missing on the disk" : skipped.isEmpty ? "Watched" : "Watched, \(GroupText.fileCount(skipped.count)) not protected")
        }
        let deleted = !showsDeleted ? [] : state.items.filter { $0.entry.file.state == .deleted }.map { FileRow(kind: .deleted($0), state: text($0, now: state.now)) }
        return matching(sorted(folders) + sorted(others) + sorted(deleted), search)
    }

    private static func sorted(_ rows: [FileRow]) -> [FileRow] {
        rows.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func matching(_ rows: [FileRow], _ search: String) -> [FileRow] {
        let words = search.trimmingCharacters(in: .whitespaces)
        guard !words.isEmpty else { return rows }
        func matches(_ row: FileRow) -> Bool { ([row.name] + row.groups).contains { $0.localizedCaseInsensitiveContains(words) } }
        return rows.compactMap { row in
            if matches(row) { return row }
            var row = row
            row.children = row.children.filter(matches)
            return row.children.isEmpty ? nil : row
        }
    }

    private static func text(_ item: ListItem, now: Date) -> String {
        if item.entry.file.state == .deleted { return "Deleted" }
        return item.openUntil(at: now).map { "Open until \(ClockText.time($0))" } ?? "Locked"
    }
}

extension ListItem {
    func openUntil(at now: Date) -> Date? { readableUntil.flatMap { $0 > now ? $0 : nil } }
    func isOpen(at now: Date) -> Bool { openUntil(at: now) != nil }
}

/// One item of the menu of a row.
public struct RowMenuItem: Equatable, Identifiable, Sendable {
    public var action: AppAction
    public var title: String
    /// Why the item is off, or nil when it works.
    public var reason: String?
    /// The folder of the item, when it acts on the folder of the row's file.
    public var folder: String?

    public var id: String { action.rawValue }
    public var isEnabled: Bool { reason == nil }

    public init(_ action: AppAction, _ title: String, reason: String? = nil, folder: String? = nil) {
        self.action = action
        self.title = title
        self.reason = reason
        self.folder = folder
    }
}

/// The menu of a row: each item is one CLI command, or a function of macOS.
public enum RowMenu {
    static let noPath = "This file has no link, so no path names it"
    static let noLink = "This file has no link, so Shisa does not know where to put it back"
    static let noGroup = "This file is in no group"

    /// The items in sections.
    public static func sections(_ row: FileRow) -> [[RowMenuItem]] {
        let tools = [
            RowMenuItem(.revealInFinder, "Reveal in Finder", reason: row.path == nil ? noPath : nil),
            RowMenuItem(.copyCLICommand, "Copy CLI Command", reason: commands(row).isEmpty ? noPath : nil),
        ]
        switch row.kind {
        case .file(let item):
            let path = row.path == nil ? noPath : nil
            var protection = [RowMenuItem(.unprotectFile, "Remove Protection", reason: path ?? row.watchedFolder.map(watched))]
            if let folder = row.watchedFolder {
                protection.append(RowMenuItem(.unprotectFolder, "Remove Protection of \(folder)", folder: folder))
            }
            return [
                [RowMenuItem(.approveFile, "Approve for…", reason: path), RowMenuItem(.replaceContent, "Replace Content…", reason: path)],
                [RowMenuItem(.addToGroup, "Add to Group…", reason: path),
                 RowMenuItem(.removeFromGroup, "Remove from Group…", reason: path ?? (item.entry.file.groups.isEmpty ? noGroup : nil))],
                protection + [RowMenuItem(.deleteFile, "Delete")] + versionActions(item),
                tools,
            ]
        case .deleted(let item):
            return [
                [RowMenuItem(.restoreFile, "Restore", reason: item.entry.links.isEmpty ? noLink : nil)],
                [RowMenuItem(.purgeFile, "Remove for Good…")] + versionActions(item),
                [tools[1]],
            ]
        case .folder:
            return [[RowMenuItem(.unprotectFolder, "Remove Protection", folder: row.path)], tools]
        }
    }

    private static func versionActions(_ item: ListItem) -> [RowMenuItem] {
        item.versions.isEmpty ? [] : [RowMenuItem(.purgeOldVersions, "Remove Old Versions…")]
    }

    static func watched(_ folder: String) -> String {
        "Shisa watches \(folder) and would protect the file again"
    }

    /// The exact commands for the row. A command that needs a value which only a dialog gives is left out.
    public static func commands(_ row: FileRow, time: String = ApproveTime.standard.command, layout: InstallLayout = InstallLayout()) -> [String] {
        func line(_ action: AppAction, _ values: [CLICommand.Place: [String]]) -> String? { action.command?.line(values, layout: layout) }
        let path = row.path.map { [$0] } ?? []
        func versions(_ item: ListItem) -> String? {
            item.versions.isEmpty ? nil : line(.purgeOldVersions, [.id: [item.entry.file.id]])
        }
        let lines: [String?] = switch row.kind {
        case .file(let item):
            [line(.approveFile, [.path: path, .time: [time]])]
                + item.entry.file.groups.map { line(.removeFromGroup, [.group: [$0], .path: path]) }
                + [row.watchedFolder == nil ? line(.unprotectFile, [.path: path]) : nil, line(.deleteFile, [.id: [item.entry.file.id]]), versions(item)]
        case .deleted(let item):
            [item.entry.links.isEmpty ? nil : line(.restoreFile, [.id: [item.entry.file.id]]), line(.purgeFile, [.id: [item.entry.file.id]]), versions(item)]
        case .folder: [line(.unprotectFolder, [.folder: path])]
        }
        return lines.compactMap { $0 }
    }
}

/// How long an approval lasts, as `shisa approve --for` takes it.
public struct ApproveTime: Equatable, Hashable, Identifiable, Sendable {
    public var command: String
    public var title: String
    public var id: String { command }

    public static let standard = ApproveTime(command: "10m", title: "10 minutes")
    public static let choices = [
        ApproveTime(command: "5m", title: "5 minutes"), standard, ApproveTime(command: "30m", title: "30 minutes"), ApproveTime(command: "1h", title: "1 hour"),
        ApproveTime(command: "4h", title: "4 hours"), ApproveTime(command: "8h", title: "8 hours"),
    ]
}
