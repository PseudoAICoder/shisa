import Foundation
import ShisaCore

extension ControlHandler {
    func unprotect(_ selection: FileSelection, peer: any ControlPeer) throws -> ControlResponse {
        let epoch = grants.approvalEpoch
        let catalog = volume.catalog
        var selection = selection
        let namedFolders = selection.paths.filter { catalog.folder(path: folderPath($0)) != nil }
        selection.paths.removeAll { namedFolders.contains($0) }
        selection.folders += namedFolders
        let stopping = selection.all ? catalog.folders : selection.folders.compactMap { catalog.folder(path: folderPath($0)) }
        let missing = Set(stopping.filter { !FolderRules.isFolder(paths.expand($0.path)) }.map(\.path))
        selection.folders.removeAll { missing.contains(folderPath($0)) }
        let targets = try select(selection, requireFolderFiles: false)
        guard !targets.isEmpty else {
            guard !stopping.isEmpty else { throw ControlFailure(.notFound, "no protected files match") }
            mutation.lock()
            defer { mutation.unlock() }
            try unwatch(stopping)
            return .unprotected([])
        }
        let stoppingPaths = Set(stopping.map(\.path))
        for target in targets {
            try checkUnprotectable(target)
            if let folder = catalog.watchedFolder(holding: target.path), !stoppingPaths.contains(folder.path) {
                throw ControlFailure(.usage, "\(target.path) is in the watched folder \(folder.path); run "
                    + (ShellText.pathWord(folder.path).map { "`shisa unprotect --dir \($0)`" } ?? "`shisa unprotect` with the folder path") + " "
                    + "to stop watching and unprotect all its files, or move the file out of the folder first")
            }
        }
        let session = try requireApproval(targets, reason: .unprotect, seconds: 1, source: "unprotect",
                                          foldersToUnwatch: stopping.isEmpty ? nil : stopping.map(\.path), peer: peer)
        mutation.lock()
        defer { mutation.unlock() }
        try checkAccess(epoch, fileIDs: targets.map(\.file.id), endOnLock: true, peer: peer)
        try unwatch(stopping)
        var unprotected: [FileEntry] = []
        do {
            for target in targets {
                guard let link = target.link else { continue }
                unprotected.append(try unprotect(target, link: link, session: session) {
                    try self.checkAccess(epoch, fileIDs: [], endOnLock: true, peer: peer)
                })
            }
        } catch {
            throw stillProtected(after: error, in: stopping)
        }
        return .unprotected(unprotected)
    }

    private func unprotect(_ target: Target, link: VaultLink, session: any UnlockSession, checkAccess: () throws -> Void) throws -> FileEntry {
        try checkAccess()
        let plaintext = try session.decrypt(loadDocument(target.file.id), expectedID: target.file.id, checkAccess: checkAccess)
        try grants.withPlaintextExport {
            try PlaintextPublisher.publish(plaintext, at: paths.expand(target.path), checkAccess: checkAccess)
        }
        grants.end(target.file.id, reason: .unprotected).forEach(recordEnd)
        let file = try store.database.markDeleted(fileID: target.file.id, removingLink: link.id)
        try refreshCatalog()
        audit.record(.unprotect, file: target.path, ["id": .string(target.file.id)])
        var plainLink = link
        plainLink.path = target.path
        return FileEntry(file: file, links: [plainLink])
    }

    private func stillProtected(after error: any Error, in stopped: [VaultFolder]) -> ControlFailure {
        let failure = controlFailure(error)
        guard !stopped.isEmpty, let remaining = try? select(FileSelection(folders: stopped.map(\.path)), requireFolderFiles: false),
              !remaining.isEmpty
        else { return failure }
        let folders = stopped.map(\.path).joined(separator: ", ")
        let finish = stopped.map { ShellText.pathWord($0.path).map { "`shisa unprotect -d \($0)`" } ?? "`shisa unprotect -d` with \($0.path)" }
            .joined(separator: " and ")
        return ControlFailure(failure.code, "\(failure.message). Shisa stopped watching \(folders), but these files are still protected: "
            + remaining.map(\.path).joined(separator: ", ") + ". Fix the cause, then run \(finish) to unprotect them", check: failure.check)
    }

    private func unwatch(_ folders: [VaultFolder]) throws {
        guard !folders.isEmpty else { return }
        defer { foldersChanged() }
        for folder in folders {
            try store.removeFolder(path: folder.path)
            try refreshCatalog()
            audit.record(.folderUnwatch, file: folder.path)
        }
        let watched = Set(volume.catalog.folders.map(\.path))
        intakeState.withLock { $0.retainFolders(watched) }
    }

    private func checkUnprotectable(_ target: Target) throws {
        guard let link = target.link else {
            throw VaultStoreError.noLink(target.file.id)
        }
        switch LinkLocator(paths: paths).locate(link, name: target.file.name) {
        case .folderMissing, .volumeMissing:
            throw VaultStoreError.folderMissing(target.path)
        case .replaced:
            let protect = ShellText.pathWord(target.path).map { "run `shisa protect \($0)` to re-import it, or " } ?? ""
            throw ControlFailure(.failure, "\(target.path) holds a plain file; \(protect)move it away")
        case .wrongTarget:
            throw ControlFailure(.failure, "\(target.path) is a link that does not point into the vault; move it away first")
        case .removed, .trashed, .inPlace, .moved:
            break
        }
    }
}
