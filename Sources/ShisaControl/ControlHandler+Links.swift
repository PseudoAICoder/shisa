import Darwin
import Foundation
import ShisaCore

struct LinkMemory: Sendable {
    var goneSince: [String: Date] = [:]
    var reported: [String: LinkOutcome] = [:]
    var declined: [String: FileStamp] = [:]
    var asking: Set<String> = []

    mutating func forget(_ linkIDs: [String]) {
        for id in linkIDs {
            goneSince[id] = nil
            reported[id] = nil
            declined[id] = nil
        }
    }

    mutating func startPrompt(_ linkID: String) {
        asking.insert(linkID)
        reported[linkID] = nil
        declined[linkID] = nil
    }
}

extension ControlHandler {
    /// Records the new place of links that moved outside a Trash. The daemon calls it at start, before it mounts.
    package func recordMovedLinks(now: Date = Date()) throws {
        mutation.lock()
        defer { mutation.unlock() }
        let scan = LinkCheck.scan(try store.database.catalog(), paths: paths, trash: trash)
        for change in scan.moved {
            try recordMove(change, now: now)
        }
        try refreshCatalog()
    }

    /// Spec 4.12, link events: classifies each link after its settle delay and acts. A moved link gets its new path; a
    /// link removed for `LinkRules.removalGraceSeconds`, or moved to a Trash, marks its file deleted (the ciphertext
    /// stays). A quiet plain file at the link path goes into `LinkSettlement.replaced` for `confirmReplacements`, unless
    /// a prompt for it is open or the person refused this same content. A missing folder or volume and a foreign link
    /// are only reported. At `startup` a removed link is acted on at once. A link of a deleted file is looked at only
    /// when a new file in a watched folder took its path; that file waits for the same approval as a replaced link.
    package func settleLinks(_ linkIDs: Set<String>, startup: Bool = false, now: Date = Date()) -> LinkSettlement {
        mutation.lock()
        defer { mutation.unlock() }
        var result = LinkSettlement()
        let locator = LinkLocator(paths: paths, trash: trash)
        for id in linkIDs.sorted() {
            let catalog = volume.catalog
            guard let link = catalog.link(id: id), let file = catalog.file(id: link.fileID) else {
                linkMemory.withLock { $0.forget([id]) }
                continue
            }
            let fate = locator.locate(link, name: file.name)
            do {
                switch file.state {
                case .active:
                    try settle(link, file: file, fate: fate, startup: startup, now: now, into: &result)
                case .deleted:
                    guard case .replaced(let stamp) = fate, isRevivable(link) else {
                        linkMemory.withLock { $0.forget([id]) }
                        continue
                    }
                    offer(link, file: file, stamp: stamp, now: now, into: &result)
                }
            } catch {
                result.retry.insert(id)
            }
        }
        return result
    }

    func isRevivable(_ link: VaultLink) -> Bool {
        let catalog = volume.catalog
        return catalog.watchedFolder(holding: link.path) != nil && catalog.activeLink(path: link.path) == nil
            && catalog.deletedFile(linkPath: link.path)?.id == link.fileID
    }

    private func settle(
        _ link: VaultLink, file: VaultFile, fate: LinkFate, startup: Bool, now: Date, into result: inout LinkSettlement
    ) throws {
        if fate != .removed { linkMemory.withLock { $0.goneSince[link.id] = nil } }
        switch fate {
        case .inPlace(let placement):
            linkMemory.withLock { $0.forget([link.id]) }
            guard placement.device != link.device || placement.inode != link.inode else { return }
            try recordMove(MovedLink(linkID: link.id, placement: placement), now: now)
            try refreshCatalog()
        case .moved(let placement):
            linkMemory.withLock { $0.forget([link.id]) }
            try recordMove(MovedLink(linkID: link.id, placement: placement), now: now)
            try refreshCatalog()
        case .trashed(let placement):
            var extra: [String: JSONValue] = ["trash": .string(placement.path)]
            if let failure = removeFromTrash(placement, link: link, name: file.name) { extra["trash_link_kept"] = .string(failure) }
            try markRemoved(link, file: file, cause: "link_trashed", extra: extra, now: now)
            result.settled.append(SettledLink(path: link.path, fileID: file.id, outcome: .trashed))
        case .removed:
            let since = linkMemory.withLock { memory in
                memory.goneSince[link.id] ?? { memory.goneSince[link.id] = now; return now }()
            }
            guard startup || now.timeIntervalSince(since) >= LinkRules.removalGraceSeconds else {
                result.retry.insert(link.id)
                return
            }
            try markRemoved(link, file: file, cause: "link_removed", extra: [:], now: now)
            result.settled.append(SettledLink(path: link.path, fileID: file.id, outcome: .removed))
        case .replaced(let stamp):
            offer(link, file: file, stamp: stamp, now: now, into: &result)
        case .wrongTarget:
            report(.wrongTarget, link: link, event: .linkWrongTarget, fields: [:], into: &result)
        case .folderMissing:
            report(.folderMissing, link: link, event: .linkMissing, fields: ["cause": .string("folder_missing")], into: &result)
        case .volumeMissing:
            report(.volumeMissing, link: link, event: .linkMissing, fields: ["cause": .string("volume_missing")], into: &result)
        }
    }

    private func offer(_ link: VaultLink, file: VaultFile, stamp: FileStamp, now: Date, into result: inout LinkSettlement) {
        let (asking, declined) = linkMemory.withLock { ($0.asking.contains(link.id), $0.declined[link.id]) }
        guard !asking, declined != stamp else { return }
        guard intakeState.withLock({ $0.isSettled(link.path, stamp, now: now) }) else {
            result.retry.insert(link.id)
            return
        }
        guard stamp.size <= VaultStore.maxFileSize else {
            let reason = describeVaultError(VaultStoreError.tooLarge(link.path))
            report(.reimportFailed(reason), link: link, event: .linkReimportFailed, fields: ["reason": .string(reason)], into: &result)
            return
        }
        guard !unlocker.screenLocked else { return }
        linkMemory.withLock { $0.startPrompt(link.id) }
        result.replaced.append(ReplacedLink(linkID: link.id, fileID: file.id, path: link.path, stamp: stamp))
    }

    /// Spec 4.12, rewritten links: asks once for all `replaced` links, with no lock held while the prompt waits. After an
    /// approval it takes the lock again and re-imports each file whose stamp is still the one shown; a file that changed
    /// during the prompt goes into `retry` for a new prompt. An approved file at the path of a deleted file undeletes it,
    /// and the plain file becomes its new content. A refusal leaves the plain files, is reported once for each
    /// content, and is not asked again until the content changes.
    package func confirmReplacements(_ replaced: [ReplacedLink]) -> LinkSettlement {
        defer { linkMemory.withLock { $0.asking.subtract(replaced.map(\.linkID)) } }
        var result = LinkSettlement()
        let catalog = volume.catalog
        let targets = replaced.compactMap { item in
            catalog.link(id: item.linkID).flatMap { link in catalog.file(id: item.fileID).map { target($0, link: link) } }
        }
        guard !targets.isEmpty else { return result }
        let revived = targets.map(\.file).filter { $0.state == .deleted }.map(\.id)
        do {
            try requireApproval(targets, reason: .reimport(revived: revived), seconds: 0, source: "reimport", peer: nil)
        } catch is ScreenLocked {
            return result
        } catch {
            refused(replaced, failure: error as? ControlFailure, into: &result)
            return result
        }
        mutation.lock()
        defer { mutation.unlock() }
        let locator = LinkLocator(paths: paths, trash: trash)
        for item in replaced {
            guard let link = volume.catalog.link(id: item.linkID), let file = volume.catalog.file(id: item.fileID) else { continue }
            guard file.state == .active || isRevivable(link) else { continue }
            guard case .replaced(let stamp) = locator.locate(link, name: file.name), stamp == item.stamp else {
                result.retry.insert(link.id)
                continue
            }
            reimport(link, file: file, into: &result)
        }
        return result
    }

    private func refused(_ replaced: [ReplacedLink], failure: ControlFailure?, into result: inout LinkSettlement) {
        mutation.lock()
        defer { mutation.unlock() }
        for item in replaced {
            guard let link = volume.catalog.link(id: item.linkID) else { continue }
            linkMemory.withLock { $0.declined[item.linkID] = item.stamp }
            if let failure, failure.code != .denied {
                report(.reimportFailed(failure.message), link: link, event: .linkReimportFailed,
                       fields: ["reason": .string(failure.message)], into: &result)
            } else {
                report(.reimportDeclined, link: link, event: nil, fields: [:], into: &result)
            }
        }
    }

    private func recordMove(_ change: MovedLink, now: Date) throws {
        let previous = try store.database.link(id: change.linkID)?.path
        try store.database.updateLink(id: change.linkID, path: change.placement.path, device: change.placement.device,
                                      inode: change.placement.inode, seen: now)
        if let previous, previous != change.placement.path {
            audit.record(.linkMoved, file: change.placement.path, ["from": .string(previous)])
        }
    }

    private func removeFromTrash(_ placement: LinkPlacement, link: VaultLink, name: String) -> String? {
        let path = paths.expand(placement.path).path(percentEncoded: false)
        let expected = paths.mountedFile(linkID: link.id, name: name).path(percentEncoded: false)
        guard let found = LinkLocator(paths: paths, trash: trash).placement(at: path, expected: expected), found == placement else {
            return "not our link"
        }
        guard Darwin.unlink(path) == 0 else { return String(cString: strerror(errno)) }
        return nil
    }

    private func markRemoved(_ link: VaultLink, file: VaultFile, cause: String, extra: [String: JSONValue], now: Date) throws {
        try store.database.markRemoved(fileID: file.id, linkID: link.id, now: now)
        try refreshCatalog()
        grants.end(file.id, reason: .deleted).forEach(recordEnd)
        audit.record(.delete, file: link.path, extra.merging(["id": .string(file.id), "automatic": .bool(true),
                                                              "cause": .string(cause)]) { $1 })
        linkMemory.withLock { $0.forget([link.id]) }
    }

    private func reimport(_ link: VaultLink, file: VaultFile, into result: inout LinkSettlement) {
        var fields: [String: JSONValue] = ["automatic": .bool(true)]
        if let folder = volume.catalog.watchedFolder(holding: link.path) { fields["folder"] = .string(folder.path) }
        do {
            let url = paths.expand(link.path)
            if file.state == .deleted {
                _ = try reviveReplaced(url, tilde: link.path, fileID: file.id, fields: fields)
            } else {
                _ = try reimportReplaced(url, tilde: link.path, fields: fields)
            }
            linkMemory.withLock { $0.forget([link.id]) }
            result.settled.append(SettledLink(path: link.path, fileID: file.id, outcome: file.state == .deleted ? .revived : .reimported))
        } catch {
            let reason = describeVaultError(error)
            report(.reimportFailed(reason), link: link, event: .linkReimportFailed, fields: ["reason": .string(reason)], into: &result)
        }
    }

    private func report(
        _ outcome: LinkOutcome, link: VaultLink, event: AuditEvent?, fields: [String: JSONValue], into result: inout LinkSettlement
    ) {
        let fresh = linkMemory.withLock { memory in
            memory.reported.updateValue(outcome, forKey: link.id) != outcome
        }
        guard fresh else { return }
        if let event { audit.record(event, file: link.path, fields.merging(["id": .string(link.fileID)]) { $1 }) }
        result.settled.append(SettledLink(path: link.path, fileID: link.fileID, outcome: outcome))
    }
}
