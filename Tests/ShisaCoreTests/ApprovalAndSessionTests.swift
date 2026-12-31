import Darwin
import Foundation
import Synchronization
import Testing
@testable import ShisaCore

func approvalRequest(_ files: [FileRef], _ reason: Reason, seconds: Int = 60) -> ApprovalRequest {
    ApprovalRequest(files: files, reason: reason, requestedSeconds: seconds, created: Date())
}

let credentials = FileRef(id: "9f2c41d07ab3e655", path: "~/.aws/credentials", groups: ["aws"])
let awsConfig = FileRef(id: "0a1b2c3d4e5f6071", path: "~/.aws/config", groups: ["aws"])
let kubeconfig = FileRef(id: "1122334455667788", path: "~/.kube/config")

@Suite struct PromptTextTests {
    @Test func openNamesThePath() {
        #expect(PromptText.reason(for: approvalRequest([credentials], .open))
            == "unlock ~/.aws/credentials for a program that is opening it")
    }

    @Test func longPathsShowTheBeginningAndEnd() {
        let beginning = "~/project-files/"
        let ending = "production/north-america/service-credentials.db"
        let fullPath = beginning + "some/deeply/nested/directories/" + ending
        let shortened = beginning + "…" + ending
        let file = FileRef(id: "1122334455667789", path: fullPath)
        let request = ApprovalRequest(files: [credentials], companions: Companions(files: [file], groups: ["aws"]),
                                      reason: .open, requestedSeconds: 60, created: Date())

        #expect(PromptText.reason(for: approvalRequest([file], .delete)) == "delete \(shortened)")
        #expect(PromptText.reason(for: request) == "unlock ~/.aws/credentials and \(shortened) (aws) for a program that is opening it")
        #expect(PromptText.reason(for: approvalRequest([], .protectFile(path: fullPath, groups: []))) == "protect \(shortened)")
        #expect(PromptText.reason(for: approvalRequest([], .watch(folder: fullPath, groups: [], plainFiles: 0))) == "watch \(shortened)")
        let intake = approvalRequest([], .protectNewFiles(folder: "~/project-files", paths: [fullPath, credentials.path], groups: []))
        #expect(PromptText.reason(for: intake) == "protect the new files \(shortened) and ~/.aws/credentials")

        let pathAtLimit = beginning + "x" + ending
        #expect(pathAtLimit.count == 64)
        #expect(PromptText.reason(for: approvalRequest([], .protectFile(path: pathAtLimit, groups: []))) == "protect \(pathAtLimit)")
    }

    @Test func approveNamesThePathOrTheGroup() {
        #expect(PromptText.reason(for: approvalRequest([credentials], .approve(), seconds: 600))
            == "unlock ~/.aws/credentials for 10 minutes")
        #expect(PromptText.reason(for: approvalRequest([credentials, awsConfig], .approve(), seconds: 28800))
            == "unlock 2 files (aws) for 8 hours")
        #expect(PromptText.reason(for: approvalRequest([kubeconfig, credentials], .approve(), seconds: 5400))
            == "unlock 2 files (~/.kube/config) for 1 hour 30 minutes")
    }

    static let gcpKey = FileRef(id: "2233445566778899", path: "~/.config/gcloud/key.json", groups: ["gcp"])
    static let both = FileRef(id: "33445566778899aa", path: "~/deploy/env", groups: ["aws", "deploy", "gcp"])

    @Test func openNamesHowManyCompanionsItUnlocksAndTheirGroups() {
        let one = ApprovalRequest(files: [credentials], companions: Companions(files: [awsConfig], groups: ["aws"]), reason: .open,
                                  requestedSeconds: 60, created: Date())
        #expect(PromptText.reason(for: one) == "unlock ~/.aws/credentials and ~/.aws/config (aws) for a program that is opening it")
        let several = ApprovalRequest(files: [Self.both], companions: Companions(files: [credentials, awsConfig, Self.gcpKey], groups: ["gcp", "aws"]),
                                      reason: .open, requestedSeconds: 60, created: Date())
        #expect(PromptText.reason(for: several)
            == "unlock ~/deploy/env, ~/.aws/credentials, ~/.aws/config and ~/.config/gcloud/key.json (aws, gcp) for a program that is opening it")
        let many = ApprovalRequest(files: [Self.both], companions: Companions(files: [credentials, awsConfig, Self.gcpKey, kubeconfig],
                                                                               groups: ["gcp", "aws"]),
                                   reason: .open, requestedSeconds: 60, created: Date())
        #expect(PromptText.reason(for: many) == "unlock ~/deploy/env and 4 other files (aws, gcp) for a program that is opening it")
    }

    @Test func approveAndRunCountTheAddedFiles() {
        let companions = Companions(files: [awsConfig, kubeconfig], groups: ["aws"])
        let approve = ApprovalRequest(files: [credentials], companions: companions, reason: .approve(), requestedSeconds: 3600, created: Date())
        #expect(PromptText.reason(for: approve) == "unlock ~/.aws/credentials, ~/.aws/config and ~/.kube/config (aws) for 1 hour")
        let crowded = ApprovalRequest(files: [credentials], companions: Companions(files: [awsConfig, kubeconfig, Self.gcpKey, Self.both],
                                                                                    groups: ["aws"]),
                                      reason: .approve(), requestedSeconds: 3600, created: Date())
        #expect(PromptText.reason(for: crowded) == "unlock ~/.aws/credentials and 4 other files (aws) for 1 hour")
        let run = ApprovalRequest(files: [credentials, Self.both], companions: Companions(files: [awsConfig], groups: ["aws"]),
                                  reason: .run(commandLine: ["terraform", "apply"]), requestedSeconds: 3600, created: Date())
        #expect(PromptText.reason(for: run) == "unlock 3 files (aws) for terraform")
        let mixed = ApprovalRequest(files: [Self.gcpKey, Self.both], companions: Companions(files: [credentials], groups: ["aws"]),
                                    reason: .run(commandLine: ["deploy"]), requestedSeconds: 3600, created: Date())
        #expect(PromptText.reason(for: mixed) == "unlock 3 files (gcp, aws) for deploy")
        let plain = FileRef(id: "445566778899aabb", path: "~/.netrc")
        let unrelated = ApprovalRequest(files: [plain, Self.gcpKey], companions: Companions(files: [credentials], groups: ["aws"]),
                                        reason: .approve(), requestedSeconds: 60, created: Date())
        #expect(PromptText.reason(for: unrelated) == "unlock 3 files (~/.netrc, aws) for 1 minute")
    }

    @Test func aLabelNamesTheGroupsThatEveryFileShares() {
        #expect(PromptText.reason(for: approvalRequest([credentials, Self.both], .approve(), seconds: 60)) == "unlock 2 files (aws) for 1 minute")
        #expect(PromptText.reason(for: approvalRequest([Self.both, Self.both], .approve(), seconds: 60))
            == "unlock 2 files (aws, deploy, gcp) for 1 minute")
        #expect(PromptText.reason(for: approvalRequest([Self.gcpKey, credentials], .approve(), seconds: 60))
            == "unlock 2 files (~/.config/gcloud/key.json) for 1 minute")
    }

    @Test func groupChangesNameTheGroupAndTheFileOrTheCount() {
        #expect(PromptText.reason(for: approvalRequest([credentials], .addToGroup(group: "aws")))
            == "add ~/.aws/credentials to the group aws")
        #expect(PromptText.reason(for: approvalRequest([credentials, kubeconfig], .addToGroup(group: "aws")))
            == "add 2 files to the group aws")
        #expect(PromptText.reason(for: approvalRequest([credentials], .removeFromGroup(group: "aws")))
            == "remove ~/.aws/credentials from the group aws")
        #expect(PromptText.reason(for: approvalRequest([credentials, awsConfig], .removeFromGroup(group: "aws")))
            == "remove 2 files from the group aws")
        #expect(PromptText.reason(for: approvalRequest([credentials, awsConfig, kubeconfig], .markGroup(group: "aws")))
            == "unlock the 3 files of the group aws together")
        #expect(PromptText.reason(for: approvalRequest([credentials], .markGroup(group: "aws")))
            == "unlock the files of the group aws together (it has 1 file now)")
        #expect(PromptText.reason(for: approvalRequest([], .markGroup(group: "aws")))
            == "unlock the files of the group aws together (it has no files now)")
        #expect(PromptText.reason(for: approvalRequest([credentials, awsConfig], .unmarkGroup(group: "aws")))
            == "stop unlocking the group aws together")
        #expect(PromptText.reason(for: approvalRequest([], .protectFile(path: "~/deploy/key", groups: ["gcp", "aws"])))
            == "protect ~/deploy/key and add it to the groups aws, gcp")
        #expect(PromptText.reason(for: approvalRequest([], .protectFile(path: "~/.netrc", groups: []))) == "protect ~/.netrc")
        #expect(PromptText.reason(for: approvalRequest([credentials], .undelete(groups: ["aws"])))
            == "undelete ~/.aws/credentials and put it back in the group aws")
        #expect(PromptText.reason(for: approvalRequest([credentials], .undelete(groups: []))) == "undelete ~/.aws/credentials")
        #expect(PromptText.reason(for: approvalRequest([credentials], .addToGroup(group: "a\u{202E}b")))
            == #"add ~/.aws/credentials to the group "a\u{202e}b""#)
    }

    @Test func aReimportThatBringsBackDeletedFilesNamesTheirGroups() {
        func text(_ files: [FileRef], revived: [FileRef]) -> String {
            PromptText.reason(for: approvalRequest(files, .reimport(revived: revived.map(\.id))))
        }
        let gcpKey = FileRef(id: "8899aabbccddeeff", path: "~/.config/gcloud/key.json", groups: ["gcp"])
        #expect(text([credentials], revived: [credentials])
            == "replace the protected content of ~/.aws/credentials with the file's new content and put it back in the group aws")
        #expect(text([kubeconfig], revived: [kubeconfig])
            == "replace the protected content of ~/.kube/config with the file's new content")
        #expect(text([credentials, awsConfig], revived: [credentials, awsConfig])
            == "replace the protected content of 2 files with their new content and put them back in the group aws")
        #expect(text([credentials, gcpKey], revived: [credentials, gcpKey])
            == "replace the protected content of 2 files with their new content and put them back in their groups (aws, gcp)")
        #expect(text([kubeconfig, credentials], revived: [credentials])
            == "replace the protected content of 2 files with their new content and put ~/.aws/credentials back in the group aws")
        #expect(text([kubeconfig, credentials, awsConfig], revived: [credentials, awsConfig])
            == "replace the protected content of 3 files with their new content and put 2 of them back in the group aws")
        #expect(text([kubeconfig, credentials, gcpKey], revived: [kubeconfig, credentials, gcpKey])
            == "replace the protected content of 3 files with their new content and put 2 of them back in their groups (aws, gcp)")
    }

    @Test func unprotectSaysItWritesPlainFiles() {
        #expect(PromptText.reason(for: approvalRequest([credentials], .unprotect))
            == "unprotect ~/.aws/credentials")
        #expect(PromptText.reason(for: approvalRequest([credentials, awsConfig, kubeconfig], .unprotect))
            == "unprotect 3 files")
    }

    @Test func editsSayWhatWillHappen() {
        #expect(PromptText.reason(for: approvalRequest([credentials], .update))
            == "replace the protected content of ~/.aws/credentials")
        #expect(PromptText.reason(for: approvalRequest([credentials], .reimport(revived: [])))
            == "replace the protected content of ~/.aws/credentials with the file's new content")
        #expect(PromptText.reason(for: approvalRequest([credentials], .delete)) == "delete ~/.aws/credentials")
        #expect(PromptText.reason(for: approvalRequest([credentials, kubeconfig], .reimport(revived: [])))
            == "replace the protected content of 2 files with their new content")
        #expect(PromptText.reason(for: approvalRequest([credentials], .purgeVersions))
            == "remove the old versions of ~/.aws/credentials for good")
        #expect(PromptText.reason(for: approvalRequest([credentials, kubeconfig], .purgeVersions))
            == "remove the old versions of 2 files for good")
        #expect(PromptText.reason(for: approvalRequest([credentials], .purge)) == "remove ~/.aws/credentials for good")
        #expect(PromptText.reason(for: approvalRequest([credentials, kubeconfig], .purge)) == "remove 2 deleted files for good")
    }

    @Test func runNamesTheCommand() {
        #expect(PromptText.reason(for: approvalRequest([credentials, awsConfig], .run(commandLine: ["/usr/local/bin/aws", "s3", "ls"])))
            == "unlock 2 files (aws) for aws")
        #expect(PromptText.reason(for: approvalRequest([kubeconfig], .run(commandLine: ["kubectl", "get", "pods"])))
            == "unlock 1 file (~/.kube/config) for kubectl")
        #expect(PromptText.reason(for: approvalRequest([kubeconfig, credentials], .run(commandLine: []))) == "unlock 2 files (~/.kube/config) for a command")
    }

    @Test func durations() {
        #expect(PromptText.duration(seconds: 1) == "1 second")
        #expect(PromptText.duration(seconds: 45) == "45 seconds")
        #expect(PromptText.duration(seconds: 60) == "1 minute")
        #expect(PromptText.duration(seconds: 3661) == "1 hour 1 minute 1 second")
        #expect(PromptText.duration(seconds: 0) == "0 seconds")
    }

    @Test func controlCharactersCannotReshapeThePrompt() {
        let sneaky = FileRef(id: "9f2c41d07ab3e655", path: "~/a\nshisad is trying to update\u{202E}txt")
        #expect(PromptText.reason(for: approvalRequest([sneaky], .open))
            == "unlock ~/a?shisad is trying to update?txt for a program that is opening it")
    }

    @Test func retryNotice() {
        #expect(PromptText.retryNotice(windowSeconds: 60) == "Approved. Run the command again within 60 s.")
    }
}

final class RecordingReporter: EventReporter {
    private let recorded = Mutex<[EventDraft]>([])

    func report(_ draft: EventDraft) {
        recorded.withLock { $0.append(draft) }
    }

    var drafts: [EventDraft] { recorded.withLock { $0 } }
}

@Suite struct RetryNotificationTests {
    @Test(arguments: [1, 3600])
    func openRespectsApprovalLimit(_ maximum: Int) throws {
        let settings = GateSettings(config: Config(windowSeconds: 90, maxApproveSeconds: maximum))
        let fixture = try GateFixture(settings: settings, accessSeconds: maximum == 1 ? nil : 4000)
        let entry = fixture.ref(fixture.entries[0])
        #expect(fixture.gate.open(entry, callerUID: getuid()) == .granted)
        let request = try #require(fixture.approver.requests.withLock { $0.first })
        #expect(request.maximumSeconds == maximum)
        #expect(request.requestedSeconds == min(90, maximum))
        #expect(fixture.lines(.approved).first?["seconds"] == .number(Double(maximum)))
    }

    @Test func retryApprovalNotifiesOnce() async throws {
        let reporter = RecordingReporter()
        let fixture = try GateFixture(step: .after(0.1, .approved), settings: GateSettings(mode: .retry, hold: 2, window: 60),
                                      events: reporter, accessSeconds: 7)
        let before = Date()
        let entry = fixture.ref(fixture.entries[0])
        #expect(fixture.gate.open(entry, callerUID: getuid()) == .refused(.awaitingApproval))
        var decision = GateDecision.refused(.awaitingApproval)
        let deadline = Date().addingTimeInterval(5)
        while decision == .refused(.awaitingApproval) || reporter.drafts.isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
            decision = fixture.gate.open(entry, callerUID: getuid())
        }
        #expect(decision == .granted)
        let grant = try #require(fixture.grants.info(entry.id))
        #expect(grant.until >= before.addingTimeInterval(7))
        #expect(grant.until <= Date().addingTimeInterval(7))
        #expect(fixture.lines(.approved).first?["seconds"] == .number(7))
        #expect(reporter.drafts == [.approvedForRetry(entry, windowSeconds: 7)])
        #expect(reporter.drafts.first?.detail == "Approved. Run the command again within 7 s.")
        #expect(reporter.drafts.first?.title == entry.path)
    }

    @Test func holdModeAndDenialDoNotNotify() async throws {
        let reporter = RecordingReporter()
        let hold = try GateFixture(settings: GateSettings(mode: .hold, hold: 2, window: 5), events: reporter)
        #expect(await hold.gate.openOnWorker(hold.ref(hold.entries[0]), callerUID: getuid()) == .granted)
        let denied = try GateFixture(step: .deny, settings: GateSettings(mode: .retry, hold: 2, window: 5), events: reporter)
        #expect(denied.gate.open(denied.ref(denied.entries[0]), callerUID: getuid()) == .refused(.awaitingApproval))
        try await Task.sleep(for: .milliseconds(300))
        #expect(reporter.drafts.isEmpty)
    }
}

@Suite struct SessionEventTests {
    func table(_ home: TempHome) throws -> (GrantTable, AuditLog, SessionEventHandler) {
        let grants = GrantTable()
        let audit = AuditLog(url: home.paths.auditLog)
        let until = Date().addingTimeInterval(600)
        grants.add(fileID: "open", plaintext: try SecureBytes(count: 4), source: .open, expiry: .at(until))
        grants.add(fileID: "approve", plaintext: try SecureBytes(count: 4), source: .approve, expiry: .at(until))
        grants.add(fileID: "approveKeepOnLock", plaintext: try SecureBytes(count: 4), source: .approve,
                   expiry: .at(until), endOnLock: false)
        grants.add(fileID: "run", plaintext: try SecureBytes(count: 4), source: .run, expiry: .lease(id: UUID(), cap: until))
        grants.add(fileID: "runEndOnLock", plaintext: try SecureBytes(count: 4), source: .run,
                   expiry: .lease(id: UUID(), cap: until), endOnLock: true)
        let handler = SessionEventHandler(grants: grants, audit: audit) { "~/\($0)" }
        return (grants, audit, handler)
    }

    @Test(arguments: SessionEvent.allCases)
    func eventAppliesEachGrantLockPolicy(event: SessionEvent) throws {
        let home = try TempHome()
        let (grants, audit, handler) = try table(home)
        let plaintext = try #require(grants.liveGrant("open"))
        let ended = handler.handle(event)
        #expect(Set(ended.map(\.fileID)) == ["open", "approve", "runEndOnLock"])
        #expect(plaintext.wiped)
        #expect(grants.liveGrants().map(\.fileID) == ["approveKeepOnLock", "run"])
        let lines = AuditLog.entries(at: audit.url)
        #expect(lines.count == 3)
        #expect(lines.allSatisfy { $0["event"] == .string("grant_end") && $0["reason"] == .string(event.rawValue) })
        let files = lines.compactMap { line -> String? in
            guard case .string(let file)? = line["file"] else { return nil }
            return file
        }
        #expect(Set(files) == ["~/open", "~/approve", "~/runEndOnLock"])
    }

    @Test func secondEventEndsNothingMore() throws {
        let home = try TempHome()
        let (_, audit, handler) = try table(home)
        handler.handle(.screenLock)
        #expect(handler.handle(.sleep).isEmpty)
        #expect(handler.handle(.userSwitch).isEmpty)
        #expect(AuditLog.entries(at: audit.url).count == 3)
    }

    @Test func eachEventHasItsOwnAuditReason() {
        #expect(SessionEvent.allCases.map(\.rawValue) == ["screen_lock", "sleep", "user_switch"])
    }
}

@Suite struct WatchPromptTextTests {
    @Test func theWatchPromptSaysWhatItProtectsAndGroups() {
        func text(_ protected: [FileRef], groups: [String], plain: Int) -> String {
            PromptText.reason(for: approvalRequest(protected, .watch(folder: "~/deploy", groups: groups, plainFiles: plain)))
        }
        #expect(text([], groups: [], plain: 0) == "watch ~/deploy")
        #expect(text([], groups: [], plain: 1) == "watch ~/deploy and protect its 1 file")
        #expect(text([], groups: ["aws"], plain: 3) == "watch ~/deploy, protect its 3 files and put them in the group aws")
        #expect(text([credentials], groups: ["aws"], plain: 0) == "watch ~/deploy and put its 1 protected file in the group aws")
        #expect(text([credentials, awsConfig], groups: ["aws"], plain: 2)
            == "watch ~/deploy, protect its 2 files and put them and its 2 protected files in the group aws")
        #expect(text([], groups: ["dev", "ops"], plain: 0) == "watch ~/deploy with the groups dev, ops")
    }

    @Test func theIntakePromptNamesUpToThreeFilesThenACount() {
        func text(_ count: Int, groups: [String] = ["aws"]) -> String {
            let paths = (1...count).map { "~/.aws/f\($0)" }
            return PromptText.reason(for: approvalRequest([], .protectNewFiles(folder: "~/.aws", paths: paths, groups: groups)))
        }
        #expect(text(1) == "protect the new file ~/.aws/f1 and add it to the group aws")
        #expect(text(1, groups: []) == "protect the new file ~/.aws/f1")
        #expect(text(3) == "protect the new files ~/.aws/f1, ~/.aws/f2 and ~/.aws/f3 and add them to the group aws")
        #expect(text(5, groups: ["gcp", "aws"]) == "protect 5 new files in ~/.aws and add them to the groups aws, gcp")
    }

    @Test func theNoticeOfARefusalGivesTheFix() {
        #expect(FolderNotice.notProtected(["~/.aws/notes"], in: "~/.aws")
            == "Shisa did not protect notes in ~/.aws. It stays a plain file. To protect it, run `shisa protect ~/.aws/notes`.")
        #expect(FolderNotice.notProtected(["~/.aws/a", "~/.aws/b"], in: "~/.aws")
            == "Shisa did not protect 2 new files in ~/.aws. They stay plain files. `shisa status` lists them.")
    }
}
