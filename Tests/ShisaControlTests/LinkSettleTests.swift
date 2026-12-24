import Darwin
import Foundation
import ShisaCore
import Synchronization
import Testing
@testable import ShisaControl

private extension ControlRig {
    func settle(_ entry: RigEntry, startup: Bool = false, at now: Date = Date()) -> LinkSettlement {
        handler.settleLinks([entry.linkID], startup: startup, now: now)
    }

    func file(_ entry: RigEntry) -> VaultFile? {
        volume.catalog.file(id: entry.id)
    }

    func link(_ entry: RigEntry) -> VaultLink? {
        volume.catalog.link(id: entry.linkID)
    }

    func grantRead(_ entry: RigEntry) throws {
        let plaintext = try Data("x".utf8).withUnsafeBytes { try SecureBytes(copying: $0) }
        _ = grants.add(fileID: entry.id, plaintext: plaintext, source: .approve, expiry: .at(Date().addingTimeInterval(60)))
    }

    func decrypted(_ entry: RigEntry) throws -> Data {
        let plaintext = try StoreCrypto.decrypt(store.database.document(fileID: entry.id), expectedID: entry.id, device: device)
        defer { plaintext.wipe() }
        return try plaintext.withUnsafeBytes { Data($0) }
    }
}

@Suite(.serialized) struct LinkSettleTests {
    @Test func aRemovedLinkIsDeletedOnlyAfterTheGraceAndKeepsItsPath() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(12))
        try rig.grantRead(entry)
        #expect(rig.grants.liveGrant(entry.id) != nil)
        try FileManager.default.removeItem(at: rig.linkPath(entry))
        let start = Date()

        let first = rig.settle(entry, at: start)
        #expect(first.settled.isEmpty)
        #expect(first.retry == [entry.linkID])
        #expect(rig.file(entry)?.state == .active)

        let later = rig.settle(entry, at: start.addingTimeInterval(LinkRules.removalGraceSeconds))
        #expect(later.settled == [SettledLink(path: entry.path, fileID: entry.id, outcome: .removed)])
        #expect(later.retry.isEmpty)
        #expect(rig.file(entry)?.state == .deleted)
        #expect(rig.link(entry)?.path == entry.path)
        #expect(rig.link(entry)?.isPlaced == false)
        #expect(rig.grants.liveGrant(entry.id) == nil)
        let delete = try #require(rig.auditEvents("delete").last)
        #expect(delete["automatic"] == .bool(true))
        #expect(delete["cause"] == .string("link_removed"))
    }

    @Test func aRemovedLinkFoundAtStartupIsDeletedAtOnce() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(12))
        try FileManager.default.removeItem(at: rig.linkPath(entry))
        #expect(rig.settle(entry, startup: true).settled.map(\.outcome) == [.removed])
    }

    @Test func aFileWrittenDuringTheGraceIsReimportedAfterApprovalNotDeleted() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(12))
        try FileManager.default.removeItem(at: rig.linkPath(entry))
        _ = rig.settle(entry)
        let rewritten = sampleContent(20)
        try rig.write(rewritten, ".creds/token")
        let settled = rig.settle(entry)
        #expect(settled.settled.isEmpty)
        #expect(settled.replaced.map(\.linkID) == [entry.linkID])
        #expect(rig.handler.confirmReplacements(settled.replaced).settled.map(\.outcome) == [.reimported])
        #expect(rig.unlocker.callCount == 1)
        #expect(rig.file(entry)?.state == .active)
        #expect(isSymlink(rig.linkPath(entry)))
        #expect(try rig.decrypted(entry) == rewritten)
    }

    @Test func aTrashedLinkIsTakenOutOfTheTrashAndTheFileIsDeleted() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(12))
        let trash = try rig.folder(".Trash")
        let trashed = trash.appending(path: "token")
        #expect(rename(rig.linkPath(entry).path(percentEncoded: false), trashed.path(percentEncoded: false)) == 0)

        let result = rig.settle(entry)
        #expect(result.settled == [SettledLink(path: entry.path, fileID: entry.id, outcome: .trashed)])
        #expect(!FileManager.default.fileExists(atPath: trashed.path(percentEncoded: false)))
        #expect(rig.file(entry)?.state == .deleted)
        #expect(rig.link(entry)?.path == entry.path, "the path outside the Trash is kept")
        #expect(rig.auditEvents("delete").last?["cause"] == .string("link_trashed"))
        #expect(rig.auditEvents("link_moved").isEmpty)

        guard case .entry(let back) = await rig.call(.undelete(.path(entry.path))) else {
            Issue.record("expected undelete by path to work")
            return
        }
        #expect(back.file.state == .active)
        #expect(isSymlink(rig.linkPath(entry)))
        #expect(rig.auditEvents("undelete").last?["relinked"] == .bool(true))
    }

    @Test func aMovedLinkGetsItsNewPath() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(12))
        let destination = try rig.folder("moved").appending(path: "token")
        #expect(rename(rig.linkPath(entry).path(percentEncoded: false), destination.path(percentEncoded: false)) == 0)
        #expect(rig.settle(entry).settled.isEmpty)
        #expect(rig.link(entry)?.path == "~/moved/token")
        #expect(rig.auditEvents("link_moved").last?["from"] == .string(entry.path))
    }

    @Test func aMissingFolderAndAForeignLinkAreReportedOnceAndNothingChanges() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(12))
        let folder = rig.linkPath(entry).deletingLastPathComponent()
        try FileManager.default.removeItem(at: folder)
        #expect(rig.settle(entry, startup: true).settled.map(\.outcome) == [.folderMissing])
        #expect(rig.settle(entry, startup: true).settled.isEmpty, "reported once")
        #expect(rig.file(entry)?.state == .active)
        #expect(rig.auditEvents("link_missing").count == 1)

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: rig.linkPath(entry), withDestinationURL: rig.root.appending(path: "elsewhere"))
        #expect(rig.settle(entry).settled.map(\.outcome) == [.wrongTarget])
        #expect(rig.settle(entry).settled.isEmpty)
        #expect(rig.file(entry)?.state == .active)
        guard case .status(let status) = await rig.call(.status) else {
            Issue.record("expected status")
            return
        }
        #expect(status.problems.map(\.kind) == [.wrongTarget])
    }

    @Test func aTooLargeFileIsReportedOnceWithoutAPromptAndLeftPlain() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(12))
        try FileManager.default.removeItem(at: rig.linkPath(entry))
        let content = Data(repeating: 1, count: VaultStore.maxFileSize + 1)
        let url = try rig.write(content, ".creds/token")
        let response = await rig.call(.protect(path: entry.path, groups: [], content: content))
        #expect(response == .error(code: .usage, message: "~/.creds/token is larger than 2 MB"))
        #expect(try Data(contentsOf: url) == content)
        let outcomes = rig.settle(entry).settled.map(\.outcome)
        guard case .reimportFailed = outcomes.first else {
            Issue.record("expected a failed re-import, got \(outcomes)")
            return
        }
        #expect(rig.settle(entry).settled.isEmpty)
        #expect(!isSymlink(rig.linkPath(entry)))
        #expect(rig.auditEvents("link_reimport_failed").count == 1)
        #expect(rig.unlocker.callCount == 0)
    }

    @Test func undeleteByPathRefusesAPathThatAnotherFileUses() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(12))
        try FileManager.default.removeItem(at: rig.linkPath(entry))
        _ = rig.settle(entry, startup: true)
        try rig.write(sampleContent(3), ".creds/token")
        guard case .error(let code, let message, _) = await rig.call(.undelete(.path(entry.path))) else {
            Issue.record("expected a refusal")
            return
        }
        #expect(code == .exists)
        #expect(message.contains("another file now uses"))
        guard case .error(let missing, _, _) = await rig.call(.undelete(.path("~/nothing/here"))) else {
            Issue.record("expected not found")
            return
        }
        #expect(missing == .notFound)
    }

    @Test func purgeVersionsRemovesOldContentAndKeepsTheFile() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(12))
        guard case .entry = await rig.call(.update(path: entry.path, content: sampleContent(14))) else {
            Issue.record("expected the update to work")
            return
        }
        #expect(rig.volume.catalog.versions(of: entry.id).count == 1)
        #expect(rig.auditEvents("update").last?["version"] == .string(rig.volume.catalog.versions(of: entry.id)[0].id))
        guard case .list(let items, _, _) = await rig.call(.list) else {
            Issue.record("expected a list")
            return
        }
        #expect(items.first?.versions.count == 1)
        guard case .purgedVersions(let removed) = await rig.call(.purgeVersions(fileIDs: [entry.id])) else {
            Issue.record("expected purged versions")
            return
        }
        #expect(removed.count == 1)
        #expect(rig.volume.catalog.versions.isEmpty)
        #expect(rig.file(entry)?.state == .active)
        #expect(await rig.call(.purgeVersions(fileIDs: [])) == .error(code: .notFound, message: "no old versions to purge"))
    }

    @Test func moveRecordingAtStartSkipsTrashedLinks() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(12))
        let trash = try rig.folder(".Trash")
        #expect(rename(rig.linkPath(entry).path(percentEncoded: false), trash.appending(path: "token").path(percentEncoded: false)) == 0)
        try rig.handler.recordMovedLinks()
        #expect(rig.link(entry)?.path == entry.path)
    }
}

@Suite(.serialized) struct LinkEventWatcherTests {
    private final class Recorder: Sendable {
        let batches = Mutex<[(Set<String>, Bool)]>([])
        func record(_ ids: Set<String>, _ startup: Bool) { batches.withLock { $0.append((ids, startup)) } }
        var all: [(Set<String>, Bool)] { batches.withLock { $0 } }

        func wait(for count: Int, timeout: TimeInterval = 5) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if all.count >= count { return true }
                usleep(10_000)
            }
            return all.count >= count
        }
    }

    @Test func eventsOnALinkLeadToOneSettleAfterTheDelay() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(12))
        let recorder = Recorder()
        let watcher = LinkEventWatcher(paths: rig.paths, settleDelay: 0.2, catalog: { rig.volume.catalog }, settle: { ids, startup in
            recorder.record(ids, startup)
            return LinkSettlement()
        }, confirm: { _ in LinkSettlement() }, notify: { _ in })
        watcher.start()
        defer { watcher.stop() }
        #expect(recorder.wait(for: 1))
        #expect(recorder.all.first.map { $0.0 == [entry.linkID] && $0.1 } == true, "the first pass covers every link as a start-up pass")
        #expect(watcher.watchedLinkIDs == [entry.linkID])

        let renamed = rig.linkPath(entry).deletingLastPathComponent().appending(path: "renamed")
        #expect(rename(rig.linkPath(entry).path(percentEncoded: false), renamed.path(percentEncoded: false)) == 0)
        #expect(unlink(renamed.path(percentEncoded: false)) == 0, "the watch does not block an unlink")
        #expect(recorder.wait(for: 2))
        usleep(400_000)
        #expect(recorder.all.count == 2, "a burst of events gives one settle")
        #expect(recorder.all.last.map { $0.0 == [entry.linkID] && !$0.1 } == true)
    }

    @Test func aLinkProtectedAfterTheStartIsNotPartOfTheStartupPass() async throws {
        let rig = try ControlRig()
        let before = try await rig.setUpProtected("before", sampleContent(10))
        let recorder = Recorder()
        let watcher = LinkEventWatcher(paths: rig.paths, settleDelay: 0.3, catalog: { rig.volume.catalog }, settle: { ids, startup in
            recorder.record(ids, startup)
            return LinkSettlement()
        }, confirm: { _ in LinkSettlement() }, notify: { _ in })
        watcher.start()
        defer { watcher.stop() }
        let after = try await rig.setUpProtected("after", sampleContent(12))
        try FileManager.default.removeItem(at: rig.linkPath(after))
        watcher.enqueueUnsettled()

        #expect(recorder.wait(for: 2))
        let batches = recorder.all
        #expect(batches.contains { $0.0 == [before.linkID] && $0.1 })
        #expect(batches.contains { $0.0 == [after.linkID] && !$0.1 }, "\(batches)")
    }

    @Test func steadyEventsDoNotPostponeTheSettle() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(12))
        let recorder = Recorder()
        let watcher = LinkEventWatcher(paths: rig.paths, settleDelay: 0.3, catalog: { rig.volume.catalog }, settle: { ids, startup in
            recorder.record(ids, startup)
            return LinkSettlement()
        }, confirm: { _ in LinkSettlement() }, notify: { _ in })
        watcher.start()
        defer { watcher.stop() }
        #expect(recorder.wait(for: 1))
        try FileManager.default.removeItem(at: rig.linkPath(entry))
        try sampleContent(20).write(to: rig.linkPath(entry))
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline && recorder.all.count < 2 {
            watcher.enqueueUnsettled()
            usleep(100_000)
        }
        #expect(recorder.all.count >= 2, "a check every 0.1 s must not push back a settle that is due after 0.3 s")
    }

    @Test func aRetryIsSettledAgainAndNoticesAreSent() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(12))
        let recorder = Recorder()
        let notices = Mutex<[LinkNotice]>([])
        let watcher = LinkEventWatcher(paths: rig.paths, settleDelay: 0.1, catalog: { rig.volume.catalog }, settle: { ids, startup in
            recorder.record(ids, startup)
            return recorder.all.count == 1
                ? LinkSettlement(retry: ids)
                : LinkSettlement(settled: [SettledLink(path: entry.path, fileID: entry.id, outcome: .removed)])
        }, confirm: { _ in LinkSettlement() }, notify: { sent in notices.withLock { $0 += sent } })
        watcher.start()
        defer { watcher.stop() }
        #expect(recorder.wait(for: 2))
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline && notices.withLock({ $0.isEmpty }) { usleep(10_000) }
        let sent = notices.withLock { $0 }
        #expect(sent.count == 1)
        #expect(sent.first?.message.hasPrefix("You removed token") == true)
    }
}

@Suite struct LinkNoticeTests {
    @Test func oneNoticeForEachKindWithCountsForMany() async {
        let settled = [
            SettledLink(path: "~/.aws/credentials", fileID: "a", outcome: .removed),
            SettledLink(path: "~/.netrc", fileID: "b", outcome: .removed),
            SettledLink(path: "~/.kube/config", fileID: "c", outcome: .reimported),
        ]
        let notices = LinkNotice.notices(for: settled, startup: false)
        #expect(notices.map(\.subtitle) == ["2 files", "~/.kube/config"])
        #expect(notices[0].message.hasPrefix("You removed 2 protected files, so Shisa marked them deleted."))
        #expect(notices[1].message == "A tool rewrote config. Shisa protected the new content and kept the old content.")
        let single = LinkNotice.notices(for: [settled[0]], startup: true)
        #expect(single.first?.message == "While Shisa was not running: You removed credentials, so Shisa marked it deleted. "
            + "The encrypted copy stays. To get it back, run `shisa undelete ~/.aws/credentials`.")
    }

    @Test func aRevivedFileHasItsOwnNotice() async {
        let one = SettledLink(path: "~/.aws/config", fileID: "a", outcome: .revived)
        let two = SettledLink(path: "~/.aws/credentials", fileID: "b", outcome: .revived)
        #expect(LinkNotice.notices(for: [one], startup: false).map(\.message)
            == ["A new file took the place of the deleted file config. Shisa protected it and kept the old content."])
        #expect(LinkNotice.notices(for: [one, two], startup: false).map(\.message)
            == ["New files took the place of 2 deleted files. Shisa protected them and kept the old content."])
    }
}
