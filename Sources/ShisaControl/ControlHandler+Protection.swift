import Darwin
import Foundation
import ShisaCore

extension ControlHandler {
    func protect(path: String, groups: [String], content: Data, peer: any ControlPeer) throws -> ControlResponse {
        let url = paths.expand(path)
        let tilde = paths.tildePath(url)
        if let link = volume.catalog.activeLink(path: tilde) {
            return try reimport(url, link: link, content: content, peer: peer)
        }
        if isRegularFile(url), let deleted = volume.catalog.deletedFile(linkPath: tilde),
           let link = volume.catalog.deletedLinks(path: tilde).first(where: { $0.fileID == deleted.id }) {
            return try revive(url, file: deleted, link: link, content: content, peer: peer)
        }
        let others = otherFiles(in: groups)
        try store.checkProtectable(url)
        try requireUnchanged(url, content: content)
        try requireApproval([], reason: .protectFile(path: tilde, groups: groups), seconds: 0, source: "protect", subject: tilde,
                            context: groups.isEmpty ? [:] : ["groups": .array(groups.map(JSONValue.string))], peer: peer)
        mutation.lock()
        defer { mutation.unlock() }
        if isRegularFile(url) { try requireUnchanged(url, content: content) }
        guard volume.catalog.activeLink(path: tilde) == nil else { throw ControlFailure(.exists, alreadyProtected(tilde)) }
        guard otherFiles(in: groups).isSubset(of: others) else { throw changedDuringPrompt(groups) }
        let entry = try store.protect(url, groups: groups)
        try refreshCatalog()
        audit.record(.protect, file: tilde, ["size": .number(Double(entry.file.size)), "id": .string(entry.file.id)])
        intakeState.withLock { $0.taken(tilde) }
        return .entry(entry)
    }

    private func reimport(_ url: URL, link: VaultLink, content: Data, peer: any ControlPeer) throws -> ControlResponse {
        let tilde = paths.tildePath(url)
        guard isRegularFile(url) else { throw ControlFailure(.exists, alreadyProtected(tilde)) }
        try requireUnchanged(url, content: content)
        guard let file = volume.catalog.file(id: link.fileID) else { throw VaultDatabaseError.fileNotFound(link.fileID) }
        guard file.state == .active else { throw VaultStoreError.fileDeleted(file.id) }
        try requireApproval([target(file, link: link)], reason: .reimport(revived: []), seconds: 0, source: "reimport", peer: peer)
        mutation.lock()
        defer { mutation.unlock() }
        try requireUnchanged(url, content: content)
        guard volume.catalog.activeLink(path: tilde)?.id == link.id else { throw ControlFailure(.failure, "\(tilde) changed during the prompt") }
        let entry = try reimportReplaced(url, tilde: tilde, fields: [:])
        linkMemory.withLock { $0.forget([link.id]) }
        return .entry(entry)
    }

    private func revive(_ url: URL, file: VaultFile, link: VaultLink, content: Data, peer: any ControlPeer) throws -> ControlResponse {
        let tilde = paths.tildePath(url)
        try requireUnchanged(url, content: content)
        try requireApproval([target(file, link: link)], reason: .reimport(revived: [file.id]), seconds: 0, source: "reimport", peer: peer)
        mutation.lock()
        defer { mutation.unlock() }
        try requireUnchanged(url, content: content)
        guard volume.catalog.activeLink(path: tilde) == nil, volume.catalog.deletedFile(linkPath: tilde)?.id == file.id else {
            throw ControlFailure(.failure, "\(tilde) changed during the prompt")
        }
        let entry = try reviveReplaced(url, tilde: tilde, fileID: file.id, fields: [:])
        linkMemory.withLock { $0.forget([link.id]) }
        return .entry(entry)
    }

    private func isRegularFile(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path(percentEncoded: false), &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    private func requireUnchanged(_ url: URL, content: Data) throws {
        let tilde = paths.tildePath(url)
        guard content.count <= VaultStore.maxFileSize else { throw VaultStoreError.tooLarge(tilde) }
        guard try FileIO.matches(url, content: content, limit: VaultStore.maxFileSize) else { throw ControlFailure(.failure, "\(tilde) changed after it was read") }
    }

    private func contentChanged(_ fileID: String) {
        grants.end(fileID, reason: .updated).forEach(recordEnd)
    }

    func update(path: String, content: Data, peer: any ControlPeer) throws -> ControlResponse {
        let catalog = volume.catalog
        let tilde = paths.tildePath(paths.expand(path))
        guard let link = linkAt(path, in: catalog), let file = catalog.file(id: link.fileID) else {
            throw VaultStoreError.notProtected(tilde)
        }
        guard file.state == .active else { throw VaultStoreError.fileDeleted(file.id) }
        guard content.count <= VaultStore.maxFileSize else { throw VaultStoreError.tooLarge(tilde) }
        try requireApproval([target(file, link: link)], reason: .update, seconds: 0, source: "update", peer: peer)
        mutation.lock()
        defer { mutation.unlock() }
        let entry = try store.update(fileID: file.id, content: content, committed: contentChanged)
        try refreshCatalog()
        audit.record(.update, file: tilde, ["size": .number(Double(entry.file.size)), "version": .string(lastVersionID(of: entry.file.id))])
        return .entry(entry)
    }

    func protectFolder(path: String, groups: [String], peer: any ControlPeer) throws -> ControlResponse {
        let url = paths.expand(path)
        let tilde = try store.checkNewFolder(url)
        let shown = plainFiles(in: url)
        let approved = try approveWatching(tilde, groups: groups, plainPaths: shown.keys.sorted(), peer: peer)
        let report: FolderReport
        do {
            mutation.lock()
            defer { mutation.unlock() }
            guard Self.keys(joining(groups, filesIn: tilde)).isSubset(of: approved) else {
                throw ControlFailure(.failure, "the files in \(tilde) changed during the prompt; nothing was changed. Try again")
            }
            let now = Date()
            let folder = try store.protectFolder(url, groups: groups, now: now)
            try refreshCatalog()
            audit.record(.folderWatch, file: folder.path, folder.groups.isEmpty ? [:] : ["groups": .array(folder.groups.map(JSONValue.string))])
            try giveGroups(of: folder)
            let intake = takeIn(folder, now: now, approved: shown)
            report = FolderReport(folder: folder, protected: intake.protected, skipped: intake.skipped,
                                  subfolders: FolderRules.subfolders(in: paths.expand(folder.path)))
        }
        foldersChanged()
        return .folder(report)
    }

    /// Scans every watched folder once. Its settled new files wait in `FolderIntakeState.queue` for the prompt of
    /// `confirmIntake`. A plain file that replaced a link, or that took the path of a deleted file, is left to `settleLinks`,
    /// which asks for an approval first. The daemon's folder watcher calls this; it holds the same lock as every other
    /// change to the vault.
    package func scanWatchedFolders(now: Date = Date()) -> FolderIntake {
        mutation.lock()
        defer { mutation.unlock() }
        let folders = volume.catalog.folders
        intakeState.withLock { $0.retainFolders(Set(folders.map(\.path))) }
        var total = FolderIntake()
        for folder in folders { total.append(takeIn(folder, now: now)) }
        total.nextAsk = nextIntakeAsk()
        return total
    }

    private func plainFiles(in directory: URL) -> [String: FileStamp] {
        var files: [String: FileStamp] = [:]
        for candidate in (try? FolderRules.candidates(in: directory)) ?? [] {
            let url = directory.appending(path: candidate.name)
            let tilde = paths.tildePath(url)
            guard volume.catalog.activeLink(path: tilde) == nil,
                  !volume.catalog.deletedLinks(path: tilde).contains(where: isRevivable),
                  (try? checkIntake(url, candidate.stamp, tilde: tilde)) != nil else { continue }
            files[tilde] = candidate.stamp
        }
        return files
    }

    func checkIntake(_ url: URL, _ stamp: FileStamp, tilde: String) throws {
        guard stamp.size <= VaultStore.maxFileSize else { throw VaultStoreError.tooLarge(tilde) }
        guard stamp.linkCount <= 1 else { throw VaultStoreError.hardLinked(tilde) }
        guard access(url.path(percentEncoded: false), R_OK) == 0 else {
            throw FileIOError.posix(operation: "open", path: url.path(percentEncoded: false), errno: errno)
        }
    }

    /// Looks at the new files of `folder`. A file in `approved` with the same stamp was in the folder when the person
    /// approved the watch, and is protected now. Every other settled new file waits for the prompt of `confirmIntake`.
    private func takeIn(_ folder: VaultFolder, now: Date, approved: [String: FileStamp] = [:]) -> FolderIntake {
        var intake = FolderIntake()
        let directory = paths.expand(folder.path)
        guard let candidates = try? FolderRules.candidates(in: directory) else {
            intakeState.withLock { $0.retain([], in: folder.path) }
            return intake
        }
        var seen = Set<String>()
        for candidate in candidates {
            let url = directory.appending(path: candidate.name)
            let tilde = paths.tildePath(url)
            seen.insert(tilde)
            guard volume.catalog.activeLink(path: tilde) == nil else { continue }
            if let deleted = volume.catalog.deletedLinks(path: tilde).first(where: isRevivable) {
                intake.revivals.append(deleted.id)
                continue
            }
            let preapproved = approved[tilde] == candidate.stamp
            guard preapproved || intakeState.withLock({ $0.isSettled(tilde, candidate.stamp, now: now) }) else {
                intake.waiting.append(tilde)
                continue
            }
            if intakeState.withLock({ $0.hasFailed(tilde, candidate.stamp) }) { continue }
            do {
                try checkIntake(url, candidate.stamp, tilde: tilde)
                if preapproved {
                    intake.protected.append(try protect(url, tilde: tilde, folder: folder, expected: candidate.stamp))
                    intakeState.withLock { $0.taken(tilde) }
                } else {
                    let file = IntakeFile(path: tilde, folder: folder.path, stamp: candidate.stamp)
                    intakeState.withLock { state in
                        state.clearSkip(tilde)
                        state.queue.offer(file, now: now)
                    }
                }
            } catch {
                let skip = recordIntakeSkip(error, file: IntakeFile(path: tilde, folder: folder.path, stamp: candidate.stamp))
                intake.skipped.append(skip.value)
                if skip.isNew { intake.newSkips.append(skip.value) }
            }
        }
        intakeState.withLock { $0.retain(seen, in: folder.path) }
        return intake
    }

    func protect(_ url: URL, tilde: String, folder: VaultFolder, expected: FileStamp) throws -> FileEntry {
        let entry = try store.protect(url, groups: folder.groups, expected: expected)
        try refreshCatalog()
        audit.record(.protect, file: tilde, ["size": .number(Double(entry.file.size)), "id": .string(entry.file.id),
                                         "folder": .string(folder.path)])
        return entry
    }

    func reimportReplaced(_ url: URL, tilde: String, fields: [String: JSONValue]) throws -> FileEntry {
        let entry = try store.reimport(url, committed: contentChanged)
        try refreshCatalog()
        recordReimport(entry, tilde: tilde, fields: fields)
        return entry
    }

    func reviveReplaced(_ url: URL, tilde: String, fileID: String, fields: [String: JSONValue]) throws -> FileEntry {
        let entry = try store.revive(fileID: fileID, from: url)
        try refreshCatalog()
        audit.record(.undelete, file: tilde, fields.merging(["id": .string(fileID), "replaced": .bool(true)]) { $1 })
        recordReimport(entry, tilde: tilde, fields: fields)
        return entry
    }

    private func recordReimport(_ entry: FileEntry, tilde: String, fields: [String: JSONValue]) {
        audit.record(.update, file: tilde, fields.merging(["reimport": .bool(true), "size": .number(Double(entry.file.size)),
                                                           "version": .string(lastVersionID(of: entry.file.id))]) { $1 })
        intakeState.withLock { $0.taken(tilde) }
    }

    private func lastVersionID(of fileID: String) -> String {
        volume.catalog.versions(of: fileID).max { $0.replaced < $1.replaced }?.id ?? ""
    }

    func recordIntakeSkip(_ error: any Error, file: IntakeFile, reason: FolderSkip.Reason? = nil) -> (value: FolderSkip, isNew: Bool) {
        let skip = FolderSkip(path: file.path, reason: reason ?? Self.skipReason(error), detail: describeVaultError(error))
        let isNew = intakeState.withLock { $0.recordSkip(skip, file.stamp) }
        if isNew {
            audit.record(.folderSkip, file: file.path, ["folder": .string(file.folder), "reason": .string(skip.reason.rawValue)])
        }
        return (skip, isNew)
    }

    private static func skipReason(_ error: any Error) -> FolderSkip.Reason {
        switch error {
        case VaultStoreError.tooLarge: .tooLarge
        case VaultStoreError.hardLinked: .hardLinked
        case FileIOError.posix(_, _, let code) where code == EACCES || code == EPERM: .unreadable
        default: .failed
        }
    }
}
