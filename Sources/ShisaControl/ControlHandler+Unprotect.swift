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
        let exports = try targets.map { target in
            let plan = try prepareExport(target)
            if let folder = catalog.watchedFolder(holding: target.path), !stoppingPaths.contains(folder.path) {
                throw ControlFailure(.usage, "\(target.path) is in the watched folder \(folder.path); run "
                    + (ShellText.pathWord(folder.path).map { "`shisa unprotect --dir \($0)`" } ?? "`shisa unprotect` with the folder path") + " "
                    + "to stop watching and unprotect all its files, or move the file out of the folder first")
            }
            return plan
        }
        let session = try requireApproval(targets, reason: .unprotect, seconds: 1, source: "unprotect",
                                          foldersToUnwatch: stopping.isEmpty ? nil : stopping.map(\.path), peer: peer)
        mutation.lock()
        defer { mutation.unlock() }
        try checkAccess(epoch, fileIDs: targets.map(\.file.id), endOnLock: true, peer: peer)
        let current = volume.catalog
        for folder in stopping where current.folder(path: folder.path) != folder {
            throw VaultStoreError.fileChanged(folder.path)
        }
        for plan in exports {
            let target = plan.target
            guard current.file(id: target.file.id) == target.file, current.link(id: plan.link.id) == plan.link,
                  current.watchedFolder(holding: target.path) == catalog.watchedFolder(holding: target.path)
            else { throw VaultStoreError.fileChanged(target.path) }
            try plan.publisher.validate()
        }
        try checkAccess(epoch, fileIDs: targets.map(\.file.id), endOnLock: true, peer: peer)
        try unwatch(stopping)
        var unprotected: [FileEntry] = []
        do {
            for plan in exports {
                let fileEpoch = grants.approvalEpoch
                try checkAccess(epoch, fileIDs: [], endOnLock: true, peer: peer)
                unprotected.append(try unprotect(plan, session: session) {
                    try self.checkAccess(fileEpoch, fileIDs: [plan.target.file.id], endOnLock: true, peer: peer)
                })
            }
        } catch {
            throw stillProtected(after: error, in: stopping)
        }
        return .unprotected(unprotected)
    }

    private struct PublishedFailure: Error {
        let fileID: String
        let failure: ControlFailure
    }

    private func unprotect(_ plan: Export, session: any UnlockSession, checkAccess: () throws -> Void) throws -> FileEntry {
        let target = plan.target
        try checkAccess()
        try plan.publisher.validate()
        let plaintext = try session.decrypt(loadDocument(target.file.id), expectedID: target.file.id, checkAccess: checkAccess)
        var outcome = PlaintextPublisher.Outcome.complete
        do {
            try grants.withPlaintextExport {
                outcome = try plan.publisher.publish(plaintext, checkAccess: checkAccess)
            }
        } catch let saved as PlaintextPublisher.SavedItem {
            throw ControlFailure(.failure, "\(target.path) changed. Shisa saved the displaced item at \(saved.path)")
        }
        audit.record(.unprotect, file: target.path, ["id": .string(target.file.id)])
        let file: VaultFile
        do {
            file = try store.database.markDeleted(fileID: target.file.id, removingLink: plan.link.id)
        } catch {
            grants.end(target.file.id, reason: .unprotected).forEach(recordEnd)
            try? refreshCatalog()
            throw publishedFailure(target, error)
        }
        do {
            try refreshCatalog()
            switch outcome {
            case .complete: break
            case .syncFailed:
                throw ControlFailure(.failure, "Shisa could not sync the folder to disk")
            case .cleanupFailed(let path):
                throw ControlFailure(.failure, "Shisa could not remove the temporary folder at \(path)")
            }
        } catch {
            throw publishedFailure(target, error)
        }
        var plainLink = plan.link
        plainLink.path = target.path
        return FileEntry(file: file, links: [plainLink])
    }

    private func publishedFailure(_ target: Target, _ error: any Error) -> PublishedFailure {
        let failure = controlFailure(error)
        return PublishedFailure(fileID: target.file.id, failure: ControlFailure(.failure,
            "Shisa wrote a plain file at \(target.path). \(failure.message)", check: failure.check))
    }

    private func stillProtected(after error: any Error, in stopped: [VaultFolder]) -> ControlFailure {
        let published = error as? PublishedFailure
        let failure = published?.failure ?? controlFailure(error)
        guard !stopped.isEmpty, let remaining = try? select(FileSelection(folders: stopped.map(\.path)), requireFolderFiles: false)
            .filter({ $0.file.id != published?.fileID }), !remaining.isEmpty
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

    private struct Export {
        let target: Target
        let link: VaultLink
        let publisher: PlaintextPublisher
    }

    private func prepareExport(_ target: Target) throws -> Export {
        guard let link = target.link else {
            throw VaultStoreError.noLink(target.file.id)
        }
        let placement: LinkPlacement?
        switch LinkLocator(paths: paths).locate(link, name: target.file.name) {
        case .folderMissing, .volumeMissing:
            throw VaultStoreError.folderMissing(target.path)
        case .replaced:
            let protect = ShellText.pathWord(target.path).map { "run `shisa protect \($0)` to re-import it, or " } ?? ""
            throw ControlFailure(.failure, "\(target.path) holds a plain file; \(protect)move it away")
        case .wrongTarget:
            throw ControlFailure(.failure, "\(target.path) is a link that does not point into the vault; move it away first")
        case .removed, .trashed:
            guard target.path == link.path else { throw VaultStoreError.fileChanged(target.path) }
            placement = nil
        case .inPlace(let found), .moved(let found):
            placement = found
        }
        let destination = paths.mountedFile(linkID: link.id, name: target.file.name).path(percentEncoded: false)
        let publisher = try PlaintextPublisher(path: target.path, paths: paths, replacing: placement, destination: destination)
        return Export(target: target, link: link, publisher: publisher)
    }
}
