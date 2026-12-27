import Darwin
import Foundation
import ShisaCore
import Testing
@testable import ShisaControl

@Suite(.serialized) struct IntakeControlTests {
    func watchedAWS(groups: [String] = ["aws"]) async throws -> ControlRig {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        _ = try #require(await rig.watch(".aws", groups: groups))
        return rig
    }

    @Test func lockedIntakeKeepsTheSameFileEligibleAfterUnlock() async throws {
        let rig = try await watchedAWS()
        let notes = try rig.write(sampleContent(9), ".aws/notes")
        rig.unlocker.locked.withLock { $0 = true }
        let intake = rig.handler.scanWatchedFolders()
        #expect(intake.nextAsk == nil)
        #expect(await rig.confirmIntake().notProtected == nil)
        #expect(!isSymlink(notes))
        rig.unlocker.locked.withLock { $0 = false }
        let prompts = rig.auditEvents("prompt").count
        rig.unlocker.set(.refuse(.screenLocked))
        #expect(await rig.confirmIntake().notProtected == nil)
        #expect(rig.auditEvents("prompt").count == prompts)
        #expect(rig.auditEvents("denied").last?["result"] == .string("screen_lock"))
        #expect(await rig.status().skippedFiles.first?.reason == .awaitingApproval)
        rig.unlocker.set(.approve)
        #expect(await rig.confirmIntake(after: 30).protected.count == 1)
        #expect(isSymlink(notes))
    }

    @Test func aNewFileStaysPlainUntilTheIntakePromptIsApproved() async throws {
        let rig = try await watchedAWS()
        let calls = rig.unlocker.callCount
        let notes = try rig.write(sampleContent(9), ".aws/notes")
        let intake = rig.handler.scanWatchedFolders()
        #expect(intake.protected.isEmpty && rig.unlocker.callCount == calls, "the scan never prompts and never encrypts")
        #expect(!isSymlink(notes))
        #expect(await rig.status().skippedFiles == [FolderSkip(path: "~/.aws/notes", reason: .awaitingApproval, detail: "")])

        let outcome = await rig.confirmIntake()
        #expect(rig.unlocker.callCount == calls + 1)
        let request = try #require(rig.lastRequest)
        #expect(request.reason == .protectNewFiles(folder: "~/.aws", paths: ["~/.aws/notes"], groups: ["aws"]))
        #expect(PromptText.reason(for: request) == "protect the new file ~/.aws/notes and add it to the group aws")
        #expect(outcome.protected.map(\.file.groups) == [["aws"]] && outcome.notProtected == nil && outcome.nextAsk == nil)
        #expect(isSymlink(notes))
        let prompt = try #require(rig.auditEvents("prompt").last)
        #expect(prompt["source"] == .string("intake") && prompt["file"] == .string("~/.aws") && prompt["files"] == .array([.string("~/.aws/notes")]))
        #expect(rig.auditEvents("protect").last?["folder"] == .string("~/.aws"))
        #expect(await rig.status().skippedFiles.isEmpty)
    }

    @Test func aWatchedFolderOnlyAddsNewFilesUpToTwoMegabytes() async throws {
        let rig = try await watchedAWS()
        let eligible = try rig.write(sampleContent(2_000_000), ".aws/eligible")
        let oversized = sampleContent(2_000_001)
        let big = try rig.write(oversized, ".aws/big")

        _ = rig.handler.scanWatchedFolders()
        let outcome = await rig.confirmIntake()
        #expect(outcome.protected.map(\.displayPath) == ["~/.aws/eligible"])
        #expect(rig.lastRequest?.reason == .protectNewFiles(folder: "~/.aws", paths: ["~/.aws/eligible"], groups: ["aws"]))
        #expect(isSymlink(eligible))
        #expect(!isSymlink(big))
        #expect(try Data(contentsOf: big) == oversized)
        #expect(await rig.status().skippedFiles == [
            FolderSkip(path: "~/.aws/big", reason: .tooLarge, detail: "~/.aws/big is larger than 2 MB"),
        ])
    }

    @Test func aBurstOfNewFilesGivesOnePrompt() async throws {
        let rig = try await watchedAWS()
        for name in ["a", "b", "c"] { try rig.write(sampleContent(4), ".aws/\(name)") }
        _ = rig.handler.scanWatchedFolders()
        for name in ["d", "e"] { try rig.write(sampleContent(4), ".aws/\(name)") }
        _ = rig.handler.scanWatchedFolders()
        let calls = rig.unlocker.callCount
        let outcome = await rig.confirmIntake()
        #expect(rig.unlocker.callCount == calls + 1 && outcome.protected.count == 5)
        #expect(PromptText.reason(for: try #require(rig.lastRequest)) == "protect 5 new files in ~/.aws and add them to the group aws")
        #expect(await rig.confirmIntake().protected.isEmpty && rig.unlocker.callCount == calls + 1)
    }

    @Test func aRefusalLeavesTheFilesPlainAndStartsTheFoldersWait() async throws {
        let rig = try await watchedAWS()
        let notes = try rig.write(sampleContent(9), ".aws/notes")
        _ = rig.handler.scanWatchedFolders()
        rig.unlocker.set(.refuse(.denied))
        let refused = await rig.confirmIntake()
        #expect(refused.notProtected == IntakeOutcome.Refusal(folder: "~/.aws", paths: ["~/.aws/notes"]) && refused.nextAsk == nil)
        #expect(!isSymlink(notes))
        let denied = try #require(rig.auditEvents("denied").last)
        #expect(denied["source"] == .string("intake") && denied["files"] == .array([.string("~/.aws/notes")]))
        #expect(await rig.status().skippedFiles == [FolderSkip(path: "~/.aws/notes", reason: .refused, detail: "")])

        let calls = rig.unlocker.callCount
        #expect(rig.handler.scanWatchedFolders().nextAsk == nil, "the same content is not asked for again")
        try rig.write(sampleContent(10), ".aws/notes")
        try rig.write(sampleContent(4), ".aws/other")
        _ = rig.handler.scanWatchedFolders()
        let next = try #require(rig.handler.scanWatchedFolders().nextAsk, "a changed file is taken after its next quiet look")
        #expect(next.timeIntervalSinceNow > IntakeLimit.firstCoolOffSeconds - 5, "the folder waits after a refusal")
        #expect(await rig.confirmIntake(after: 10).protected.isEmpty && rig.unlocker.callCount == calls)
        rig.unlocker.set(.approve)
        let later = await rig.confirmIntake(after: IntakeLimit.firstCoolOffSeconds + 1)
        #expect(later.protected.map(\.displayPath).sorted() == ["~/.aws/notes", "~/.aws/other"])
        #expect(rig.unlocker.callCount == calls + 1, "one prompt for the files that waited")
    }

    @Test func aRefusedFileCanBeProtectedByHand() async throws {
        let rig = try await watchedAWS()
        let notes = try rig.write(sampleContent(9), ".aws/notes")
        _ = rig.handler.scanWatchedFolders()
        rig.unlocker.set(.refuse(.timedOut))
        _ = await rig.confirmIntake()
        rig.unlocker.set(.approve)
        let content = try Data(contentsOf: notes)
        #expect(entryOf(await rig.call(.protect(path: notes.path(percentEncoded: false), groups: [], content: content))) != nil)
        #expect(await rig.status().skippedFiles.isEmpty)
    }

    @Test func aFileThatChangesDuringThePromptWaitsForTheNextPrompt() async throws {
        let rig = try await watchedAWS(groups: [])
        let notes = try rig.write(sampleContent(9), ".aws/notes")
        _ = rig.handler.scanWatchedFolders()
        rig.unlocker.set(.approveAfter { [rig] in
            _ = try? rig.write(sampleContent(12), ".aws/notes")
            _ = try? rig.write(sampleContent(5), ".aws/late")
            _ = rig.handler.scanWatchedFolders()
        })
        let first = await rig.confirmIntake()
        #expect(first.protected.isEmpty && first.nextAsk != nil)
        #expect(!isSymlink(notes))
        rig.unlocker.set(.approve)
        let second = await rig.confirmIntake(after: 10)
        #expect(second.protected.map(\.displayPath).sorted() == ["~/.aws/late", "~/.aws/notes"])
        #expect(PromptText.reason(for: try #require(rig.lastRequest)) == "protect the new files ~/.aws/late and ~/.aws/notes")
    }

    @Test(arguments: [false, true])
    func aFileThatGrowsPastTheLimitDoesNotGetAnotherPrompt(duringPrompt: Bool) async throws {
        let rig = try await watchedAWS()
        let notes = try rig.write(sampleContent(9), ".aws/notes")
        let oversized = sampleContent(2_000_001)
        let calls = rig.unlocker.callCount
        _ = rig.handler.scanWatchedFolders()
        if duringPrompt {
            rig.unlocker.set(.approveAfter { [rig] in _ = try? rig.write(oversized, ".aws/notes") })
        } else {
            try rig.write(oversized, ".aws/notes")
        }

        let outcome = await rig.confirmIntake()
        let skip = FolderSkip(path: "~/.aws/notes", reason: .tooLarge, detail: "~/.aws/notes is larger than 2 MB")
        #expect(outcome.protected.isEmpty && outcome.nextAsk == nil)
        #expect(outcome.newSkips == [skip])
        #expect(await rig.status().skippedFiles == [skip])
        #expect(try Data(contentsOf: notes) == oversized)
        #expect(await rig.confirmIntake(after: 10).protected.isEmpty)
        #expect(rig.unlocker.callCount == calls + (duringPrompt ? 1 : 0))
    }

    @Test func aFileGoneBeforeThePromptIsNotAskedFor() async throws {
        let rig = try await watchedAWS()
        let notes = try rig.write(sampleContent(9), ".aws/notes")
        _ = rig.handler.scanWatchedFolders()
        try FileManager.default.removeItem(at: notes)
        let calls = rig.unlocker.callCount
        let outcome = await rig.confirmIntake()
        #expect(rig.unlocker.callCount == calls && outcome.protected.isEmpty && outcome.nextAsk == nil)
    }

    @Test func aFileWrittenDuringTheWatchPromptWaitsForItsOwnPrompt() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        try rig.write(sampleContent(4), ".aws/config")
        rig.unlocker.set(.approveAfter { [rig] in _ = try? rig.write(sampleContent(4), ".aws/late") })
        let report = try #require(await rig.watch(".aws", groups: ["aws"]))
        #expect(report.protected.map(\.displayPath) == ["~/.aws/config"])
        #expect(!isSymlink(rig.root.appending(path: ".aws/late")))
        rig.unlocker.set(.approve)
        #expect(await rig.confirmIntake().protected.map(\.displayPath) == ["~/.aws/late"])
    }

    @Test func aCountedFileThatChangesDuringTheWatchPromptWaitsForTheIntakePrompt() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        let config = try rig.write(sampleContent(4), ".aws/config")
        try rig.write(sampleContent(5), ".aws/stable")
        rig.unlocker.set(.approveAfter { [rig] in _ = try? rig.write(sampleContent(9), ".aws/config") })
        let report = try #require(await rig.watch(".aws", groups: ["aws"]))
        #expect(report.protected.map(\.displayPath) == ["~/.aws/stable"], "the approval covers only files with the counted stamp")
        #expect(!isSymlink(config))
        #expect(await rig.status().skippedFiles == [FolderSkip(path: "~/.aws/config", reason: .awaitingApproval, detail: "")])
        rig.unlocker.set(.approve)
        let outcome = await rig.confirmIntake()
        #expect(outcome.protected.map(\.displayPath) == ["~/.aws/config"] && outcome.protected.first?.file.groups == ["aws"])
        #expect(PromptText.reason(for: try #require(rig.lastRequest)) == "protect the new file ~/.aws/config and add it to the group aws")
    }

    @Test func aCountedFileReplacedByAnotherInodeDuringTheWatchPromptIsNotProtected() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        let config = try rig.write(sampleContent(4), ".aws/config")
        let before = try #require(FileStamp.of(config))
        let mtime = try modificationTime(of: config)
        rig.unlocker.set(.approveAfter { [rig] in
            guard let other = try? rig.write(sampleContent(4), ".aws/config.tmp") else { return }
            setModificationTime(of: other, to: mtime)
            rename(other.path(percentEncoded: false), config.path(percentEncoded: false))
        })
        let report = try #require(await rig.watch(".aws"))
        let after = try #require(FileStamp.of(config))
        #expect(after.size == before.size && after.modified == before.modified && after.inode != before.inode)
        #expect(report.protected.isEmpty && !isSymlink(config))
    }

    @Test func aCountedFileRewrittenInPlaceWithItsModificationTimeSetBackIsNotProtected() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        let config = try rig.write(sampleContent(4), ".aws/config")
        let before = try #require(FileStamp.of(config))
        let mtime = try modificationTime(of: config)
        rig.unlocker.set(.approveAfter {
            let fd = open(config.path(percentEncoded: false), O_WRONLY)
            guard fd >= 0 else { return }
            _ = Array(repeating: UInt8(0x41), count: 4).withUnsafeBytes { pwrite(fd, $0.baseAddress, 4, 0) }
            var times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), mtime]
            futimens(fd, &times)
            close(fd)
        })
        let report = try #require(await rig.watch(".aws"))
        let after = try #require(FileStamp.of(config))
        #expect(after.size == before.size && after.modified == before.modified && after.inode == before.inode)
        #expect(after.changed != before.changed, "the status-change time shows the write")
        #expect(report.protected.isEmpty && !isSymlink(config))
        #expect(await rig.status().skippedFiles.map(\.reason) == [.awaitingApproval])
    }

    @Test func aFileThatFailsAfterApprovalGetsNoNewPromptUntilItChanges() async throws {
        let rig = try await watchedAWS()
        let notes = try rig.write(sampleContent(9), ".aws/notes")
        let path = notes.path(percentEncoded: false)
        chflags(path, UInt32(UF_IMMUTABLE))
        defer { chflags(path, 0) }
        _ = rig.handler.scanWatchedFolders()
        let outcome = await rig.confirmIntake()
        #expect(outcome.protected.isEmpty)
        #expect(outcome.newSkips.map(\.path) == ["~/.aws/notes"])
        #expect(outcome.newSkips.map(\.reason) == [.failed])
        #expect(await rig.status().skippedFiles.map(\.reason) == [.failed])
        let calls = rig.unlocker.callCount
        let rescan = rig.handler.scanWatchedFolders()
        #expect(rescan.nextAsk == nil && rescan.newSkips.isEmpty, "the same file gets no new prompt or skip event")
        #expect(await rig.confirmIntake().protected.isEmpty && rig.unlocker.callCount == calls)

        chflags(path, 0)
        try rig.write(sampleContent(10), ".aws/notes")
        _ = rig.handler.scanWatchedFolders()
        _ = rig.handler.scanWatchedFolders()
        #expect(await rig.confirmIntake().protected.map(\.displayPath) == ["~/.aws/notes"])
        #expect(rig.unlocker.callCount == calls + 1)
    }

    @Test func aHardLinkedFileIsNeitherCountedNorProtected() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        let key = try rig.write(sampleContent(7), "id_key")
        let content = try Data(contentsOf: key)
        link(key.path(percentEncoded: false), rig.root.appending(path: ".aws/key").path(percentEncoded: false))
        try rig.write(sampleContent(4), ".aws/config")
        let report = try #require(await rig.watch(".aws"))
        #expect(rig.lastRequest?.reason == .watch(folder: "~/.aws", groups: [], plainFiles: 1, plainPaths: ["~/.aws/config"]))
        #expect(report.protected.map(\.displayPath) == ["~/.aws/config"])
        #expect(report.skipped.map(\.reason) == [.hardLinked])
        #expect(try Data(contentsOf: key) == content, "the shared content is not zeroed")
        #expect(rig.handler.scanWatchedFolders().nextAsk == nil)

        let calls = rig.unlocker.callCount
        let response = await rig.call(.protect(path: key.path(percentEncoded: false), groups: [], content: content))
        #expect(isErrorCode(response, .usage) && rig.unlocker.callCount == calls, "refused before the prompt")
    }

    @Test func theWatchPromptCountsOnlyTheFilesThatItCanProtect() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        try rig.write(sampleContent(4), ".aws/config")
        try rig.write(sampleContent(VaultStore.maxFileSize + 1), ".aws/big")
        let locked = try rig.write(sampleContent(4), ".aws/locked")
        chmod(locked.path(percentEncoded: false), 0)
        defer { chmod(locked.path(percentEncoded: false), 0o600) }
        _ = try #require(await rig.watch(".aws"))
        #expect(rig.lastRequest?.reason == .watch(folder: "~/.aws", groups: [], plainFiles: 1, plainPaths: ["~/.aws/config"]))
    }

    @Test func protectRefusesAPathItCannotProtectBeforeThePrompt() async throws {
        let rig = try ControlRig()
        let big = try rig.write(sampleContent(VaultStore.maxFileSize + 1), "big")
        let missing = rig.root.appending(path: "missing").path(percentEncoded: false)
        #expect(isErrorCode(await rig.call(.protect(path: big.path(percentEncoded: false), groups: [], content: Data())), .usage))
        #expect(!isErrorCode(await rig.call(.protect(path: missing, groups: [], content: Data())), .denied))
        #expect(rig.unlocker.callCount == 0)
    }
}

func modificationTime(of url: URL) throws -> timespec {
    var info = stat()
    guard lstat(url.path(percentEncoded: false), &info) == 0 else { throw POSIXError(.ENOENT) }
    return info.st_mtimespec
}

func setModificationTime(of url: URL, to time: timespec) {
    let fd = open(url.path(percentEncoded: false), O_WRONLY)
    guard fd >= 0 else { return }
    var times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), time]
    futimens(fd, &times)
    close(fd)
}
