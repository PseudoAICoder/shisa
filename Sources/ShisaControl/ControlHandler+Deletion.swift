import Foundation
import ShisaCore

extension ControlHandler {
    func delete(_ item: ItemRef, peer: any ControlPeer) throws -> ControlResponse {
        let catalog = volume.catalog
        let file: VaultFile
        let link: VaultLink?
        switch item {
        case .id(let id):
            if let found = catalog.file(id: id) {
                file = found
                link = catalog.links(of: id).first
            } else if let found = catalog.link(id: id), let owner = catalog.file(id: found.fileID) {
                file = owner
                link = found
            } else {
                throw VaultDatabaseError.fileNotFound(id)
            }
        case .path(let path):
            guard let found = linkAt(path, in: catalog), let owner = catalog.file(id: found.fileID), owner.state == .active else {
                throw VaultStoreError.notProtected(paths.tildePath(paths.expand(path)))
            }
            file = owner
            link = found
        }
        guard file.state == .active else { throw ControlFailure(.notFound, "file \(file.id) is already deleted") }
        try requireApproval([target(file, link: link)], reason: .delete, seconds: 0, source: "delete", peer: peer)
        mutation.lock()
        defer { mutation.unlock() }
        let entry = try store.delete(fileID: file.id)
        try refreshCatalog()
        grants.end(file.id, reason: .deleted).forEach(recordEnd)
        audit.record(.delete, file: entry.displayPath, ["id": .string(file.id)])
        return .entry(entry)
    }

    func undelete(_ item: ItemRef, peer: any ControlPeer) throws -> ControlResponse {
        let fileID = try undeleteID(item)
        let asked = deletedGroups(of: fileID)
        if let file = volume.catalog.file(id: fileID) {
            try requireApproval([target(file, link: volume.catalog.links(of: fileID).first)], reason: .undelete(groups: asked), seconds: 0,
                                source: "undelete", context: asked.isEmpty ? [:] : ["groups": .array(asked.map(JSONValue.string))], peer: peer)
        }
        mutation.lock()
        defer { mutation.unlock() }
        guard try undeleteID(item) == fileID, Set(deletedGroups(of: fileID)).isSubset(of: asked) else {
            throw ControlFailure(.failure, "the file changed during the prompt; nothing was changed. Try again")
        }
        let before = try store.entry(fileID: fileID)
        let wasInPlace = before.links.first.map { link in
            if case .inPlace = LinkLocator(paths: paths).locate(link, name: before.file.name) { true } else { false }
        } ?? false
        let entry = try store.undelete(fileID: fileID)
        try refreshCatalog()
        var fields: [String: JSONValue] = ["id": .string(fileID)]
        if before.file.state == .deleted && !wasInPlace { fields["relinked"] = .bool(true) }
        audit.record(.undelete, file: entry.displayPath, fields)
        linkMemory.withLock { $0.forget(entry.links.map(\.id)) }
        return .entry(entry)
    }

    private func undeleteID(_ item: ItemRef) throws -> String {
        switch item {
        case .id(let id):
            return id
        case .path(let path):
            let tilde = paths.tildePath(paths.expand(path))
            guard let file = volume.catalog.deletedFile(linkPath: tilde) else {
                throw ControlFailure(.notFound, "no deleted file has the path \(tilde)")
            }
            return file.id
        }
    }

    /// The groups that undeleting `fileID` brings it back into: its groups when it is deleted, none otherwise.
    private func deletedGroups(of fileID: String) -> [String] {
        guard let file = volume.catalog.file(id: fileID), file.state == .deleted else { return [] }
        return file.groups
    }

    func purgeVersions(fileIDs: [String], peer: any ControlPeer) throws -> ControlResponse {
        let targets = try versionTargets(fileIDs, in: volume.catalog)
        let chosen = targets.map(\.file.id)
        let approved = keptVersionIDs(of: chosen)
        try requireApproval(targets, reason: .purgeVersions, seconds: 0, source: "purge", peer: peer)
        mutation.lock()
        defer { mutation.unlock() }
        guard keptVersionIDs(of: chosen) == approved else {
            throw ControlFailure(.failure, "the old versions changed during the prompt; nothing was removed. Try again")
        }
        let removed = try store.database.purgeVersions(fileIDs: chosen)
        try refreshCatalog()
        for fileID in Set(removed.map(\.fileID)).sorted() {
            audit.record(.purge, file: volume.catalog.displayPath(fileID: fileID) ?? fileID,
                         ["id": .string(fileID), "versions": .number(Double(removed.count { $0.fileID == fileID }))])
        }
        return .purgedVersions(removed)
    }

    private func keptVersionIDs(of fileIDs: [String]) -> Set<String> {
        Set(fileIDs.flatMap { volume.catalog.versions(of: $0).map(\.id) })
    }

    private func versionTargets(_ fileIDs: [String], in catalog: VaultCatalog) throws -> [Target] {
        for id in fileIDs where catalog.file(id: id) == nil { throw VaultDatabaseError.fileNotFound(id) }
        let chosen = fileIDs.isEmpty ? Array(Set(catalog.versions.map(\.fileID))).sorted() : fileIDs.filter { !catalog.versions(of: $0).isEmpty }
        guard !chosen.isEmpty else { throw ControlFailure(.notFound, "no old versions to purge") }
        return chosen.compactMap { id in
            catalog.file(id: id).map { Target(file: $0, link: nil, path: catalog.displayPath(fileID: id) ?? $0.name) }
        }
    }

    func purge(fileIDs: [String], allDeleted: Bool, peer: any ControlPeer) throws -> ControlResponse {
        var chosen = fileIDs
        if allDeleted {
            chosen += volume.catalog.files.filter { $0.state == .deleted }.map(\.id).filter { !chosen.contains($0) }
        }
        guard !chosen.isEmpty else { throw ControlFailure(.notFound, "no deleted files to purge") }
        let targets = try deletedTargets(chosen, in: volume.catalog)
        try requireApproval(targets, reason: .purge, seconds: 0, source: "purge", peer: peer)
        mutation.lock()
        defer { mutation.unlock() }
        _ = try deletedTargets(chosen, in: volume.catalog)
        var purged: [FileEntry] = []
        for id in chosen {
            let entry = try store.purge(fileID: id)
            audit.record(.purge, file: entry.displayPath, ["id": .string(id)])
            purged.append(entry)
        }
        try refreshCatalog()
        return .purged(purged)
    }

    private func deletedTargets(_ fileIDs: [String], in catalog: VaultCatalog) throws -> [Target] {
        try fileIDs.map { id in
            guard let file = catalog.file(id: id) else { throw VaultDatabaseError.fileNotFound(id) }
            guard file.state == .deleted else { throw VaultStoreError.fileActive(id) }
            return Target(file: file, link: nil, path: catalog.displayPath(fileID: id) ?? file.name)
        }
    }
}
