import CryptoKit
import Darwin
import Foundation
import Testing
@testable import ShisaCore

@Suite struct FolderStoreTests {
    let fixture: VaultFixture

    init() throws {
        fixture = try VaultFixture()
    }

    var aws: URL { fixture.home.url.appending(path: ".aws", directoryHint: .isDirectory) }

    @Test func addAndRemoveAFolder() throws {
        let folder = try fixture.store().protectFolder(aws, groups: ["aws"])
        #expect(folder.path == "~/.aws")
        #expect(folder.groups == ["aws"])
        #expect(VaultID.isValid(folder.id))
        #expect(try fixture.vault.reopen().catalog().folders == [folder])
        #expect(throws: VaultStoreError.alreadyWatched("~/.aws")) { try fixture.store().protectFolder(aws) }
        #expect(try fixture.store().removeFolder(path: "~/.aws") == folder)
        #expect(try fixture.database.catalog().folders.isEmpty)
        #expect(throws: VaultStoreError.notWatched("~/.aws")) { try fixture.store().removeFolder(path: "~/.aws") }
    }

    @Test func refusesFoldersItMustNotWatch() throws {
        let store = fixture.store()
        #expect(throws: VaultStoreError.folderNotAllowed("~")) { try store.protectFolder(fixture.home.url) }
        #expect(throws: VaultStoreError.folderNotAllowed("/")) { try store.protectFolder(URL(filePath: "/")) }
        for directory in [fixture.paths.supportDirectory, fixture.paths.eventIDDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            #expect(throws: VaultStoreError.folderNotAllowed(fixture.paths.tildePath(directory))) {
                try store.protectFolder(directory)
            }
        }
        try FileManager.default.createDirectory(at: fixture.paths.mountPoint.appending(path: "x"), withIntermediateDirectories: true)
        #expect(throws: VaultStoreError.self) { try store.protectFolder(fixture.paths.mountPoint.appending(path: "x")) }
        #expect(throws: VaultStoreError.notFolder("~/.aws/credentials")) { try store.protectFolder(fixture.target) }
        let link = fixture.home.url.appending(path: "aws-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: aws)
        #expect(throws: VaultStoreError.folderIsLink("~/aws-link")) { try store.protectFolder(link) }
        #expect(throws: FileIOError.self) { try store.protectFolder(fixture.home.url.appending(path: "nowhere")) }
        #expect(try fixture.database.catalog().folders.isEmpty)
    }

    @Test func nestedFoldersCanBothBeWatched() throws {
        let inner = aws.appending(path: "sso", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        _ = try fixture.store().protectFolder(aws)
        _ = try fixture.store().protectFolder(inner)
        #expect(try fixture.database.catalog().folders.map(\.path) == ["~/.aws", "~/.aws/sso"])
    }

    @Test func aFolderRowWithABadMACIsAbsentAndReported() throws {
        let kept = try fixture.store().protectFolder(aws)
        let other = fixture.home.url.appending(path: ".kube", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let changed = try fixture.store().protectFolder(other)
        let connection = try SQLiteConnection(url: fixture.paths.databaseFile, mode: .readWrite)
        _ = try connection.run("UPDATE folders SET added = added + 1 WHERE id = ?", [.text(changed.id)])
        let reopened = try fixture.vault.reopen()
        #expect(try reopened.catalog().folders == [kept])
        #expect(fixture.vault.integrity.all == [IntegrityFailure(table: "folders", key: changed.id)])
    }
}

@Suite struct FolderRulesTests {
    @Test(arguments: [".DS_Store", "._config", ".config.shisa-link-abc", ".x.shisa-unprotect-1", "config~", ".config.swp",
                      ".config.swx", "#config#", ".#config"])
    func ignoredNames(_ name: String) {
        #expect(FolderRules.isIgnored(name: name))
    }

    @Test(arguments: [".env", "config", "credentials", "#notes", "a#", "id_ed25519", "swp", "x.shisa"])
    func candidateNames(_ name: String) {
        #expect(!FolderRules.isIgnored(name: name))
    }

    @Test func candidatesAreRegularFilesDirectlyInTheFolder() throws {
        let home = try TempHome()
        let folder = home.url.appending(path: "f", directoryHint: .isDirectory)
        try writeFile(Data("a".utf8), at: folder.appending(path: ".env"))
        try writeFile(Data("b".utf8), at: folder.appending(path: "config"))
        try writeFile(Data("c".utf8), at: folder.appending(path: "config~"))
        try writeFile(Data("d".utf8), at: folder.appending(path: "sub/inner"))
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "link"), withDestinationURL: folder.appending(path: "config"))
        #expect(mkfifo(folder.appending(path: "pipe").path(percentEncoded: false), 0o600) == 0)
        #expect(try FolderRules.candidates(in: folder).map(\.name) == [".env", "config"])
        #expect(try FolderRules.candidates(in: folder)[0].stamp.size == 1)
        #expect(throws: (any Error).self) { try FolderRules.candidates(in: home.url.appending(path: "missing")) }
    }

    @Test func parentOfAPath() {
        #expect(FolderRules.parent(of: "~/.aws/config") == "~/.aws")
        #expect(FolderRules.parent(of: "~/config") == "~")
        #expect(FolderRules.parent(of: "/etc/hosts") == "/etc")
        #expect(FolderRules.parent(of: "/x") == "/")
    }

    @Test func quietPeriodNeedsTwoQuietSecondsAndAnUnchangedLook() {
        var state = FolderIntakeState()
        let now = Date(timeIntervalSince1970: 1_000)
        let result1 = state.isSettled("~/a/x", FileStamp(size: 1, modified: 999), now: now)
        #expect(!result1)
        let result2 = state.isSettled("~/a/x", FileStamp(size: 1, modified: 999), now: now.addingTimeInterval(1))
        #expect(result2)
        let result3 = state.isSettled("~/a/y", FileStamp(size: 1, modified: 990), now: now)
        #expect(result3)
        let result4 = state.isSettled("~/a/y", FileStamp(size: 2, modified: 990), now: now)
        #expect(!result4, "the size changed since the last look")
        let result5 = state.isSettled("~/a/y", FileStamp(size: 2, modified: 990), now: now)
        #expect(result5)
    }

    @Test func aSkipIsReportedOnceUntilTheFileChangesOrIsFixed() {
        var state = FolderIntakeState()
        let stamp = FileStamp(size: 5, modified: 10)
        let changed = FileStamp(size: 6, modified: 10)
        let skip = FolderSkip(path: "~/a/x", reason: .tooLarge, detail: "")
        let result6 = state.recordSkip(skip, stamp)
        #expect(result6)
        let result7 = state.recordSkip(skip, stamp)
        #expect(!result7)
        let result8 = state.recordSkip(skip, changed)
        #expect(result8)
        state.taken("~/a/x")
        let result9 = state.recordSkip(skip, changed)
        #expect(result9)
        state.retain([], in: "~/a")
        let result10 = state.recordSkip(skip, changed)
        #expect(result10)
        state.retainFolders(["~/b"])
        let result11 = state.recordSkip(skip, changed)
        #expect(result11)
        state.retain([], in: "~/b")
        let result12 = state.recordSkip(skip, changed)
        #expect(!result12)
    }

    @Test func currentSkipsLastUntilTheFileIsTakenInRemovedOrItsFolderUnwatched() {
        var state = FolderIntakeState()
        let stamp = FileStamp(size: 5, modified: 10)
        let big = FolderSkip(path: "~/a/big", reason: .tooLarge, detail: "")
        let locked = FolderSkip(path: "~/a/locked", reason: .unreadable, detail: "")
        let other = FolderSkip(path: "~/b/odd", reason: .failed, detail: "boom")
        for skip in [locked, other, big] { _ = state.recordSkip(skip, stamp) }
        #expect(state.skips == [big, locked, other])
        _ = state.recordSkip(big, stamp)
        #expect(state.skips == [big, locked, other], "a skip seen again is listed once")
        state.taken("~/a/locked")
        #expect(state.skips == [big, other])
        state.retain(["~/a/locked"], in: "~/a")
        #expect(state.skips == [other])
        state.retainFolders(["~/a"])
        #expect(state.skips.isEmpty)
    }

    @Test func noticesNameTheFileButNotItsContent() {
        #expect(FolderNotice.protected("~/.aws/config") == "Protected config. Programs now need your approval to read it.")
        #expect(FolderNotice.skipped(FolderSkip(path: "~/.aws/big", reason: .tooLarge, detail: "")).contains("larger than 2 MB"))
    }

    @Test func openStatusRequiresMissingFolders() throws {
        let report = StatusReport(mounted: true, gateMode: .hold, grants: [], problems: [])
        let data = try ControlCoding.encode(report)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object.removeValue(forKey: "missingFolders") as? [String] == [])
        let incomplete = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: (any Error).self) { try ControlCoding.decode(StatusReport.self, from: incomplete) }
    }
}
