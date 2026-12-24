import ArgumentParser
import Foundation
import ShisaCore
import Testing
@testable import ShisaClient
@testable import shisa

@Suite struct RemoveCommandParsingTests {
    @Test func deleteAndUndeleteParse() throws {
        for removed in ["link", "unlink", "add", "restore"] {
            #expect(throws: (any Error).self) { try Shisa.parseAsRoot([removed, "~/.aws/credentials"]) }
        }
        #expect(try Shisa.parseAsRoot(["delete", "9f2c41d07ab3e655"]) is DeleteCommand)
        #expect(try Shisa.parseAsRoot(["delete", "--id", "9f2c41d07ab3e655"]) is DeleteCommand)
        for args in [[], ["--id", "bad"], ["key", "--id", "9f2c41d07ab3e655"]] {
            #expect(throws: (any Error).self) { try Shisa.parseAsRoot(["delete"] + args) }
        }
        #expect(try Shisa.parseAsRoot(["undelete", "9f2c41d07ab3e655"]) is UndeleteCommand)
        let byPath = try #require(try Shisa.parseAsRoot(["undelete", "~/.aws/credentials"]) as? UndeleteCommand)
        #expect(byPath.target == "~/.aws/credentials")
        #expect(throws: (any Error).self) { try Shisa.parseAsRoot(["undelete"]) }
    }

    @Test func purgeNeedsIDsOrDeleted() throws {
        let some = try #require(try Shisa.parseAsRoot(["purge", "9f2c41d07ab3e655", "0123456789abcdef", "--yes"]) as? PurgeCommand)
        #expect(some.ids == ["9f2c41d07ab3e655", "0123456789abcdef"])
        #expect(some.yes)
        #expect(!some.allDeleted)
        let all = try #require(try Shisa.parseAsRoot(["purge", "--deleted"]) as? PurgeCommand)
        #expect(all.allDeleted)
        #expect(!all.yes)
        #expect(throws: (any Error).self) { try Shisa.parseAsRoot(["purge"]) }
        #expect(throws: (any Error).self) { try Shisa.parseAsRoot(["purge", "not-an-id"]) }
        let versions = try #require(try Shisa.parseAsRoot(["purge", "--versions"]) as? PurgeCommand)
        #expect(versions.versions && versions.ids.isEmpty)
        let named = try #require(try Shisa.parseAsRoot(["purge", "--versions", "9f2c41d07ab3e655", "--yes"]) as? PurgeCommand)
        #expect(named.versions && named.ids == ["9f2c41d07ab3e655"] && named.yes)
        #expect(throws: (any Error).self) { try Shisa.parseAsRoot(["purge", "--versions", "--deleted"]) }
    }
}

@Suite struct ItemArgumentTests {
    @Test func anIDIsAnIDUnlessAFileHasThatName() throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "shisa-item-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let paths = VaultPaths(home: folder)
        let cwd = folder.path(percentEncoded: false)

        #expect(ItemArgument.reference("9f2c41d07ab3e655", paths: paths, currentDirectory: cwd) == .id("9f2c41d07ab3e655"))
        try Data().write(to: folder.appending(path: "9f2c41d07ab3e655"))
        #expect(ItemArgument.reference("9f2c41d07ab3e655", paths: paths, currentDirectory: cwd)
            == .path(folder.appending(path: "9f2c41d07ab3e655").path(percentEncoded: false)))
        #expect(ItemArgument.reference("~/.aws/credentials", paths: paths) == .path(paths.expand("~/.aws/credentials").path(percentEncoded: false)))
        #expect(ItemArgument.reference("9F2C41D07AB3E655", paths: paths, currentDirectory: cwd)
            == .path(folder.appending(path: "9F2C41D07AB3E655").path(percentEncoded: false)))
    }

    @Test func fileIDsAreValidated() throws {
        #expect(try ItemArgument.fileID("9f2c41d07ab3e655") == "9f2c41d07ab3e655")
        #expect(throws: ValidationError.self) { try ItemArgument.fileID("9f2c") }
    }
}

@Suite struct PurgeConfirmationTests {
    let entries = [
        FileEntry(file: VaultFile(id: "9f2c41d07ab3e655", name: "credentials", size: 3, mode: 0o600, added: Date(),
                                  state: .deleted, deletedAt: Date()),
                  links: [VaultLink(id: "0123456789abcdef", fileID: "9f2c41d07ab3e655", path: "~/.aws/credentials", added: Date())]),
        FileEntry(file: VaultFile(id: "1111111111111111", name: "token", size: 3, mode: 0o600, added: Date(),
                                  state: .deleted, deletedAt: Date()),
                  links: []),
    ]

    func confirm(_ answer: String?) -> (Bool, String) {
        var shown = ""
        let result = PurgeCommand.confirm(PurgeText.fileLines(entries), prompt: { shown += $0 }, readLine: { answer })
        return (result, shown)
    }

    @Test func onlyTheWordPurgeConfirms() {
        #expect(confirm("purge").0)
        #expect(confirm(" purge ").0)
        for answer in ["y", "yes", "", "purg", "purge files", nil] as [String?] {
            #expect(!confirm(answer).0, "\(String(describing: answer))")
        }
    }

    @Test func thePromptNamesEveryFile() {
        let shown = confirm(nil).1
        #expect(shown.contains("9f2c41d07ab3e655  ~/.aws/credentials"))
        #expect(shown.contains("1111111111111111  token"))
        #expect(shown.contains("removed for good"))
        #expect(shown.hasSuffix("Type purge to go on: "))
    }
}

@Suite struct ListTextTests {
    @Test func listShowsUnlinkedAndDeletedFiles() {
        let now = Date()
        let linked = FileEntry(
            file: VaultFile(id: "9f2c41d07ab3e655", name: "credentials", size: 116, mode: 0o600, groups: ["aws"], added: now),
            links: [VaultLink(id: "0123456789abcdef", fileID: "9f2c41d07ab3e655", path: "~/.aws/credentials", added: now),
                    VaultLink(id: "2222222222222222", fileID: "9f2c41d07ab3e655", path: "~/work/credentials", added: now)]
        )
        let unlinked = FileEntry(file: VaultFile(id: "1111111111111111", name: "token", size: 3, mode: 0o600, added: now),
                                 links: [])
        let deleted = FileEntry(
            file: VaultFile(id: "3333333333333333", name: "old", size: 9, mode: 0o600, added: now, state: .deleted,
                            deletedAt: now),
            links: []
        )
        let lines = ListText.lines(items: [
            ListItem(entry: linked, readableUntil: nil), ListItem(entry: unlinked, readableUntil: nil),
            ListItem(entry: deleted, readableUntil: nil),
        ])
        #expect(lines.count == 4)
        #expect(lines[0].hasPrefix("ID"))
        #expect(lines[1].contains("~/.aws/credentials, ~/work/credentials") && lines[1].hasSuffix("locked"))
        #expect(lines[2].contains(ListText.noLink))
        #expect(lines[3].hasPrefix("3333333333333333") && lines[3].hasSuffix("deleted"))
    }
}

@Suite struct WatchedFolderTextTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let aws = VaultFolder(id: "bb11cc22dd33ee44", path: "~/.aws", groups: ["aws"], added: now)

    static func entry(_ path: String, size: Int) -> FileEntry {
        let file = VaultFile(id: "9f2c41d07ab3e655", name: "config", size: size, mode: 0o600, groups: ["aws"], added: now)
        return FileEntry(file: file, links: [VaultLink(id: "0123456789abcdef", fileID: file.id, path: path, added: now)])
    }

    @Test func protectChoosesAFolderOnlyForADirectory() throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "shisa-protect-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "config")
        try Data("x".utf8).write(to: file)
        let link = folder.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        #expect(FolderText.isFolder(folder))
        #expect(!FolderText.isFolder(file))
        #expect(FolderText.isFolder(link), "the daemon refuses a link to a folder with its own message")
        #expect(!FolderText.isFolder(folder.appending(path: "missing")))
    }

    @Test func protectPrintsWhatWasProtectedAndWhatWasLeftPlain() {
        let report = FolderReport(
            folder: Self.aws, protected: [Self.entry("~/.aws/config", size: 120)],
            skipped: [FolderSkip(path: "~/.aws/big.bin", reason: .tooLarge, detail: "")])
        #expect(FolderText.protectLines(report) == [
            "Protected 1 file in ~/.aws. The originals were overwritten and removed:",
            "  ~/.aws/config (120 bytes)",
            "Left as plain files:",
            "  ~/.aws/big.bin: larger than 2 MB. Keep it out of the folder, or accept that it stays a plain file.",
            "~/.aws is now a watched folder: Shisa asks for approval before it protects a new file that appears in it. Stop with `shisa unprotect --dir ~/.aws`.",
            "Old copies may still exist in backups; consider rotating these credentials.",
        ])
        let empty = FolderText.protectLines(FolderReport(folder: Self.aws, protected: [], skipped: []))
        #expect(empty.first == "No files in ~/.aws to protect yet." && empty.count == 2)
    }

    @Test func unprotectNamesStoppedFoldersAndHandlesNoFiles() {
        let other = VaultFolder(id: "cc11cc22dd33ee44", path: "~/.ssh", added: Self.now)
        let stopped = FolderText.stopped(naming: ["~/.aws"], in: [Self.aws, other])
        #expect(stopped == [Self.aws])
        #expect(FolderText.unprotectLines(stopped: stopped, entries: []) == ["Stopped watching ~/.aws"])
        let lines = FolderText.unprotectLines(stopped: stopped, entries: [Self.entry("~/.aws/config", size: 1)])
        #expect(lines.count == 2 && lines[1].hasPrefix("Unprotected ~/.aws/config as a plain file"))
    }

    @Test func listShowsFoldersAndMarksMissingOnes() {
        let lines = ListText.lines(items: [], folders: [Self.aws], missing: ["~/.aws"])
        #expect(lines[0].hasPrefix("No protected files"))
        #expect(lines.contains("Watched folders:"))
        #expect(lines.last == "~/.aws  aws  added 2027-01-15  MISSING on disk")
        #expect(ListText.lines(items: [], folders: [], missing: []).count == 1)
    }

    @Test func statusReportsMissingFolders() {
        let report = StatusReport(mounted: true, gateMode: .hold, grants: [], problems: [], missingFolders: ["~/.aws"])
        let text = StatusReportText.lines(report: report, items: []).joined(separator: "\n")
        #expect(text.contains("folders     1 watched folder is missing"))
        #expect(text.contains("mkdir ~/.aws") && text.contains("shisa unprotect --dir ~/.aws"))
        let fine = StatusReportText.lines(report: StatusReport(mounted: true, gateMode: .hold, grants: [], problems: []), items: [])
        #expect(!fine.joined(separator: "\n").contains("folders"))
    }

    @Test func doctorFailsForAMissingFolderAndPassesOtherwise() throws {
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "shisa-doc-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home.appending(path: ".ssh"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let paths = VaultPaths(home: home)
        let ssh = VaultFolder(id: "cc11cc22dd33ee44", path: "~/.ssh", added: Self.now)
        #expect(Doctor.watchedFolders([ssh], paths: paths).status == .pass)
        #expect(Doctor.watchedFolders([], paths: paths).status == .pass)
        let failed = Doctor.watchedFolders([ssh, Self.aws], paths: paths)
        #expect(failed.status == .fail && failed.detail.contains("~/.aws") && !failed.detail.contains("~/.ssh"))
        #expect(failed.fix?.contains("mkdir") == true && failed.fix?.contains("shisa unprotect") == true)
        #expect(Doctor.watchedFolders(nil, paths: paths).status == .warn)
    }

    static let skips = [
        FolderSkip(path: "~/.aws/big.bin", reason: .tooLarge, detail: ""),
        FolderSkip(path: "~/.aws/locked", reason: .unreadable, detail: ""),
    ]

    @Test func protectNamesTheSubfoldersThatAreNotWatched() {
        let one = FolderText.protectLines(FolderReport(folder: Self.aws, protected: [], skipped: [], subfolders: ["sso"]))
        #expect(one.last == "Not watched: files in the subfolder sso/ (only files directly in ~/.aws are watched).")
        let two = FolderText.protectLines(FolderReport(folder: Self.aws, protected: [Self.entry("~/.aws/config", size: 1)], skipped: [],
                                                   subfolders: ["cli", "sso"]))
        #expect(two.contains("Not watched: files in the subfolders cli/, sso/ (only files directly in ~/.aws are watched)."))
        #expect(!FolderText.protectLines(FolderReport(folder: Self.aws, protected: [], skipped: [])).contains { $0.hasPrefix("Not watched") })
    }

    @Test func statusListsSkippedFilesWithTheirReasons() throws {
        let report = StatusReport(mounted: true, gateMode: .hold, grants: [], problems: [], skippedFiles: Self.skips)
        let lines = StatusReportText.lines(report: report, items: [])
        let start = try #require(lines.firstIndex(of: "skipped     2 files in watched folders are not protected"))
        #expect(lines[start + 1] == "            ~/.aws/big.bin  larger than 2 MB. Keep it out of the folder, or accept that it stays a plain file.")
        #expect(lines[start + 2].hasPrefix("            ~/.aws/locked  Shisa cannot read it."))
        let one = StatusReportText.lines(report: StatusReport(mounted: true, gateMode: .hold, grants: [], problems: [],
                                                              skippedFiles: [Self.skips[0]]), items: [])
        #expect(one.contains("skipped     1 file in a watched folder is not protected"))
        let fine = StatusReportText.lines(report: StatusReport(mounted: true, gateMode: .hold, grants: [], problems: []), items: [])
        #expect(!fine.contains { $0.hasPrefix("skipped") })

        let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(StatusOutput(report: report, items: []))) as? [String: Any])
        let skipped = try #require(json["skippedFiles"] as? [[String: String]])
        #expect(skipped.map { $0["path"] } == ["~/.aws/big.bin", "~/.aws/locked"])
        #expect(skipped.map { $0["reason"] } == ["too_large", "unreadable"])
        #expect(skipped.first?["advice"]?.hasPrefix("larger than 2 MB") == true)
        let none = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(StatusOutput.notRunning)) as? [String: Any])
        #expect((none["skippedFiles"] as? [Any])?.isEmpty == true)
    }

    @Test func doctorWarnsAboutSkippedFiles() throws {
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "shisa-doc-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home.appending(path: ".aws"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let paths = VaultPaths(home: home)
        let check = Doctor.watchedFolders([Self.aws], skipped: Self.skips, paths: paths)
        #expect(check.status == .warn)
        #expect(check.detail.hasPrefix("2 files left plain: ~/.aws/big.bin: larger than 2 MB."))
        #expect(check.detail.contains("~/.aws/locked: Shisa cannot read it."))
        #expect(check.fix?.contains("move it out of the folder") == true)
        #expect(Doctor.watchedFolders([Self.aws], skipped: [], paths: paths).status == .pass)
    }

    @Test func v6RequiresStatusFieldsAndFolderSubfolders() throws {
        let status = Data(#"{"mounted":true,"gateMode":"hold","grants":[],"problems":[],"missingFolders":[]}"#.utf8)
        #expect(throws: (any Error).self) { try ControlCoding.decode(StatusReport.self, from: status) }
        let encoded = try JSONEncoder().encode(FolderReport(folder: Self.aws, protected: [], skipped: []))
        var object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["subfolders"] = nil
        let old = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: (any Error).self) { try ControlCoding.decode(FolderReport.self, from: old) }
    }
}
