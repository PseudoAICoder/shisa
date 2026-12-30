import Foundation
import ShisaClient
import ShisaCore
import ShisaTestSupport
import Testing
@testable import ShisaAppKit

@Suite struct FileListTests {
    static let layout = InstallLayout(identity: .officialFixture(.release))
    static let folder = VaultFolder(id: "f", path: "~/keys", added: Sample.now)
    static let items = [
        Sample.item("~/.netrc", id: "n", until: Sample.now.addingTimeInterval(60)),
        Sample.item("~/keys/a", id: "a", groups: ["aws"], versions: 2),
        Sample.item("~/old", id: "d", state: .deleted, versions: 1),
        Sample.item("gone", id: "g", state: .deleted, links: false),
    ]
    let state = AppState(report: .sample(), items: items, folders: [folder], setupFinished: true, now: Sample.now)

    func row(_ id: String) throws -> FileRow {
        let rows = FileList.rows(state, showsDeleted: true)
        return try #require((rows + rows.flatMap(\.children)).first { $0.id == id })
    }

    func item(_ action: AppAction, _ row: FileRow) throws -> RowMenuItem {
        try #require(RowMenu.sections(row).flatMap { $0 }.first { $0.action == action })
    }

    @Test func theFilesOfAWatchedFolderAreBelowIt() {
        let rows = FileList.rows(state)
        #expect(rows.map(\.name) == ["~/keys", "~/.netrc"])
        #expect(rows[0].children.map(\.name) == ["~/keys/a"])
        #expect(rows[0].children[0].state == "Locked")
        #expect(rows[0].children[0].oldVersionCount == 2)
        #expect(rows[0].oldVersionCount == 0)
        #expect(rows[1].oldVersionCount == 0)
        #expect(rows[1].state == "Open until \(ClockText.time(Sample.now.addingTimeInterval(60)))")
    }

    @Test func deleteUsesTheFileIDWhenThereIsNoLink() throws {
        var current = state
        current.items = [Sample.item("lost", id: "3f9a0c1d2e4b5a67", links: false)]
        let file = try #require(FileList.rows(current).first { $0.id == "file:3f9a0c1d2e4b5a67" })
        #expect(RowMenu.commands(file, layout: Self.layout) == ["shisa delete --id 3f9a0c1d2e4b5a67"])
    }

    @Test func theLockClosesWhenTheApprovalEnds() throws {
        #expect(try row("file:n").isOpen && row("file:n").symbol == "lock.open")
        var later = state
        later.now = Sample.now.addingTimeInterval(60)
        let file = try #require(FileList.rows(later).first { $0.id == "file:n" })
        #expect(!file.isOpen && file.symbol == "lock")
        #expect(file.state == "Locked")
    }

    @Test func theSwitchShowsTheDeletedFiles() throws {
        #expect(FileList.rows(state, showsDeleted: true).map(\.state).filter { $0 == "Deleted" }.count == 2)
        #expect(try row("file:d").oldVersionCount == 1)
    }

    @Test func theSearchFindsPathsAndGroups() {
        #expect(FileList.rows(state, search: "AWS").first?.children.map(\.name) == ["~/keys/a"])
        #expect(FileList.rows(state, search: "netrc").map(\.name) == ["~/.netrc"])
        #expect(FileList.rows(state, search: "zzz").isEmpty)
    }

    @Test func aFileOfAWatchedFolderOffersTheFolder() throws {
        let file = try row("file:a")
        #expect(try item(.unprotectFile, file).reason == RowMenu.watched("~/keys"))
        #expect(try item(.unprotectFolder, file).folder == "~/keys")
        #expect(try item(.unprotectFile, row("file:n")).isEnabled)
        #expect(!RowMenu.sections(try row("file:n")).flatMap { $0 }.contains { $0.action == .unprotectFolder })
    }

    @Test func aDeletedFileWithNoLinkCannotComeBack() throws {
        #expect(try item(.restoreFile, row("file:d")).isEnabled)
        #expect(try item(.restoreFile, row("file:g")).reason == RowMenu.noLink)
        #expect(try item(.purgeFile, row("file:g")).isEnabled)
    }

    @Test func groupEditorWorksWithOrWithoutMembership() throws {
        #expect(try item(.editGroups, row("file:n")).isEnabled)
        #expect(try item(.editGroups, row("file:a")).isEnabled)
    }

    @Test func theMenusHaveTheItemsOfTheSpec() throws {
        func actions(_ id: String) throws -> [AppAction] { RowMenu.sections(try row(id)).flatMap { $0 }.map(\.action) }
        #expect(try actions("file:n") == [.approveFile, .replaceContent, .editGroups, .unprotectFile, .deleteFile, .revealInFinder, .copyCLICommand])
        #expect(try actions("file:d") == [.restoreFile, .purgeFile, .purgeOldVersions, .copyCLICommand])
        #expect(try actions("folder:f") == [.unprotectFolder, .revealInFinder, .copyCLICommand])
    }

    @Test func theCommandsAreThoseOfTheRow() throws {
        #expect(RowMenu.commands(try row("file:a"), layout: Self.layout) == ["shisa approve ~/keys/a --for 10m", "shisa groups remove aws ~/keys/a", "shisa delete --id a", "shisa purge --versions a"])
        #expect(RowMenu.commands(try row("file:g"), layout: Self.layout) == ["shisa purge g"])
        #expect(RowMenu.commands(try row("folder:f"), layout: Self.layout) == ["shisa unprotect --dir ~/keys"])
    }

    @Test func eachTimeOfTheAppIsOneOfTheCLI() {
        for time in ApproveTime.choices { #expect(throws: Never.self) { try DurationParser.seconds(time.command) } }
    }
}

@MainActor
@Suite struct FilesModelTests {
    let fixture = Fixture(FakeDaemon(catalog: Catalog(items: FileListTests.items, folders: [FileListTests.folder])) { request in
        switch request {
        case .approve: .granted([])
        case .unprotect: .unprotected([])
        case .delete, .undelete: .entry(FileListTests.items[0].entry)
        case .purge: .purged([FileListTests.items[2].entry])
        case .purgeVersions: .purgedVersions([])
        case .groupAdd, .groupRemove, .groupDelete, .groupSet: .error(code: .denied, message: "not approved")
        default: .ok
        }
    })
    var files: FilesModel { fixture.core.files }

    func choose(_ action: AppAction, _ id: String) async throws {
        await fixture.core.model.refresh()
        let rows = FileList.rows(fixture.core.model.state, showsDeleted: true)
        let row = try #require((rows + rows.flatMap(\.children)).first { $0.id == id })
        await files.choose(try #require(RowMenu.sections(row).flatMap { $0 }.first { $0.action == action }), row)
    }

    func text(_ path: String) -> String { VaultClient.selection([fixture.core.model.client.url(path)]).paths[0] }

    @Test func approveAsksForTheTimeFirst() async throws {
        try await choose(.approveFile, "file:n")
        #expect(files.dialog == .approve(.file(path: "~/.netrc")))
        #expect(fixture.daemon.changes.isEmpty)
        await files.approve(.file(path: "~/.netrc"), time: "1h")
        #expect(fixture.daemon.changes == [.approve(selection: VaultClient.selection([fixture.core.model.client.url("~/.netrc")]), seconds: 3600)])
        #expect(files.dialog == nil)
        await files.approve(.group("aws"), time: "5m")
        #expect(fixture.daemon.changes.last == .approve(selection: VaultClient.selection(groups: ["aws"]), seconds: 300))
    }

    @Test func anItemThatIsOffDoesNothing() async throws {
        try await choose(.unprotectFile, "file:a")
        try await choose(.restoreFile, "file:g")
        #expect(fixture.daemon.changes.isEmpty)
    }

    @Test func deleteAndRestoreUseTheStoredID() async throws {
        try await choose(.deleteFile, "file:n")
        try await choose(.restoreFile, "file:d")
        #expect(fixture.daemon.changes == [.delete(.id("n")), .undelete(.id("d"))])
    }

    @Test func theFolderItemOfAFileRemovesTheProtectionOfTheFolder() async throws {
        try await choose(.unprotectFolder, "file:a")
        #expect(fixture.daemon.changes == [.unprotect(selection: VaultClient.selection([], folders: [fixture.core.model.client.url("~/keys")]))])
    }

    @Test func removeForGoodAsksFirstAndRemovesOnlyWhatItShowed() async throws {
        try await choose(.purgeFile, "file:d")
        let question = try #require(files.question)
        #expect(question.lines == PurgeText.fileLines([FileListTests.items[2].entry]))
        #expect(fixture.daemon.changes.isEmpty)
        await files.purge(question)
        #expect(fixture.daemon.changes == [.purge(fileIDs: ["d"], allDeleted: false)])
    }

    @Test func removeOldVersionsAsksFirstAndOnlyUsesTheChosenFile() async throws {
        fixture.daemon.change {
            $0.catalog.items.append(Sample.item("~/another", id: "another", versions: 1))
        }
        try await choose(.purgeOldVersions, "file:a")
        let question = try #require(files.question)
        #expect(question == .versions([FileListTests.items[1]]))
        #expect(fixture.daemon.changes.isEmpty)
        await files.purge(question)
        #expect(fixture.daemon.changes == [.purgeVersions(fileIDs: ["a"])])
    }

    @Test func aChosenFileIsShownBeforeItIsProtected() async {
        fixture.platform.chosenFile = fixture.core.model.client.url("~/.npmrc")
        await files.protectFile()
        #expect(files.dialog == .protect(path: "~/.npmrc", isFolder: false))
        #expect(fixture.daemon.requests.isEmpty)
        files.dialog = nil
        fixture.platform.chosenFile = nil
        await files.protectFolder()
        #expect(files.dialog == nil)
    }

    @Test func protectionPreservesTheGroupName() async {
        await files.protect(path: "~/keys", isFolder: true, group: " aws ")
        #expect(fixture.daemon.changes == [.protectFolder(path: text("~/keys"), groups: [" aws "])])
    }

    @Test func revealUsesTheLinkOfTheFile() async throws {
        try await choose(.revealInFinder, "file:n")
        #expect(fixture.platform.revealed == [fixture.core.model.client.url("~/.netrc")])
    }

    @Test func theGroupCommandsShowTheAnswerOfTheDaemon() async {
        await files.addToGroup(" new ", paths: ["~/.netrc"])
        await files.setUnlockTogether("aws", true)
        await files.removeFromGroup("aws", path: "~/keys/a")
        await files.deleteGroup("aws")
        #expect(fixture.daemon.changes == [.groupAdd(group: " new ", paths: [text("~/.netrc")]), .groupSet(group: "aws", unlockTogether: true),
                                           .groupRemove(group: "aws", paths: [text("~/keys/a")]), .groupDelete(group: "aws")])
        #expect(fixture.core.actions.outcome?.lines == ["not approved"])
        #expect(fixture.core.actions.outcome?.failed == true)
    }

    @Test func theGroupSheetOffersTheFilesThatAreNotInTheGroup() async {
        await fixture.core.model.refresh()
        #expect(files.candidates(for: "aws") == ["~/.netrc"])
        #expect(files.candidates(for: nil) == ["~/.netrc", "~/keys/a"])
        #expect(files.members(of: "aws").map(\.entry.file.id) == ["a"])
        #expect(FilesModel.groupError("a\0b") != nil && FilesModel.groupError("") != nil && FilesModel.groupError("a,b") == nil)
    }

    @Test func groupSearchKeepsEveryMemberWhenTheNameOrAPathMatches() async {
        fixture.daemon.change {
            $0.report.groups = [GroupInfo(name: "aws", unlockTogether: false, files: 2),
                                GroupInfo(name: "other", unlockTogether: false, files: 1)]
            $0.catalog.items += [Sample.item("~/config", id: "config", groups: ["aws"]),
                                 Sample.item("~/other", id: "other", groups: ["other"])]
        }
        await fixture.core.model.refresh()

        for query in [" AWS ", "~/KEYS/A"] {
            let groups = files.groupSections(matching: query)
            #expect(groups.map(\.id) == ["aws"])
            #expect(groups.first?.members.map(\.entry.file.id) == ["config", "a"])
        }
        #expect(files.groupSections(matching: " ").map(\.id) == ["aws", "other"])
        #expect(files.groupSections(matching: "missing").isEmpty)
    }
}
