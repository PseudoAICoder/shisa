import Foundation
import Testing
import ShisaCore

struct ApprovalPresentationTests {
    private static let first = FileRef(id: "a", path: "~/.aws/credentials")
    private static let related = [
        FileRef(id: "b", path: "~/.aws/config"),
        FileRef(id: "c", path: "~/second/config"),
        FileRef(id: "d", path: "~/third/config"),
        FileRef(id: "e", path: "~/fourth/config")
    ]

    private func presentation(_ reason: Reason, files: [FileRef] = [ApprovalPresentationTests.first], companions: Companions = .none,
                              seconds: Int = 3661, foldersToUnwatch: [String]? = nil) -> ApprovalPresentation {
        ApprovalPresentation(request: ApprovalRequest(files: files, companions: companions, reason: reason, requestedSeconds: seconds,
                                                      created: Date(), foldersToUnwatch: foldersToUnwatch))
    }

    @Test(arguments: [Reason.open, .approve(), .run(commandLine: ["/private/tools/aws", "--token", "secret-argument"])])
    func accessShowsEveryFileAndItsScope(_ reason: Reason) {
        let companions = Companions(files: Self.related, groups: ["ops", "aws"])
        let presentation = presentation(reason, companions: companions)
        #expect(presentation.title.contains("5 files"))
        if case .run = reason {
            #expect(presentation.detail.contains("1 hour 1 minute 1 second"))
            #expect(presentation.accessSeconds == nil)
        } else if case .approve = reason {
            #expect(presentation.accessSeconds == 3661)
            #expect(presentation.maximumSeconds == Config.maxCapSeconds)
        } else {
            #expect(presentation.accessSeconds == 900)
        }
        #expect(presentation.warning?.contains("Any program running under your account") == true)
        #expect(presentation.sections.first { $0.title == "Requested files" }?.rows == [Self.first.path])
        #expect(presentation.sections.first { $0.title == "Also unlocked" }?.rows == Self.related.map(\.path))
        #expect(presentation.sections.first { $0.title == "Groups that unlock these files" }?.rows == ["aws", "ops"])
        #expect(!presentation.destructive)
        if case .run = reason {
            #expect(presentation.sections.first?.rows == ["aws"])
            #expect(presentation.detail.contains("until the command ends"))
            #expect(!presentation.sections.flatMap(\.rows).contains { $0.contains("secret-argument") || $0.contains("/private/tools") })
        }
    }

    @Test func accessTimeUsesTheRequestAndRespectsTheConfiguredLimit() {
        #expect(presentation(.open, seconds: 1).accessSeconds == 1)
        let configured = ApprovalRequest(files: [Self.first], reason: .open, requestedSeconds: 90,
                                         created: Date(), maximumSeconds: 3600)
        #expect(ApprovalPresentation(request: configured).maximumSeconds == 3600)
        #expect(ApprovalPresentation(request: configured).accessSeconds == 90)
        #expect(PromptText.timeBreakdown(seconds: 90) == "0h 1m 30s")
        let open = ApprovalRequest(files: [Self.first], reason: .open, requestedSeconds: 60, created: Date())
        #expect(PromptText.reason(for: open, accessSeconds: 1).hasSuffix("for 1 second"))
        #expect(presentation(.approve(), seconds: 75).accessSeconds == 75)
        #expect(presentation(.unprotect).accessSeconds == nil)
        let request = ApprovalRequest(files: [Self.first], reason: .approve(), requestedSeconds: 60,
                                      created: Date(), maximumSeconds: 30)
        let dialog = ApprovalPresentation(request: request)
        #expect(dialog.maximumSeconds == 30)
        #expect(dialog.accessSeconds == 30)
        #expect(PromptText.reason(for: request, accessSeconds: 15).hasSuffix("for 15 seconds"))
    }

    @Test(arguments: [true, false])
    func approvalShowsLockPolicy(_ endOnLock: Bool) {
        let dialog = presentation(.run(commandLine: ["aws"], endOnLock: endOnLock))
        let policy = endOnLock ? "Access ends" : "Access continues"
        let expected = "\(policy) if the screen locks, the Mac sleeps, or you switch users."
        #expect(dialog.detail.contains(expected))
        #expect(presentation(.approve(endOnLock: endOnLock)).detail.contains(expected))
    }

    @Test func accessKeepsFullPathsAndCleansUntrustedValues() {
        let basename = String(repeating: "credential", count: 16)
        let file = FileRef(id: "a", path: "~/\(basename)\n\u{202E}\u{2028}")
        let companions = Companions(groups: ["team\u{2066}"])
        let presentation = presentation(.run(commandLine: ["../folder/tool\n", "secret"]), files: [file], companions: companions)
        #expect(presentation.sections.flatMap(\.rows) == ["tool?", "~/\(basename)???", #""team\u{2066}""#])
    }

    @Test func unprotectShowsTheFilesAndWatchesThatEnd() {
        let presentation = presentation(.unprotect, foldersToUnwatch: ["~/.aws"])
        #expect(presentation.sections.flatMap(\.rows) == [Self.first.path, "~/.aws"])
        #expect(presentation.detail.contains("also stops watching"))
        #expect(presentation.warning?.contains("no longer require Shisa approval") == true)
        #expect(!presentation.destructive)
    }

    @Test(arguments: [Reason.update, .delete, .purge, .purgeVersions, .undelete(groups: [])])
    func fileChangesShowAffectedPaths(_ reason: Reason) {
        let presentation = presentation(reason)
        #expect(presentation.title.hasSuffix("?"))
        #expect(presentation.title.contains("this"))
        #expect(presentation.sections.flatMap(\.rows) == [Self.first.path])
        #expect(presentation.destructive == (reason == .purge || reason == .purgeVersions))
        #expect((presentation.warning != nil) == presentation.destructive)
    }

    @Test func reimportListsRestoredFilesAndTheirGroups() {
        let restored = FileRef(id: "deleted", path: "~/.aws/old", groups: ["ops", "aws"])
        let presentation = presentation(.reimport(revived: [restored.id]), files: [Self.first, restored])
        #expect(presentation.title.contains("2 files"))
        #expect(presentation.sections.map(\.rows) == [[Self.first.path], [restored.path], ["aws", "ops"]])
    }

    @Test(arguments: [Reason.addToGroup(group: "aws"), .removeFromGroup(group: "aws"), .deleteGroup(group: "aws"),
                      .markGroup(group: "aws"), .unmarkGroup(group: "aws"), .undelete(groups: ["aws"])])
    func groupChangesShowTheGroupAndFiles(_ reason: Reason) {
        let presentation = presentation(reason)
        #expect(Set(presentation.sections.flatMap(\.rows)) == Set(["aws", Self.first.path]))
        #expect(!presentation.destructive)
    }

    @Test func groupDeletionShowsDeletedFilesAndWatchedFolders() {
        let presentation = presentation(.deleteGroup(group: "aws", deletedFiles: ["~/.aws/old"], folders: ["~/.aws"]))
        #expect(presentation.sections.map(\.rows) == [["aws"], [Self.first.path], ["~/.aws/old"], ["~/.aws"]])
    }

    @Test func protectionShowsPathsBeforeTheFilesHaveIDs() {
        let single = presentation(.protectFile(path: "~/deploy/a", groups: ["ops"]), files: [])
        #expect(single.title == "Protect this file?")
        #expect(single.sections.map(\.rows) == [["~/deploy/a"], ["ops"]])
        let intake = presentation(.protectNewFiles(folder: "~/deploy", paths: ["~/deploy/a", "~/deploy/b"], groups: ["ops"]), files: [])
        #expect(intake.title.contains("2 new files"))
        #expect(intake.sections.map(\.rows) == [["~/deploy"], ["~/deploy/a", "~/deploy/b"], ["ops"]])
    }

    @Test func watchDistinguishesPlainAndProtectedFiles() {
        let watch = presentation(.watch(folder: "~/.aws", groups: ["aws"], plainFiles: 1, plainPaths: ["~/.aws/config"]))
        #expect(watch.sections.map(\.rows) == [["~/.aws"], ["~/.aws/config"], [Self.first.path], ["aws"]])
        #expect(watch.detail.contains("1 plain file"))
        let oldWatch = presentation(.watch(folder: "~/.aws", groups: [], plainFiles: 2), files: [])
        #expect(oldWatch.detail.contains("2 plain files"))
        #expect(oldWatch.sections.map(\.rows) == [["~/.aws"]])
    }

    @Test func emptyVaultReplacementWarnsAboutTheRecoveryKey() {
        let presentation = presentation(.replaceEmptyVault, files: [])
        #expect(presentation.sections.isEmpty)
        #expect(presentation.destructive)
        #expect(presentation.warning?.contains("current recovery key stops working") == true)
    }

    @Test func epochShowsTheReasonAndOutcome() {
        let presentation = ApprovalPresentation.epoch(reason: "move the vault’s 2 files to the new device key")
        #expect(presentation.title.hasSuffix("?"))
        #expect(presentation.detail.contains("move the vault’s 2 files to the new device key"))
        #expect(presentation.detail.contains("The vault opens after approval."))
        #expect(!presentation.destructive)
    }
}
