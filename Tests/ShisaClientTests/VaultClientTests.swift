import Darwin
import Foundation
import ShisaCore
import Testing
@testable import ShisaClient

@Suite struct VaultClientTests {
    let fixture: ClientFixture

    init() throws {
        fixture = try ClientFixture()
    }

    @Test func protectSendsTheContentAndNamesWhatHappened() throws {
        let url = try fixture.file("key")
        let cases: [([ListItem], ProtectedFile.Kind, String)] = [
            ([], .new, "Protected ~/key (6 bytes) as file 3f9a0c1d2e4b5a67."),
            ([Sample.item("~/key")], .reimported, "Re-imported ~/key (6 bytes)"),
            ([Sample.item("~/key", state: .deleted)], .undeleted, "Undeleted file 3f9a0c1d2e4b5a67 and protected ~/key"),
        ]
        for (items, kind, line) in cases {
            let daemon = FakeDaemon(catalog: Catalog(items: items)) { _ in .entry(Sample.entry("~/key")) }
            let result = try fixture.client(daemon).protect(url, groups: ["aws"])
            guard case .file(let file) = result.value else { throw ClientError.failure("not a file") }
            #expect(file.kind == kind)
            #expect(result.lines.first?.hasPrefix(line) == true, "\(result.lines)")
            #expect(result.lines.contains { $0.hasPrefix("The groups of the file did not change") } == (kind != .new))
            #expect(daemon.changes == [.protect(path: url.path(percentEncoded: false), groups: ["aws"], content: Data("secret".utf8))])
            #expect(daemon.closes.withLock { $0 } == 1)
        }
    }

    @Test func protectOfAFolderWatchesIt() throws {
        let folder = VaultFolder(id: "bb11cc22dd33ee44", path: "~/.aws", added: Sample.date)
        let daemon = FakeDaemon { _ in .folder(FolderReport(folder: folder, protected: [], skipped: [])) }
        let result = try fixture.client(daemon).protect(fixture.home)
        guard case .folder(let report) = result.value else { throw ClientError.failure("not a folder") }
        #expect(report.folder == folder)
        #expect(result.lines == FolderText.protectLines(report))
    }

    @Test func aFileThatCannotBeReadSendsNothing() throws {
        let daemon = FakeDaemon()
        let client = fixture.client(daemon)
        #expect(throws: ClientError.notFound("~/missing: No such file or directory")) { try client.protectFile(client.url("~/missing")) }
        #expect(throws: ClientError.self) { try client.update(client.url("~/key"), from: client.url("~/missing")) }
        #expect(daemon.sent.isEmpty)
    }

    @Test func anUnreadableOversizedFileIsRejectedForItsSize() throws {
        let url = try fixture.file("big")
        try Data(count: 2_000_001).write(to: url)
        let path = url.path(percentEncoded: false)
        try #require(chmod(path, 0) == 0)
        defer { chmod(path, 0o600) }

        let daemon = FakeDaemon()
        let client = fixture.client(daemon)
        let error = ClientError.usage("~/big is larger than 2 MB")
        #expect(throws: error) { try client.protectFile(url) }
        #expect(throws: error) { try client.update(client.url("~/key"), from: url) }
        #expect(daemon.sent.isEmpty)
    }

    @Test func theErrorOfTheDaemonIsTheClientError() throws {
        let daemon = FakeDaemon { _ in .error(code: .denied, message: "refused") }
        #expect(throws: ClientError.denied("refused")) { try fixture.client(daemon).lock() }
        #expect(daemon.closes.withLock { $0 } == 1)
    }

    @Test func approveNamesTheFiles() throws {
        let until = Date().addingTimeInterval(600)
        let daemon = FakeDaemon(catalog: Catalog(items: [Sample.item("~/key")])) { _ in
            .granted([GrantInfo(fileID: "3f9a0c1d2e4b5a67", source: .approve, until: until, leaseID: nil, endOnLock: false)])
        }
        let client = fixture.client(daemon)
        let result = try client.approve(VaultClient.selection([client.url("~/key")], groups: ["aws"]), seconds: 600, endOnLock: false)
        #expect(daemon.changes == [.approve(
            selection: FileSelection(paths: [client.url("~/key").path(percentEncoded: false)], groups: ["aws"]), seconds: 600, endOnLock: false)])
        #expect(result.lines.first?.hasPrefix("Approved ~/key until ") == true)
    }

    @Test func unprotectNamesTheFoldersItStoppedWatching() throws {
        let folder = VaultFolder(id: "bb11cc22dd33ee44", path: "~/.aws", added: Sample.date)
        let daemon = FakeDaemon(catalog: Catalog(folders: [folder])) { _ in .unprotected([]) }
        let client = fixture.client(daemon)
        let result = try client.unprotect([client.url("~/.aws")])
        #expect(result.value.stoppedFolders == [folder])
        #expect(result.lines == ["Stopped watching ~/.aws"])
    }

    @Test func onlyDeletedFilesCanBePurged() throws {
        let deleted = Sample.item("~/old", id: "1111111111111111", state: .deleted)
        let daemon = FakeDaemon(catalog: Catalog(items: [Sample.item("~/key"), deleted])) { _ in .purged([deleted.entry]) }
        let client = fixture.client(daemon)
        #expect(throws: ClientError.notFound("file 2222222222222222 is not in the vault")) { try client.purgeableFiles(ids: ["2222222222222222"]) }
        #expect(throws: ClientError.conflict("file 3f9a0c1d2e4b5a67 is not a deleted file; only deleted files can be purged")) {
            try client.purgeableFiles(ids: ["3f9a0c1d2e4b5a67"])
        }
        #expect(try client.purgeableFiles(ids: ["1111111111111111"]) == [deleted.entry])
        let all = try client.purgeableFiles(allDeleted: true)
        #expect(all == [deleted.entry])
        #expect(daemon.changes.isEmpty, "nothing is removed before the person agrees")
        #expect(try client.purge(all).lines == ["Purged file 1111111111111111 (~/old)."])
        #expect(daemon.changes == [.purge(fileIDs: ["1111111111111111"], allDeleted: false)])
    }

    @Test func aPurgeOfNothingAsksTheDaemonForNothing() throws {
        let daemon = FakeDaemon(catalog: Catalog(items: [Sample.item("~/key")]))
        let client = fixture.client(daemon)
        #expect(try client.purge([]).lines == ["No deleted files to purge."])
        #expect(try client.purgeVersions(client.filesWithOldVersions()).lines == ["No old versions to purge."])
        #expect(daemon.changes.isEmpty)
    }

    @Test func purgeOfOldVersionsCountsThem() throws {
        let item = Sample.item("~/key", versions: 2)
        let daemon = FakeDaemon(catalog: Catalog(items: [item])) { _ in .purgedVersions(item.versions) }
        let client = fixture.client(daemon)
        let chosen = try client.filesWithOldVersions()
        #expect(chosen == [item])
        #expect(try client.purgeVersions(chosen).lines == ["Purged 2 old versions of file 3f9a0c1d2e4b5a67 (~/key)."])
    }

    @Test func theRecoveryKeyIsNotInTheLines() throws {
        let daemon = FakeDaemon { _ in .initialized(recoveryKey: "SHRK-2-TEST") }
        let result = try fixture.client(daemon).initialize()
        #expect(result.value.recoveryKey == "SHRK-2-TEST")
        #expect(!result.lines.joined().contains("SHRK"))
        #expect(daemon.sent == [.initialize(replaceKeys: false)])
    }

    @Test func groupChangesSendTheGroupAndThePaths() throws {
        let report = GroupReport(group: GroupInfo(name: "aws", unlockTogether: true, files: 1), changed: ["~/key"])
        let daemon = FakeDaemon { _ in .group(report) }
        let client = fixture.client(daemon)
        let url = client.url("~/key")
        let path = url.path(percentEncoded: false)
        #expect(try client.addToGroup("aws", [url]).lines.first == "Added 1 file to the group aws:")
        #expect(try client.removeFromGroup("aws", [url]).lines.first == "Removed 1 file from the group aws:")
        #expect(try client.setGroup("aws", unlockTogether: true).lines.first?.hasPrefix("The group aws unlocks together") == true)
        #expect(daemon.sent == [.groupAdd(group: "aws", paths: [path]), .groupRemove(group: "aws", paths: [path]),
                                .groupSet(group: "aws", unlockTogether: true)])
    }

    @Test func theCallsRunOffTheMainActor() async throws {
        let client = fixture.client(FakeDaemon())
        let lines = try await Task.detached { try client.lock().lines }.value
        #expect(lines == ["All approvals ended."])
    }
}

@Suite struct HoldReasonsTests {
    @Test func aReasonRefusesTheUpgradeAndIsNamed() {
        #expect(throws: Never.self) { try HoldReasons.check([]) }
        do {
            try HoldReasons.check(["a test session is live", "a second reason"])
            Issue.record("a hold reason did not refuse the upgrade")
        } catch {
            let message = (error as? ClientError)?.message ?? ""
            #expect(message.contains("a test session is live; a second reason"))
            #expect(message.contains("Nothing was installed"))
        }
    }
}

@Suite struct ClosedVaultTests {
    @Test(arguments: [RuntimeChecks.keychainAccessDenied, RuntimeChecks.enclaveUnavailable, RuntimeChecks.keychainUnavailable])
    func statusPreservesNativeAdviceForClosedVault(check: RuntimeCheck) throws {
        var report = StatusReport(closed: .closed(check))
        report.nativeCheck = check
        let response = ControlResponse.status(report)
        let daemon = FakeDaemon { _ in response }
        let client = VaultClient(paths: try ClientFixture().paths, connect: { daemon })
        let failure = try #require(throws: ClientError.self) { try client.status() }
        let fix = try #require(check.fix)
        #expect(failure.message.contains(fix))
        #expect(failure.check == check.result.reference)
        #expect(try client.status(includingClosed: true).lines.first?.contains(fix) == true)
        let portable = try ControlCoding.encode(response)
        #expect(!String(decoding: portable, as: UTF8.self).contains(fix))
    }

    @Test func theReportComesInEachStateAndStatusThrowsTheReason() throws {
        let vault = VaultStatus.none
        let daemon = FakeDaemon { _ in .status(StatusReport(closed: vault)) }
        let client = VaultClient(paths: try ClientFixture().paths, connect: { daemon })
        #expect(try client.daemonReport().vault == vault)
        #expect(try client.status(includingClosed: true).value.report.vault == vault)
        #expect(throws: ClientError.notFound("No vault exists. Run `shisa init`.")) { try client.status() }
        #expect(throws: ClientError.daemonNotRunning) {
            try VaultClient(paths: client.paths, connect: { throw ClientError.daemonNotRunning }).daemonReport()
        }
    }

    @Test func eventsSubscribesWithTheLastID() throws {
        let daemon = FakeDaemon { _ in .subscribed }
        _ = try VaultClient(paths: try ClientFixture().paths, connect: { daemon }).events(after: 7)
        #expect(daemon.sent == [.subscribe(after: 7)])
    }
}
