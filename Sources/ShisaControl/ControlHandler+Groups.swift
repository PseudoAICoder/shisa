import Foundation
import ShisaCore

extension ControlHandler {
    /// A file that a request unlocks, with the path of the file whose marked group brings it in when it is a companion.
    struct Unlocking {
        let target: Target
        let with: String?

        func fields(_ base: [String: JSONValue]) -> [String: JSONValue] {
            guard let with else { return base }
            return base.merging(["with": .string(with)]) { $1 }
        }

        static func all(_ targets: [Target], _ expansion: Expansion) -> [Unlocking] {
            targets.map { Unlocking(target: $0, with: nil) } + expansion.members
        }
    }

    /// The companions that unlock with a selection, and the marked groups that bring them in.
    struct Expansion {
        var members: [Unlocking]
        var groups: [String]

        static let none = Expansion(members: [], groups: [])

        var companions: Companions {
            Companions(files: members.map(\.target.reference), groups: groups)
        }
    }

    struct Joining: Hashable {
        let fileID: String
        let group: String
    }

    func expand(_ targets: [Target]) -> Expansion {
        let catalog = volume.catalog
        let set = catalog.companions(of: targets.map(\.file.id))
        let named = Dictionary(targets.map { ($0.file.id, $0.path) }) { first, _ in first }
        return Expansion(members: set.members.map { member in
            Unlocking(target: target(member.file, link: catalog.links(of: member.file.id).first), with: named[member.with] ?? member.with)
        }, groups: set.groups)
    }

    func validGroups(_ groups: [String]) throws -> [String] {
        try groups.forEach(GroupName.validate)
        return GroupName.normalized(groups)
    }

    func alreadyProtected(_ tilde: String) -> String {
        "\(tilde) is already protected; to put it in a group, run `shisa groups add GROUP \(ShellText.pathWord(tilde) ?? "PATH")`"
    }

    func changedDuringPrompt(_ groups: [String]) -> ControlFailure {
        let names = GroupName.normalized(groups).map(GroupName.display)
        let subject = names.count == 1 ? "the group \(names[0])" : "the groups \(names.joined(separator: ", "))"
        return ControlFailure(.failure, "\(subject) changed during the prompt; nothing was changed. Try again")
    }

    /// The IDs of the active files in any of `groups`.
    func otherFiles(in groups: [String]) -> Set<String> {
        let catalog = volume.catalog
        return Set(groups.flatMap { catalog.activeMembers(of: $0).map(\.id) })
    }

    func addFiles(_ paths: [String], toGroup group: String, peer: any ControlPeer) throws -> ControlResponse {
        try GroupName.validate(group)
        let asked = try members(paths).filter { !$0.file.groups.contains(group) }
        if !asked.isEmpty {
            try requireApproval(asked, reason: .addToGroup(group: group), seconds: 0, source: "group", context: ["group": .string(group)], peer: peer)
        }
        mutation.lock()
        defer { mutation.unlock() }
        let targets = try members(paths)
        guard Self.ids(targets.filter { !$0.file.groups.contains(group) }).isSubset(of: Self.ids(asked)) else {
            throw changedDuringPrompt([group])
        }
        let added = Set(try store.database.addFiles(targets.map(\.file.id), toGroup: group))
        try refreshCatalog()
        let changed = targets.filter { added.contains($0.file.id) }
        for target in changed {
            audit.record(.groupAdd, file: target.path, ["group": .string(group), "id": .string(target.file.id)])
        }
        return .group(GroupReport(group: GroupInfo(group, in: volume.catalog), changed: changed.map(\.path)))
    }

    func removeFiles(_ paths: [String], fromGroup group: String, peer: any ControlPeer) throws -> ControlResponse {
        try GroupName.validate(group)
        let asked = try members(paths).filter { $0.file.groups.contains(group) }
        if !asked.isEmpty {
            try requireApproval(asked, reason: .removeFromGroup(group: group), seconds: 0, source: "group", context: ["group": .string(group)],
                                peer: peer)
        }
        mutation.lock()
        defer { mutation.unlock() }
        let targets = try members(paths)
        guard Self.ids(targets.filter { $0.file.groups.contains(group) }).isSubset(of: Self.ids(asked)) else {
            throw changedDuringPrompt([group])
        }
        let removed = Set(try store.database.removeFiles(targets.map(\.file.id), fromGroup: group))
        try refreshCatalog()
        let changed = targets.filter { removed.contains($0.file.id) }
        for target in changed {
            audit.record(.groupRemove, file: target.path, ["group": .string(group), "id": .string(target.file.id)])
        }
        return .group(GroupReport(group: GroupInfo(group, in: volume.catalog), changed: changed.map(\.path)))
    }

    func deleteGroup(_ group: String, peer: any ControlPeer) throws -> ControlResponse {
        try GroupName.validate(group)
        let before = volume.catalog
        guard before.groupNames.contains(group) else { return .ok }
        let targets = before.activeMembers(of: group).map { target($0, link: before.links(of: $0.id).first) }
        let deletedFiles = before.members(of: group).filter { $0.state == .deleted }
            .map { target($0, link: before.links(of: $0.id).first).path }
        let folders = before.folders.filter { $0.groups.contains(group) }
        let reason = Reason.deleteGroup(group: group, deletedFiles: deletedFiles.isEmpty ? nil : deletedFiles,
                                        folders: folders.isEmpty ? nil : folders.map(\.path))
        try requireApproval(targets, reason: reason, seconds: 0, source: "group",
                            context: ["group": .string(group)], peer: peer)
        mutation.lock()
        defer { mutation.unlock() }
        let current = volume.catalog
        guard before.members(of: group) == current.members(of: group),
              before.group(named: group) == current.group(named: group),
              folders == current.folders.filter({ $0.groups.contains(group) })
        else { throw changedDuringPrompt([group]) }
        try store.database.deleteGroup(group)
        try refreshCatalog()
        audit.record(.groupDelete, ["group": .string(group)])
        return .ok
    }

    func setUnlockTogether(_ unlockTogether: Bool, group: String, peer: any ControlPeer) throws -> ControlResponse {
        try GroupName.validate(group)
        let asked = volume.catalog.isMarked(group) == unlockTogether ? nil : activeTargets(of: group)
        if let asked {
            try requireApproval(asked, reason: unlockTogether ? .markGroup(group: group) : .unmarkGroup(group: group), seconds: 0,
                                source: "group", context: ["group": .string(group)], peer: peer)
        }
        mutation.lock()
        defer { mutation.unlock() }
        let changes = volume.catalog.isMarked(group) != unlockTogether
        if changes {
            guard let asked, Self.ids(activeTargets(of: group)).isSubset(of: Self.ids(asked)) else { throw changedDuringPrompt([group]) }
        }
        try store.database.setUnlockTogether(unlockTogether, group: group)
        try refreshCatalog()
        if changes {
            audit.record(.groupSet, ["group": .string(group), "unlock_together": .bool(unlockTogether)])
        }
        return .group(GroupReport(group: GroupInfo(group, in: volume.catalog)))
    }

    private func activeTargets(of group: String) -> [Target] {
        let catalog = volume.catalog
        return catalog.activeMembers(of: group).map { target($0, link: catalog.links(of: $0.id).first) }
    }

    private static func ids(_ targets: [Target]) -> Set<String> {
        Set(targets.map(\.file.id))
    }

    private func members(_ paths: [String]) throws -> [Target] {
        guard !paths.isEmpty else { throw ControlFailure(.usage, "name at least one protected file") }
        return try select(FileSelection(paths: paths), requireFolderFiles: true)
    }

    /// The active files directly in `folder`, each with the groups of `groups` that it is not in yet.
    func joining(_ groups: [String], filesIn folder: String) -> [(target: Target, groups: [String])] {
        guard !groups.isEmpty, let inFolder = try? select(FileSelection(folders: [folder]), requireFolderFiles: false) else { return [] }
        return inFolder.compactMap { target in
            let missing = groups.filter { !target.file.groups.contains($0) }
            return missing.isEmpty ? nil : (target, missing)
        }
    }

    /// Asks for Touch ID before `folder` is watched: the files at `plainPaths` are protected, and `groups` go to them and
    /// to the protected files in it. Returns the group joins that the person approved.
    func approveWatching(_ folder: String, groups: [String], plainPaths: [String], peer: any ControlPeer) throws -> Set<Joining> {
        let asked = joining(groups, filesIn: folder)
        let reason = Reason.watch(folder: folder, groups: groups, plainFiles: plainPaths.count, plainPaths: plainPaths)
        try requireApproval(asked.map(\.target), reason: reason, seconds: 0,
                            source: "folder", subject: folder,
                            context: groups.isEmpty ? [:] : ["groups": .array(groups.map(JSONValue.string))], peer: peer)
        return Self.keys(asked)
    }

    static func keys(_ joining: [(target: Target, groups: [String])]) -> Set<Joining> {
        Set(joining.flatMap { item in item.groups.map { Joining(fileID: item.target.file.id, group: $0) } })
    }

    /// Gives the groups of `folder` to the active files directly in it.
    func giveGroups(of folder: VaultFolder) throws {
        guard !folder.groups.isEmpty else { return }
        let targets = try select(FileSelection(folders: [folder.path]), requireFolderFiles: false)
        guard !targets.isEmpty else { return }
        for group in folder.groups {
            let added = Set(try store.database.addFiles(targets.map(\.file.id), toGroup: group))
            for target in targets where added.contains(target.file.id) {
                audit.record(.groupAdd, file: target.path, ["group": .string(group), "id": .string(target.file.id), "folder": .string(folder.path)])
            }
        }
        try refreshCatalog()
    }
}
