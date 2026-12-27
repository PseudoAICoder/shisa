import Darwin
import Foundation
import ShisaCore
import Synchronization
import Testing
@testable import ShisaControl

private extension ControlRig {
    func replace(_ entry: RigEntry, with content: Data) throws {
        try FileManager.default.removeItem(at: linkPath(entry))
        _ = try write(content, relativePath(entry))
    }

    func rewrite(_ entry: RigEntry, with content: Data) throws {
        _ = try write(content, relativePath(entry))
    }

    func relativePath(_ entry: RigEntry) -> String {
        String(linkPath(entry).path(percentEncoded: false).dropFirst(root.path(percentEncoded: false).count))
    }

    func settleUntilAsked(_ entries: [RigEntry]) -> [ReplacedLink] {
        let ids = Set(entries.map(\.linkID))
        for _ in 0..<3 {
            let result = handler.settleLinks(ids)
            if !result.replaced.isEmpty { return result.replaced }
        }
        return []
    }

    func vaultContent(_ entry: RigEntry) throws -> Data {
        let plaintext = try StoreCrypto.decrypt(store.database.document(fileID: entry.id), expectedID: entry.id, device: device)
        defer { plaintext.wipe() }
        return try plaintext.withUnsafeBytes { Data($0) }
    }

    func plainContent(_ entry: RigEntry) throws -> Data? {
        isSymlink(linkPath(entry)) ? nil : try Data(contentsOf: linkPath(entry))
    }
}

@Suite(.serialized) struct ReplacePromptTests {
    @Test func lockedReplacementRemainsEligibleAfterUnlock() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(12))
        let rewritten = sampleContent(30)
        try rig.replace(entry, with: rewritten)
        let replaced = rig.settleUntilAsked([entry])
        #expect(replaced.count == 1)
        rig.unlocker.locked.withLock { $0 = true }
        #expect(rig.handler.confirmReplacements(replaced).settled.isEmpty)
        #expect(rig.unlocker.callCount == 0)
        #expect(!rig.auditEvents("prompt").contains { $0["source"] == .string("reimport") })
        rig.unlocker.locked.withLock { $0 = false }
        let confirmed = rig.handler.confirmReplacements(rig.settleUntilAsked([entry]))
        #expect(confirmed.settled.first?.outcome == .reimported)
        #expect(try rig.vaultContent(entry) == rewritten)
    }

    @Test func settlingAReplacedLinkAsksNothingAndAnApprovalReimportsIt() async throws {
        let rig = try ControlRig()
        let original = sampleContent(12)
        let entry = try await rig.setUpProtected("token", original)
        let rewritten = sampleContent(30)
        try rig.replace(entry, with: rewritten)

        let replaced = rig.settleUntilAsked([entry])
        #expect(replaced.map(\.linkID) == [entry.linkID])
        #expect(rig.unlocker.callCount == 0, "settling only classifies; the prompt comes from confirmReplacements")
        #expect(try rig.plainContent(entry) == rewritten)

        let confirmed = rig.handler.confirmReplacements(replaced)
        let request = try #require(rig.unlocker.calls.withLock { $0 }.last)
        #expect(rig.unlocker.callCount == 1)
        #expect(request.reason == .reimport(revived: []))
        #expect(request.files.map(\.id) == [entry.id])
        #expect(PromptText.reason(for: request) == "replace the protected content of \(entry.path) with the file's new content")
        #expect(confirmed.settled == [SettledLink(path: entry.path, fileID: entry.id, outcome: .reimported)])
        #expect(isSymlink(rig.linkPath(entry)))
        #expect(try rig.vaultContent(entry) == rewritten)
        #expect(rig.volume.catalog.versions(of: entry.id).count == 1, "the old content is kept as a version")
        #expect(rig.grants.liveGrants().isEmpty, "the approval makes nothing readable")
        let update = try #require(rig.auditEvents("update").last)
        #expect(update["reimport"] == .bool(true))
        #expect(update["automatic"] == .bool(true))
    }

    @Test(arguments: [ApprovalResult.denied, .timedOut])
    func aRefusalLeavesThePlainFileAndIsReportedOnce(_ result: ApprovalResult) async throws {
        let rig = try ControlRig()
        let original = sampleContent(12)
        let entry = try await rig.setUpProtected("token", original)
        let rewritten = sampleContent(30)
        try rig.replace(entry, with: rewritten)
        rig.unlocker.set(.refuse(result))

        let confirmed = rig.handler.confirmReplacements(rig.settleUntilAsked([entry]))

        #expect(confirmed.settled == [SettledLink(path: entry.path, fileID: entry.id, outcome: .reimportDeclined)])
        #expect(confirmed.retry.isEmpty)
        #expect(try rig.plainContent(entry) == rewritten)
        #expect(try rig.vaultContent(entry) == original)
        #expect(rig.volume.catalog.versions(of: entry.id).isEmpty)
        #expect(rig.auditEvents("update").isEmpty)
        #expect(rig.auditEvents(result == .timedOut ? "timeout" : "denied").count == 1)
        guard case .status(let status) = await rig.call(.status) else {
            Issue.record("expected a status")
            return
        }
        #expect(status.problems.map(\.kind) == [.replaced], "status still shows the plain file")
    }

    @Test func aRefusedContentIsNotAskedAgain() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(12))
        try rig.replace(entry, with: sampleContent(30))
        rig.unlocker.set(.refuse(.denied))
        _ = rig.handler.confirmReplacements(rig.settleUntilAsked([entry]))

        for _ in 0..<3 {
            let again = rig.handler.settleLinks([entry.linkID])
            #expect(again.replaced.isEmpty)
            #expect(again.settled.isEmpty)
            #expect(again.retry.isEmpty)
        }
        #expect(rig.unlocker.callCount == 1)
    }

    @Test func newContentAfterARefusalGetsANewPrompt() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(12))
        try rig.replace(entry, with: sampleContent(30))
        rig.unlocker.set(.refuse(.denied))
        _ = rig.handler.confirmReplacements(rig.settleUntilAsked([entry]))

        let newer = sampleContent(44)
        try rig.rewrite(entry, with: newer)
        rig.unlocker.set(.approve)
        let replaced = rig.settleUntilAsked([entry])
        #expect(replaced.map(\.linkID) == [entry.linkID])
        let confirmed = rig.handler.confirmReplacements(replaced)

        #expect(rig.unlocker.callCount == 2)
        #expect(confirmed.settled.map(\.outcome) == [.reimported])
        #expect(try rig.vaultContent(entry) == newer)
    }

    @Test func aFileThatChangesDuringThePromptIsNotReimportedAndIsAskedAgain() async throws {
        let rig = try ControlRig()
        let original = sampleContent(12)
        let entry = try await rig.setUpProtected("token", original)
        try rig.replace(entry, with: sampleContent(30))
        let replaced = rig.settleUntilAsked([entry])
        let during = sampleContent(55)
        rig.unlocker.set(.approveAfter { try? rig.rewrite(entry, with: during) })

        let confirmed = rig.handler.confirmReplacements(replaced)

        #expect(confirmed.settled.isEmpty)
        #expect(confirmed.retry == [entry.linkID])
        #expect(try rig.vaultContent(entry) == original, "content that the person did not see stays out of the vault")
        #expect(try rig.plainContent(entry) == during)
        rig.unlocker.set(.approve)
        let next = rig.settleUntilAsked([entry])
        #expect(next.map(\.stamp.size) == [Int64(during.count)])
        _ = rig.handler.confirmReplacements(next)
        #expect(rig.unlocker.callCount == 2)
        #expect(try rig.vaultContent(entry) == during)
    }

    @Test func theMutationLockIsFreeWhileThePromptWaits() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(12))
        try rig.replace(entry, with: sampleContent(30))
        let replaced = rig.settleUntilAsked([entry])
        let lockWasFree = Mutex<Bool?>(nil)
        let handler = rig.handler
        rig.unlocker.set(.approveAfter {
            let free = handler.mutation.try()
            if free { handler.mutation.unlock() }
            lockWasFree.withLock { $0 = free }
        })

        let confirmed = rig.handler.confirmReplacements(replaced)

        #expect(lockWasFree.withLock { $0 } == true)
        #expect(confirmed.settled.map(\.outcome) == [.reimported])
    }

    @Test func aLinkWithAnOpenPromptIsNotAskedTwice() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(12))
        try rig.replace(entry, with: sampleContent(30))
        let replaced = rig.settleUntilAsked([entry])
        #expect(replaced.count == 1)

        let duringPrompt = rig.handler.settleLinks([entry.linkID])
        #expect(duringPrompt.replaced.isEmpty)
        #expect(duringPrompt.retry.isEmpty)

        _ = rig.handler.confirmReplacements(replaced)
        #expect(rig.unlocker.callCount == 1)
        #expect(isSymlink(rig.linkPath(entry)))
    }

    @Test func severalReplacedLinksInOneBatchGetOnePrompt() async throws {
        let rig = try ControlRig()
        let a = try await rig.setUpProtected("a", sampleContent(12))
        let b = try await rig.setUpProtected("b", sampleContent(13))
        let newA = sampleContent(31)
        let newB = sampleContent(32)
        try rig.replace(a, with: newA)
        try rig.replace(b, with: newB)

        let replaced = rig.settleUntilAsked([a, b])
        #expect(Set(replaced.map(\.linkID)) == [a.linkID, b.linkID])
        let confirmed = rig.handler.confirmReplacements(replaced)

        let requests = rig.unlocker.calls.withLock { $0 }
        #expect(requests.count == 1)
        #expect(Set(requests.first?.files.map(\.id) ?? []) == [a.id, b.id])
        #expect(requests.first.map(PromptText.reason(for:)) == "replace the protected content of 2 files with their new content")
        #expect(Set(confirmed.settled.map(\.fileID)) == [a.id, b.id])
        #expect(confirmed.settled.allSatisfy { $0.outcome == .reimported })
        #expect(try rig.vaultContent(a) == newA)
        #expect(try rig.vaultContent(b) == newB)
    }

    @Test func aFailedApprovalIsReportedOnceAndNotAskedAgain() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(12))
        try rig.replace(entry, with: sampleContent(30))
        rig.unlocker.set(.refuse(.failed(message: "no touch")))

        let confirmed = rig.handler.confirmReplacements(rig.settleUntilAsked([entry]))

        guard case .reimportFailed = confirmed.settled.first?.outcome else {
            Issue.record("expected a failed re-import, got \(confirmed.settled)")
            return
        }
        #expect(rig.handler.settleLinks([entry.linkID]).replaced.isEmpty)
        #expect(rig.unlocker.callCount == 1)
        #expect(rig.auditEvents("link_reimport_failed").count == 1)
    }

    @Test func protectOnAReplacedLinkAfterARefusalAsksAndReimports() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(12))
        let rewritten = sampleContent(30)
        try rig.replace(entry, with: rewritten)
        rig.unlocker.set(.refuse(.denied))
        _ = rig.handler.confirmReplacements(rig.settleUntilAsked([entry]))
        rig.unlocker.set(.approve)

        let response = await rig.call(.protect(path: rig.linkPath(entry).path(percentEncoded: false), groups: [], content: rewritten))

        #expect(entryOf(response)?.file.id == entry.id)
        #expect(rig.unlocker.calls.withLock { $0 }.map(\.reason) == [.reimport(revived: []), .reimport(revived: [])])
        #expect(try rig.vaultContent(entry) == rewritten)
        #expect(rig.handler.settleLinks([entry.linkID]).replaced.isEmpty)
    }
}

@Suite struct ReplaceNoticeTests {
    private func notice(_ path: String, _ outcome: LinkOutcome) -> String? {
        LinkNotice.notices(for: [SettledLink(path: path, fileID: "3f9a0c1d2e4b5a67", outcome: outcome)], startup: false).first?.message
    }

    @Test func aRefusalTellsHowToProtectTheFile() {
        #expect(notice("~/.aws/credentials", .reimportDeclined)
            == "You did not approve the new content of credentials. The plain file is still there. "
            + "Run `shisa protect ~/.aws/credentials` to protect it.")
        #expect(notice("~/.aws/credentials", .reimported)
            == "A tool rewrote credentials. Shisa protected the new content and kept the old content.")
    }

    @Test func pathsInCommandsAreQuotedOrLeftOut() {
        #expect(notice("~/my creds/token", .reimportDeclined)?.hasSuffix("Run `shisa protect ~/'my creds/token'` to protect it.") == true)
        #expect(notice("~/a`b/token", .reimportDeclined)?.hasSuffix("Run `shisa status` for what to do.") == true)
        #expect(notice("~/a`b/token", .removed)?.hasSuffix("run `shisa undelete 3f9a0c1d2e4b5a67`.") == true)
        #expect(notice("~/my creds/token", .trashed)?.hasSuffix("run `shisa undelete ~/'my creds/token'`.") == true)
    }

    @Test func manyRefusalsGetOneNotice() {
        let settled = ["~/a", "~/b"].map { SettledLink(path: $0, fileID: $0, outcome: .reimportDeclined) }
        #expect(LinkNotice.notices(for: settled, startup: false).map(\.message)
            == ["You did not approve the new content of 2 protected files. The plain files are still there. Run `shisa status` for what to do."])
    }
}
