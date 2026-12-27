import Darwin
import Foundation
import ShisaCore
import Synchronization
import Testing
@testable import ShisaControl

extension ControlRig {
    func folder(_ name: String) throws -> URL {
        let url = root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    func write(_ content: Data, _ relative: String, settled: Bool = true) throws -> URL {
        let url = root.appending(path: relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url)
        chmod(url.path(percentEncoded: false), 0o600)
        if settled { try settle(url) }
        return url
    }

    func settle(_ url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)],
                                              ofItemAtPath: url.path(percentEncoded: false))
    }

    func watch(_ name: String, groups: [String] = []) async -> FolderReport? {
        guard case .folder(let report) = await call(.protectFolder(path: "~/\(name)", groups: groups)) else { return nil }
        return report
    }

    func confirmIntake(after seconds: TimeInterval = IntakeLimit.gatherSeconds + 1) async -> IntakeOutcome {
        let handler = handler
        let now = Date().addingTimeInterval(seconds)
        return await withCheckedContinuation { continuation in
            Thread { continuation.resume(returning: handler.confirmIntake(now: now)) }.start()
        }
    }

    func status() async -> StatusReport {
        guard case .status(let report) = await call(.status) else { return StatusReport(mounted: false, gateMode: .hold, grants: [], problems: []) }
        return report
    }

    func deleteAndReplace(_ path: String, with content: Data) async throws -> String {
        let fileID = try #require(volume.catalog.activeLink(path: path)?.fileID)
        guard case .entry = await call(.delete(.id(fileID))) else { throw RigError.addFailed }
        let url = paths.expand(path)
        try FileManager.default.removeItem(at: url)
        try write(content, String(path.dropFirst(2)))
        return fileID
    }

    func auditEvents(_ event: String) -> [[String: JSONValue]] {
        AuditLog.entries(at: paths.auditLog).filter { $0["event"] == .string(event) }
    }

    func readable(_ path: String) async -> Data? {
        guard case .granted = await call(.approve(selection: FileSelection(paths: [path]), seconds: 60)),
              let file = volume.catalog.link(path: path).flatMap({ volume.catalog.file(id: $0.fileID) })
        else { return nil }
        return grants.liveGrant(file.id).flatMap { try? $0.withUnsafeBytes { Data($0) } }
    }

    func replaceAtomically(_ path: String, with content: Data, settled: Bool = true) throws {
        let link = paths.expand(path)
        let temp = link.deletingLastPathComponent().appending(path: "replacement.tmp")
        try content.write(to: temp)
        if settled { try settle(temp) }
        #expect(rename(temp.path(percentEncoded: false), link.path(percentEncoded: false)) == 0)
    }
}

@Suite(.serialized) struct WatchedFolderControlTests {
    @Test func addingAFolderProtectsItsFilesAndSkipsTheRest() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        let config = sampleContent(40)
        try rig.write(config, ".aws/config")
        try rig.write(sampleContent(10), ".aws/.env")
        try rig.write(sampleContent(VaultStore.maxFileSize + 1), ".aws/big")
        try rig.write(sampleContent(5), ".aws/.DS_Store")
        try rig.write(sampleContent(5), ".aws/config~")
        try rig.write(sampleContent(5), ".aws/sso/cache")
        try FileManager.default.createSymbolicLink(at: rig.root.appending(path: ".aws/elsewhere"),
                                                   withDestinationURL: rig.root.appending(path: ".aws/sso/cache"))

        let report = try #require(await rig.watch(".aws", groups: ["aws"]))

        #expect(report.folder.path == "~/.aws")
        #expect(report.folder.groups == ["aws"])
        #expect(report.protected.map(\.displayPath).sorted() == ["~/.aws/.env", "~/.aws/config"])
        #expect(report.protected.allSatisfy { $0.file.groups == ["aws"] })
        #expect(report.skipped.map(\.path) == ["~/.aws/big"])
        #expect(report.skipped.first?.reason == .tooLarge)
        #expect(report.subfolders == ["sso"])
        for name in [".env", "config"] { #expect(isSymlink(rig.root.appending(path: ".aws/\(name)"))) }
        for name in ["big", ".DS_Store", "config~", "sso/cache"] { #expect(!isSymlink(rig.root.appending(path: ".aws/\(name)"))) }
        #expect(rig.unlocker.callCount == 1, "one prompt for the folder and its groups")
        #expect(rig.lastRequest?.reason == .watch(folder: "~/.aws", groups: ["aws"], plainFiles: 2, plainPaths: ["~/.aws/.env", "~/.aws/config"]))
        #expect(await rig.readable("~/.aws/config") == config)

        #expect(rig.auditEvents("folder_watch").first?["file"] == .string("~/.aws"))
        #expect(rig.auditEvents("protect").count == 2)
        #expect(rig.auditEvents("protect").allSatisfy { $0["folder"] == .string("~/.aws") })
        #expect(rig.auditEvents("folder_skip").map { $0["reason"] } == [.string("too_large")])

        guard case .list(let items, let folders, _) = await rig.call(.list) else {
            Issue.record("expected a list")
            return
        }
        #expect(items.count == 2)
        #expect(folders == [report.folder])
        #expect(isErrorCode(await rig.call(.protectFolder(path: "~/.aws", groups: [])), .exists))
        #expect(rig.handler.scanWatchedFolders().newSkips.isEmpty, "the large file was reported once")
        #expect(await rig.status().skippedFiles.map(\.path) == ["~/.aws/big"], "still listed after it was reported")
    }

    @Test func refusesFoldersItMustNotWatch() async throws {
        let rig = try ControlRig()
        let file = try rig.write(sampleContent(3), "notes")
        #expect(isErrorCode(await rig.call(.protectFolder(path: "~", groups: [])), .usage))
        #expect(isErrorCode(await rig.call(.protectFolder(path: file.path(percentEncoded: false), groups: [])), .usage))
        #expect(isErrorCode(await rig.call(.protectFolder(path: "~/missing", groups: [])), .notFound))
        #expect(rig.volume.catalog.folders.isEmpty)
    }

    @Test func aFileStillChangingWaitsForTheQuietPeriod() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        _ = try #require(await rig.watch(".aws"))
        let fresh = try rig.write(sampleContent(8), ".aws/credentials", settled: false)
        #expect(rig.handler.scanWatchedFolders().waiting == ["~/.aws/credentials"])
        #expect(await rig.status().skippedFiles.isEmpty)
        let intake = rig.handler.scanWatchedFolders(now: Date().addingTimeInterval(FolderRules.quietSeconds + 1))
        #expect(intake.waiting.isEmpty && intake.nextAsk != nil)
        #expect(!isSymlink(fresh), "a settled file waits for its prompt")
        #expect(await rig.confirmIntake(after: 10).protected.map(\.displayPath) == ["~/.aws/credentials"])
        #expect(isSymlink(fresh))
    }

    @Test func theWatchPromptCoversAFileThatIsStillChanging() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        let fresh = try rig.write(sampleContent(8), ".aws/credentials", settled: false)
        let report = try #require(await rig.watch(".aws"))
        #expect(report.protected.map(\.displayPath) == ["~/.aws/credentials"] && isSymlink(fresh))
    }

    @Test func aNewFileIsTakenInByARescan() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".kube")
        _ = try #require(await rig.watch(".kube", groups: ["k8s"]))
        #expect(rig.handler.scanWatchedFolders() == FolderIntake())
        let content = sampleContent(70)
        try rig.write(content, ".kube/config")
        let intake = rig.handler.scanWatchedFolders()
        #expect(intake.protected.isEmpty && intake.nextAsk != nil)
        let outcome = await rig.confirmIntake()
        #expect(outcome.protected.map(\.displayPath) == ["~/.kube/config"])
        #expect(outcome.protected.first?.file.groups == ["k8s"])
        #expect(await rig.readable("~/.kube/config") == content)
        #expect(rig.handler.scanWatchedFolders().nextAsk == nil)
    }

    @Test func anUnreadableFileIsReportedOnceAndTakenInWhenFixed() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        let locked = try rig.write(sampleContent(9), ".aws/locked")
        chmod(locked.path(percentEncoded: false), 0)
        let report = try #require(await rig.watch(".aws"))
        #expect(report.skipped.map(\.reason) == [.unreadable])
        let again = rig.handler.scanWatchedFolders()
        #expect(again.skipped.map(\.reason) == [.unreadable])
        #expect(again.newSkips.isEmpty)
        #expect(await rig.status().skippedFiles.map(\.reason) == [.unreadable])
        chmod(locked.path(percentEncoded: false), 0o600)
        _ = rig.handler.scanWatchedFolders()
        _ = rig.handler.scanWatchedFolders()
        #expect(await rig.status().skippedFiles.map(\.reason) == [.awaitingApproval], "the chmod changed the stamp: two quiet looks")
        #expect(await rig.confirmIntake().protected.map(\.displayPath) == ["~/.aws/locked"])
        #expect(await rig.status().skippedFiles.isEmpty, "a skip goes away when the file is taken in")
    }

    @Test func aSkipGoesAwayWhenTheFileIsRemovedOrTheFolderUnwatched() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        _ = try rig.folder(".kube")
        let big = try rig.write(sampleContent(VaultStore.maxFileSize + 1), ".aws/big")
        try rig.write(sampleContent(VaultStore.maxFileSize + 1), ".kube/huge")
        _ = try #require(await rig.watch(".aws"))
        _ = try #require(await rig.watch(".kube"))
        #expect(await rig.status().skippedFiles.map(\.path) == ["~/.aws/big", "~/.kube/huge"])
        #expect(await rig.status().skippedFiles.allSatisfy { $0.reason == .tooLarge })

        try FileManager.default.removeItem(at: big)
        _ = rig.handler.scanWatchedFolders()
        #expect(await rig.status().skippedFiles.map(\.path) == ["~/.kube/huge"])

        #expect(await rig.call(.unprotect(selection: FileSelection(paths: ["~/.kube"]))) == .unprotected([]))
        #expect(await rig.status().skippedFiles.isEmpty)
    }

    @Test func aSkippedFileThatIsAddedByHandLeavesTheSkips() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        let locked = try rig.write(sampleContent(9), ".aws/locked")
        chmod(locked.path(percentEncoded: false), 0)
        _ = try #require(await rig.watch(".aws"))
        chmod(locked.path(percentEncoded: false), 0o600)
        let content = try Data(contentsOf: locked)
        guard case .entry = await rig.call(.protect(path: locked.path(percentEncoded: false), groups: [], content: content)) else {
            Issue.record("expected an entry")
            return
        }
        #expect(await rig.status().skippedFiles.isEmpty)
    }

    @Test func aNewFileAtThePathOfADeletedFileInAFolderWaitsForAnApprovalThenUndeletesIt() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        let original = sampleContent(20)
        try rig.write(original, ".aws/config")
        _ = try #require(await rig.watch(".aws"))
        let newer = sampleContent(21)
        let fileID = try await rig.deleteAndReplace("~/.aws/config", with: newer)
        let linkID = try #require(rig.volume.catalog.links(of: fileID).first?.id)

        let intake = rig.handler.scanWatchedFolders()
        #expect(intake.protected.isEmpty)
        #expect(intake.skipped.isEmpty)
        #expect(intake.revivals == [linkID])

        let promptsBefore = rig.unlocker.callCount
        let settled = rig.handler.settleLinks([linkID])
        #expect(settled.replaced.map(\.fileID) == [fileID])
        #expect(rig.unlocker.callCount == promptsBefore)

        let confirmed = rig.handler.confirmReplacements(settled.replaced)
        #expect(confirmed.settled == [SettledLink(path: "~/.aws/config", fileID: fileID, outcome: .revived)])
        #expect(rig.unlocker.callCount == promptsBefore + 1)
        #expect(rig.unlocker.calls.withLock { $0.last?.reason } == .reimport(revived: [fileID]))
        #expect(rig.volume.catalog.file(id: fileID)?.state == .active)
        #expect(rig.volume.catalog.files.count == 1)
        #expect(isSymlink(rig.root.appending(path: ".aws/config")))
        #expect(await rig.readable("~/.aws/config") == newer)
        #expect(rig.volume.catalog.versions(of: fileID).count == 1, "the content from before the delete is kept")
        #expect(rig.auditEvents("undelete").last?["replaced"] == .bool(true))
        #expect(rig.auditEvents("update").last?["reimport"] == .bool(true))
        #expect(rig.handler.scanWatchedFolders().revivals.isEmpty)
    }

    @Test func aFileThatComesBackInAWatchedFolderNamesItsGroupsInThePrompt() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        try rig.write(sampleContent(20), ".aws/credentials")
        _ = try #require(await rig.watch(".aws", groups: ["aws", "gcp"]))
        let fileID = try await rig.deleteAndReplace("~/.aws/credentials", with: sampleContent(21))
        let linkID = try #require(rig.volume.catalog.links(of: fileID).first?.id)
        #expect(rig.handler.scanWatchedFolders().revivals == [linkID])

        _ = rig.handler.confirmReplacements(rig.handler.settleLinks([linkID]).replaced)

        let request = try #require(rig.unlocker.calls.withLock { $0.last })
        #expect(request.reason == .reimport(revived: [fileID]))
        #expect(PromptText.reason(for: request) == "replace the protected content of ~/.aws/credentials with the file's new content"
            + " and put it back in the groups aws, gcp")
        #expect(rig.volume.catalog.file(id: fileID)?.groups == ["aws", "gcp"])
    }

    @Test func oneSettlementPromptNamesTheGroupsOfOnlyTheFilesThatComeBack() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        try rig.write(sampleContent(20), ".aws/credentials")
        _ = try #require(await rig.watch(".aws", groups: ["aws"]))
        let rewritten = try await rig.setUpProtected("token", sampleContent(5), groups: ["dev"])
        let fileID = try await rig.deleteAndReplace("~/.aws/credentials", with: sampleContent(21))
        let deletedLink = try #require(rig.volume.catalog.links(of: fileID).first?.id)
        try FileManager.default.removeItem(at: rig.linkPath(rewritten))
        try sampleContent(31).write(to: rig.linkPath(rewritten))

        let settled = rig.handler.settleLinks([deletedLink, rewritten.linkID], now: Date().addingTimeInterval(FolderRules.quietSeconds + 1))
        #expect(settled.replaced.count == 2)
        _ = rig.handler.confirmReplacements(settled.replaced)

        let request = try #require(rig.unlocker.calls.withLock { $0.last })
        #expect(request.reason == .reimport(revived: [fileID]))
        #expect(PromptText.reason(for: request)
            == "replace the protected content of 2 files with their new content and put ~/.aws/credentials back in the group aws")
    }

    @Test func aRefusedFileAtThePathOfADeletedFileStaysPlainAndIsNotAskedAgain() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        let original = sampleContent(20)
        try rig.write(original, ".aws/config")
        _ = try #require(await rig.watch(".aws"))
        let newer = sampleContent(21)
        let fileID = try await rig.deleteAndReplace("~/.aws/config", with: newer)
        let linkID = try #require(rig.volume.catalog.links(of: fileID).first?.id)
        rig.unlocker.set(.refuse(.denied))

        _ = rig.handler.scanWatchedFolders()
        let confirmed = rig.handler.confirmReplacements(rig.handler.settleLinks([linkID]).replaced)

        #expect(confirmed.settled.map(\.outcome) == [.reimportDeclined])
        let promptsAfter = rig.unlocker.callCount
        for _ in 0..<3 {
            let intake = rig.handler.scanWatchedFolders()
            #expect(intake.protected.isEmpty)
            #expect(intake.revivals == [linkID])
            #expect(rig.handler.settleLinks([linkID]) == LinkSettlement())
        }
        #expect(rig.unlocker.callCount == promptsAfter)
        #expect(rig.volume.catalog.file(id: fileID)?.state == .deleted)
        #expect(try Data(contentsOf: rig.root.appending(path: ".aws/config")) == newer)
        #expect(rig.volume.catalog.versions(of: fileID).isEmpty)
    }

    @Test func aPlainFileAtThePathOfADeletedFileOutsideAFolderIsLeftAlone() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(5))
        let fileID = try await rig.deleteAndReplace(entry.path, with: sampleContent(6))

        let settled = rig.handler.settleLinks([entry.linkID])

        #expect(settled == LinkSettlement())
        #expect(rig.volume.catalog.file(id: fileID)?.state == .deleted)
    }

    @Test func protectAtThePathOfADeletedFileInAGroupNamesTheGroupInThePrompt() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(5), groups: ["aws"])
        let newer = sampleContent(6)
        _ = try await rig.deleteAndReplace(entry.path, with: newer)

        let response = await rig.call(.protect(path: entry.path, groups: [], content: newer))
        guard case .entry(let revived) = response else {
            Issue.record("expected an entry, got \(response)")
            return
        }

        let request = try #require(rig.unlocker.calls.withLock { $0.last })
        #expect(PromptText.reason(for: request)
            == "replace the protected content of \(entry.path) with the file's new content and put it back in the group aws")
        #expect(revived.file.groups == ["aws"])
    }

    @Test func protectAtThePathOfADeletedFileAsksThenUndeletesIt() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(5))
        let newer = sampleContent(6)
        let fileID = try await rig.deleteAndReplace(entry.path, with: newer)
        let promptsBefore = rig.unlocker.callCount
        rig.unlocker.set(.refuse(.denied))

        let refused = await rig.call(.protect(path: entry.path, groups: [], content: newer))

        guard case .error(.denied, _, _) = refused else {
            Issue.record("expected a refusal, got \(refused)")
            return
        }
        #expect(rig.volume.catalog.file(id: fileID)?.state == .deleted)
        #expect(!isSymlink(rig.linkPath(entry)))

        rig.unlocker.set(.approve)
        guard case .entry(let revived) = await rig.call(.protect(path: entry.path, groups: [], content: newer)) else {
            Issue.record("expected an entry")
            return
        }
        #expect(rig.unlocker.callCount == promptsBefore + 2)
        #expect(rig.unlocker.calls.withLock { $0.last?.reason } == .reimport(revived: [fileID]))
        #expect(revived.file.id == fileID)
        #expect(revived.file.state == .active)
        #expect(rig.volume.catalog.files.count == 1)
        #expect(isSymlink(rig.linkPath(entry)))
        #expect(await rig.readable(entry.path) == newer)
        #expect(rig.volume.catalog.versions(of: fileID).count == 1)
        #expect(rig.auditEvents("protect").count == 1)
    }

    @Test func anUnprotectThatFailsPartwayNamesTheFilesStillProtectedAndDashDFinishesIt() async throws {
        let rig = try ControlRig()
        let aws = try rig.folder(".aws")
        let config = sampleContent(30)
        let credentials = sampleContent(31)
        try rig.write(config, ".aws/config")
        try rig.write(credentials, ".aws/credentials")
        _ = try #require(await rig.watch(".aws"))
        chmod(aws.path(percentEncoded: false), 0o500)
        defer { chmod(aws.path(percentEncoded: false), 0o700) }

        let response = await rig.call(.unprotect(selection: FileSelection(paths: ["~/.aws"])))

        guard case .error(.failure, let message, _) = response else {
            Issue.record("expected a failure, got \(response)")
            return
        }
        #expect(message.contains("Shisa stopped watching ~/.aws, but these files are still protected: ~/.aws/config, ~/.aws/credentials."))
        #expect(message.hasSuffix("Fix the cause, then run `shisa unprotect -d ~/.aws` to unprotect them"))
        #expect(rig.volume.catalog.folders.isEmpty)
        #expect(rig.entries.count == 2)

        chmod(aws.path(percentEncoded: false), 0o700)
        guard case .unprotected(let unprotected) = await rig.call(.unprotect(selection: FileSelection(folders: ["~/.aws"]))) else {
            Issue.record("expected unprotected entries")
            return
        }
        #expect(unprotected.map(\.displayPath) == ["~/.aws/config", "~/.aws/credentials"])
        #expect(try Data(contentsOf: rig.root.appending(path: ".aws/config")) == config)
        #expect(try Data(contentsOf: rig.root.appending(path: ".aws/credentials")) == credentials)
        #expect(rig.entries.isEmpty)
    }

    @Test func aReplacedLinkIsLeftToTheLinkCheckAndReimportedAfterOneApproval() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        try rig.write(sampleContent(20), ".aws/config")
        _ = try #require(await rig.watch(".aws"))
        let outside = try await rig.setUpProtected("token", sampleContent(12))

        let rewritten = sampleContent(55)
        let rewrittenOutside = sampleContent(13)
        let written = Date()
        try rig.replaceAtomically("~/.aws/config", with: rewritten, settled: false)
        try rig.replaceAtomically(outside.path, with: rewrittenOutside, settled: false)

        let intake = rig.handler.scanWatchedFolders()
        #expect(intake.protected.isEmpty)
        #expect(intake.skipped.isEmpty)
        #expect(intake.waiting.isEmpty)
        #expect(!isSymlink(rig.root.appending(path: ".aws/config")))
        #expect(try Data(contentsOf: rig.root.appending(path: ".aws/config")) == rewritten)

        let ids = Set(rig.volume.catalog.activeLinks.map(\.id))
        let early = rig.handler.settleLinks(ids, now: written)
        #expect(early.replaced.isEmpty)
        #expect(early.retry == ids, "a file written a moment ago is not quiet yet")

        let promptsBefore = rig.unlocker.callCount
        let quiet = rig.handler.settleLinks(ids, now: written.addingTimeInterval(FolderRules.quietSeconds + 1))
        #expect(quiet.replaced.map(\.path).sorted() == ["~/.aws/config", outside.path].sorted())
        #expect(quiet.settled.isEmpty)
        #expect(rig.unlocker.callCount == promptsBefore, "finding a replaced link asks for nothing")

        let confirmed = rig.handler.confirmReplacements(quiet.replaced)
        #expect(Set(confirmed.settled.map(\.path)) == ["~/.aws/config", outside.path])
        #expect(confirmed.settled.allSatisfy { $0.outcome == .reimported })
        #expect(rig.unlocker.callCount == promptsBefore + 1)
        let requests = rig.unlocker.calls.withLock { Array($0.dropFirst(promptsBefore)) }
        #expect(requests.first?.reason == .reimport(revived: []))
        #expect(isSymlink(rig.root.appending(path: ".aws/config")))
        #expect(isSymlink(rig.linkPath(outside)))
        #expect(await rig.readable("~/.aws/config") == rewritten)
        #expect(await rig.readable(outside.path) == rewrittenOutside)
        let updates = rig.auditEvents("update")
        #expect(updates.count == 2)
        #expect(updates.allSatisfy { $0["reimport"] == .bool(true) && $0["automatic"] == .bool(true) })
        let inFolder = updates.first { $0["file"] == .string("~/.aws/config") }
        let outOfFolder = updates.first { $0["file"] == .string(outside.path) }
        #expect(inFolder?["folder"] == .string("~/.aws"))
        #expect(outOfFolder != nil)
        #expect(outOfFolder?["folder"] == nil)
        #expect(rig.volume.catalog.versions.count == 2, "both re-imports keep the old content")
    }

    @Test func unprotectingAFolderNeedsApprovalThenStopsTheWatchAndUnprotectsItsFiles() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        let config = sampleContent(30)
        let credentials = sampleContent(31)
        try rig.write(config, ".aws/config")
        try rig.write(credentials, ".aws/credentials")
        _ = try #require(await rig.watch(".aws"))

        rig.unlocker.set(.refuse(.denied))
        #expect(isErrorCode(await rig.call(.unprotect(selection: FileSelection(paths: ["~/.aws"]))), .denied))
        #expect(rig.lastRequest?.foldersToUnwatch == ["~/.aws"])
        #expect(rig.volume.catalog.folders.map(\.path) == ["~/.aws"])
        #expect(rig.entries.count == 2)
        #expect(isSymlink(rig.root.appending(path: ".aws/config")))

        rig.unlocker.set(.approve)
        guard case .unprotected(let unprotected) = await rig.call(.unprotect(selection: FileSelection(folders: ["~/.aws"]))) else {
            Issue.record("expected unprotected entries")
            return
        }
        #expect(unprotected.count == 2)
        #expect(rig.unlocker.callCount == 3, "the watch, the refused unprotect and the approved one")
        #expect(rig.volume.catalog.folders.isEmpty)
        #expect(try Data(contentsOf: rig.root.appending(path: ".aws/config")) == config)
        #expect(try Data(contentsOf: rig.root.appending(path: ".aws/credentials")) == credentials)
        #expect(rig.auditEvents("folder_unwatch").map { $0["file"] } == [.string("~/.aws")])
        #expect(rig.handler.scanWatchedFolders() == FolderIntake())
        #expect(!isSymlink(rig.root.appending(path: ".aws/config")))
    }

    @Test func aSingleFileInAWatchedFolderIsNotUnprotectedAlone() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        try rig.write(sampleContent(30), ".aws/config")
        _ = try #require(await rig.watch(".aws", groups: ["aws"]))
        for selection in [FileSelection(paths: ["~/.aws/config"]), FileSelection(groups: ["aws"])] {
            let response = await rig.call(.unprotect(selection: selection))
            guard case .error(.usage, let message, _) = response else {
                Issue.record("expected a usage error, got \(response)")
                continue
            }
            #expect(message.contains("~/.aws/config is in the watched folder ~/.aws"))
            #expect(message.contains("`shisa unprotect --dir ~/.aws`"))
        }
        #expect(rig.unlocker.callCount == 1, "only the watch with a group asked")
        #expect(isSymlink(rig.root.appending(path: ".aws/config")))
    }

    @Test func unprotectAllStopsEveryWatch() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        _ = try rig.folder(".empty")
        try rig.write(sampleContent(30), ".aws/config")
        _ = try #require(await rig.watch(".aws"))
        _ = try #require(await rig.watch(".empty"))
        _ = try await rig.setUpProtected("token", sampleContent(5))
        guard case .unprotected(let unprotected) = await rig.call(.unprotect(selection: FileSelection(all: true))) else {
            Issue.record("expected unprotected entries")
            return
        }
        #expect(unprotected.count == 2)
        #expect(rig.volume.catalog.folders.isEmpty)
        #expect(try rig.store.database.catalog().folders.isEmpty)
    }

    @Test func watchedFoldersWithoutFilesAreRemovedWithoutApproval() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".empty")
        _ = try #require(await rig.watch(".empty"))
        #expect(await rig.call(.unprotect(selection: FileSelection(all: true))) == .unprotected([]))
        #expect(rig.volume.catalog.folders.isEmpty)
        #expect(rig.unlocker.callCount == 1, "only the watch asked")
        #expect(isErrorCode(await rig.call(.unprotect(selection: FileSelection(all: true))), .notFound))
    }

    @Test func aMissingFolderIsReportedAndUnprotectRemovesIt() async throws {
        let rig = try ControlRig()
        let kube = try rig.folder(".kube")
        _ = try #require(await rig.watch(".kube"))
        try FileManager.default.removeItem(at: kube)
        guard case .status(let status) = await rig.call(.status) else {
            Issue.record("expected a status")
            return
        }
        #expect(status.missingFolders == ["~/.kube"])
        #expect(rig.handler.scanWatchedFolders() == FolderIntake())
        try FileManager.default.createDirectory(at: kube, withIntermediateDirectories: true)
        try rig.write(sampleContent(4), ".kube/config")
        #expect(rig.handler.scanWatchedFolders().nextAsk != nil, "watched again when it is back")
        #expect(await rig.confirmIntake().protected.map(\.displayPath) == ["~/.kube/config"])

        let gone = try rig.folder(".gone")
        _ = try #require(await rig.watch(".gone"))
        try FileManager.default.removeItem(at: gone)
        #expect(await rig.call(.unprotect(selection: FileSelection(paths: ["~/.gone"]))) == .unprotected([]))
        #expect(rig.volume.catalog.folders.map(\.path) == ["~/.kube"])
        #expect(rig.unlocker.callCount == 3, "the two watches and the new file asked; removing a missing folder asks for nothing")
    }

    @Test func approveSelectsTheFilesDirectlyInAFolder() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        try rig.write(sampleContent(30), ".aws/config")
        try rig.write(sampleContent(31), ".aws/credentials")
        try rig.write(sampleContent(32), ".aws/sso/cache")
        _ = try #require(await rig.watch(".aws"))
        let token = try await rig.setUpProtected("token", sampleContent(5))

        guard case .granted(let granted) = await rig.call(.approve(selection: FileSelection(folders: ["~/.aws"]), seconds: 60)) else {
            Issue.record("expected grants")
            return
        }
        #expect(granted.count == 2)
        #expect(!granted.contains { $0.fileID == token.id })
        guard case .granted(let unwatched) = await rig.call(.approve(selection: FileSelection(folders: ["~/.creds/"]), seconds: 60)) else {
            Issue.record("expected grants for a folder that is not watched")
            return
        }
        #expect(unwatched.map(\.fileID) == [token.id])
        let response = await rig.call(.approve(selection: FileSelection(folders: ["~/.aws/sso"]), seconds: 60))
        guard case .error(.notFound, let message, _) = response else {
            Issue.record("expected not found, got \(response)")
            return
        }
        #expect(message.contains("~/.aws/sso"))
    }
}
