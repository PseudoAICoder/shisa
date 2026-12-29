import Foundation
import Testing
@testable import ShisaCore

private func count(_ fixture: VaultFixture, _ sql: String) throws -> Int64? {
    let row = try SQLiteConnection(url: fixture.paths.databaseFile, mode: .readWrite).query(sql).first?.first
    if case .integer(let value) = row { return value }
    return nil
}

private func protect(_ fixture: VaultFixture, _ relative: String, groups: [String] = []) throws -> FileEntry {
    let url = fixture.home.url.appending(path: relative)
    try writeFile(fakeContent(30), at: url)
    return try fixture.store().protect(url, groups: groups)
}

@Suite struct GroupNameTests {
    @Test(arguments: ["aws", "a", "my group", "gcp-prod_2", "ключ", String(repeating: "x", count: 128),
                      " é🔑 ", "中文,测试", "🧑‍💻", "a\nb", "a\u{202E}b", "   "])
    func validNames(_ name: String) {
        #expect(GroupName.isValid(name))
    }

    @Test func invalidNames() {
        #expect(throws: GroupNameError.empty) { try GroupName.validate("") }
        #expect(throws: GroupNameError.nullCharacter) { try GroupName.validate("a\u{0}b") }
    }

    @Test func displayDistinguishesDelimitersAndEscapesControlCharacters() {
        #expect(GroupName.display("中文 🧑‍💻") == "中文 🧑‍💻")
        #expect(GroupName.display(" 中文,测试* ") == "\" 中文,测试* \"")
        #expect(GroupName.display("a\"b\\c") == #""a\"b\\c""#)
        #expect(GroupName.display("a\nb\u{1B}\u{202E}\u{2028}") == #""a\u{a}b\u{1b}\u{202e}\u{2028}""#)
        #expect(GroupName.display("-") == "\"-\"")
    }

    @Test func groupsAreSortedAndUnique() {
        var file = VaultFile(id: "x", name: "y", size: 1, mode: 0o600, groups: ["b", "a", "b"], added: Date())
        #expect(file.groups == ["a", "b"])
        file.groups.append("a")
        #expect(file.groups == ["a", "b"])
        #expect(VaultFolder(id: "x", path: "~/x", groups: ["z", "z"], added: Date()).groups == ["z"])
    }
}

@Suite struct GroupCatalogTests {
    func file(_ id: String, _ groups: [String], state: FileState = .active) -> VaultFile {
        VaultFile(id: id, name: id, size: 1, mode: 0o600, groups: groups, added: Date(), state: state)
    }

    var catalog: VaultCatalog {
        VaultCatalog(
            files: [file("a", ["aws", "gcp"]), file("b", ["aws", "x"]), file("c", ["gcp"]), file("d", ["aws"], state: .deleted),
                    file("e", ["x"]), file("f", [])],
            folders: [VaultFolder(id: "k", path: "~/.kube", groups: ["k8s"], added: Date())],
            groups: [VaultGroup(name: "x", unlockTogether: true, changed: Date()), VaultGroup(name: "aws", unlockTogether: true, changed: Date()),
                     VaultGroup(name: "gcp", unlockTogether: false, changed: Date()), VaultGroup(name: "empty", unlockTogether: true, changed: Date())]
        )
    }

    @Test func membersAndMarks() {
        #expect(catalog.groups.map(\.name) == ["aws", "empty", "gcp", "x"])
        #expect(catalog.members(of: "aws").map(\.id) == ["a", "b", "d"])
        #expect(catalog.activeMembers(of: "aws").map(\.id) == ["a", "b"])
        #expect(catalog.isMarked("aws"))
        #expect(!catalog.isMarked("gcp"))
        #expect(!catalog.isMarked("nothing"))
        #expect(catalog.markedGroups(of: "a") == ["aws"])
        #expect(catalog.markedGroups(of: "b") == ["aws", "x"])
        #expect(catalog.markedGroups(of: "f").isEmpty)
        #expect(catalog.groupNames == ["aws", "empty", "gcp", "k8s", "x"])
    }

    @Test func companionsAreActiveMembersOfMarkedGroupsAndNotTransitive() {
        #expect(catalog.companions(of: "a").map(\.id) == ["b"], "not c (gcp is not marked), not d (deleted), not e (only through b)")
        #expect(catalog.companions(of: "b").map(\.id) == ["a", "e"])
        #expect(catalog.companions(of: "e").map(\.id) == ["b"])
        #expect(catalog.companions(of: "c").isEmpty)
        #expect(catalog.companions(of: "f").isEmpty)
        #expect(catalog.companions(of: "missing").isEmpty)
    }
}

@Suite struct GroupStoreTests {
    let fixture: VaultFixture

    init() throws {
        fixture = try VaultFixture()
    }

    @Test func protectKeepsASetOfGroupsInItsOwnRows() throws {
        let entry = try fixture.store().protect(fixture.target, groups: ["gcp", "aws", "aws"])
        #expect(entry.file.groups == ["aws", "gcp"])
        #expect(try count(fixture, "SELECT COUNT(*) FROM file_groups") == 2)
        let reopened = try fixture.vault.reopen()
        #expect(try reopened.file(id: entry.file.id)?.groups == ["aws", "gcp"])
        #expect(try reopened.catalog().file(id: entry.file.id)?.groups == ["aws", "gcp"])
        #expect(try fixture.store().entry(fileID: entry.file.id).file.groups == ["aws", "gcp"])
        #expect(try VaultRecoveryReader.read(at: fixture.paths.databaseFile).first?.file.groups == ["aws", "gcp"])
        #expect(fixture.vault.integrity.all.isEmpty)
    }

    @Test func aWatchedFolderKeepsASetOfGroups() throws {
        let aws = fixture.home.url.appending(path: ".aws", directoryHint: .isDirectory)
        let folder = try fixture.store().protectFolder(aws, groups: ["b", "a"])
        #expect(folder.groups == ["a", "b"])
        #expect(try fixture.vault.reopen().catalog().folders == [folder])
        #expect(try count(fixture, "SELECT COUNT(*) FROM folder_groups") == 2)
        try fixture.store().removeFolder(path: folder.path)
        #expect(try count(fixture, "SELECT COUNT(*) FROM folder_groups") == 0)
    }

    @Test func filesFoldersAndGroupSettingsKeepSpecialCharacters() throws {
        let group = " 中文,测试 🧑‍💻\na\u{202E}b "
        let a = try protect(fixture, ".aws/credentials", groups: [group])
        let b = try protect(fixture, ".aws/config")
        let folder = try fixture.store().protectFolder(fixture.home.url.appending(path: ".aws"), groups: [group])
        try fixture.database.addFiles([b.file.id], toGroup: group)
        try fixture.database.setUnlockTogether(true, group: group)
        let reopened = try fixture.vault.reopen()
        let catalog = try reopened.catalog()
        for stored in [catalog.file(id: a.file.id)?.groups.first, catalog.folder(path: folder.path)?.groups.first, catalog.groups.first?.name] {
            #expect(try #require(stored).utf8.elementsEqual(group.utf8))
        }
        #expect(catalog.companions(of: a.file.id).map(\.id) == [b.file.id])
        #expect(try reopened.removeFiles([b.file.id], fromGroup: group) == [b.file.id])
        try reopened.deleteGroup(group)
        #expect(try reopened.catalog().groupNames.isEmpty)
    }

    @Test func addAndRemoveMembers() throws {
        let a = try protect(fixture, ".aws/credentials", groups: ["aws"])
        let b = try protect(fixture, ".aws/config")
        let database = fixture.database
        #expect(try database.addFiles([a.file.id, b.file.id, b.file.id], toGroup: "aws") == [b.file.id])
        #expect(try database.addFiles([a.file.id, b.file.id], toGroup: "aws").isEmpty)
        #expect(try database.catalog().activeMembers(of: "aws").map(\.id).sorted() == [a.file.id, b.file.id].sorted())
        #expect(try database.addFiles([b.file.id], toGroup: "gcp") == [b.file.id])
        #expect(try database.file(id: b.file.id)?.groups == ["aws", "gcp"])

        #expect(throws: VaultDatabaseError.fileNotFound("0000000000000000")) {
            try database.addFiles([a.file.id, "0000000000000000"], toGroup: "new")
        }
        #expect(try database.catalog().members(of: "new").isEmpty, "a refused add changes nothing")

        #expect(try database.removeFiles([a.file.id, b.file.id], fromGroup: "gcp") == [b.file.id])
        #expect(try database.removeFiles([b.file.id], fromGroup: "gcp").isEmpty)
        #expect(try database.file(id: b.file.id)?.groups == ["aws"])
        #expect(fixture.vault.integrity.all.isEmpty)
    }

    @Test func addingRewritesAMembershipRowWithABadMAC() throws {
        let a = try protect(fixture, ".aws/credentials", groups: ["aws"])
        let connection = try SQLiteConnection(url: fixture.paths.databaseFile, mode: .readWrite)
        _ = try connection.run("UPDATE file_groups SET mac = zeroblob(32) WHERE file_id = ?", [.text(a.file.id)])
        #expect(try fixture.database.file(id: a.file.id)?.groups == [])
        #expect(fixture.vault.integrity.all == [IntegrityFailure(table: "file_groups", key: "\(a.file.id)/aws")])
        #expect(try fixture.database.addFiles([a.file.id], toGroup: "aws") == [a.file.id])
        #expect(try fixture.vault.reopen().file(id: a.file.id)?.groups == ["aws"])
    }

    @Test func membershipAndGroupRowsWithABadMACAreAbsentAndReported() throws {
        let a = try protect(fixture, ".aws/credentials", groups: ["aws"])
        try fixture.database.setUnlockTogether(true, group: "aws")
        try fixture.database.setUnlockTogether(true, group: "gcp")
        let connection = try SQLiteConnection(url: fixture.paths.databaseFile, mode: .readWrite)
        _ = try connection.run("UPDATE file_groups SET grp = 'gcp' WHERE file_id = ?", [.text(a.file.id)])
        _ = try connection.run("UPDATE groups SET unlock_together = 0 WHERE name = 'aws'")
        let catalog = try fixture.vault.reopen().catalog()
        #expect(catalog.file(id: a.file.id)?.groups == [])
        #expect(catalog.groups.map(\.name) == ["gcp"])
        #expect(!catalog.isMarked("aws"))
        #expect(Set(fixture.vault.integrity.all) == [IntegrityFailure(table: "file_groups", key: "\(a.file.id)/gcp"),
                                                     IntegrityFailure(table: "groups", key: "aws")])
    }

    @Test func setAndClearTheMark() throws {
        let first = Date(timeIntervalSince1970: 1_796_466_000)
        let marked = try fixture.database.setUnlockTogether(true, group: "aws", now: first)
        #expect(marked == VaultGroup(name: "aws", unlockTogether: true, changed: first))
        #expect(try fixture.database.setUnlockTogether(true, group: "aws", now: first.addingTimeInterval(60)) == marked)
        #expect(try fixture.vault.reopen().catalog().groups == [marked])
        #expect(try fixture.vault.reopen().catalog().isMarked("aws"), "a group can be marked before it has files")

        let cleared = try fixture.database.setUnlockTogether(false, group: "aws", now: first.addingTimeInterval(120))
        #expect(cleared == VaultGroup(name: "aws", unlockTogether: false, changed: first.addingTimeInterval(120)))
        #expect(try fixture.database.catalog().groups == [cleared])
        #expect(try count(fixture, "SELECT COUNT(*) FROM groups") == 1)
    }

    @Test func deletingAGroupKeepsItsFilesAndWatchedFolders() throws {
        let active = try protect(fixture, ".aws/credentials", groups: ["aws", "other"])
        let deleted = try protect(fixture, ".aws/config", groups: ["aws"])
        _ = try fixture.store().delete(fileID: deleted.file.id)
        let folder = try fixture.store().protectFolder(fixture.home.url.appending(path: ".aws"), groups: ["aws", "other"])
        try fixture.database.setUnlockTogether(true, group: "aws")
        try fixture.database.setUnlockTogether(true, group: "other")
        let before = try fixture.database.catalog()

        try fixture.database.deleteGroup("aws")
        try fixture.database.deleteGroup("aws")

        let after = try fixture.vault.reopen().catalog()
        var expectedActive = try #require(before.file(id: active.file.id))
        var expectedDeleted = try #require(before.file(id: deleted.file.id))
        var expectedFolder = try #require(before.folder(path: folder.path))
        expectedActive.groups = ["other"]
        expectedDeleted.groups = []
        expectedFolder.groups = ["other"]
        #expect(after.groupNames == ["other"])
        #expect(after.groups == before.groups.filter { $0.name == "other" })
        #expect(after.file(id: active.file.id) == expectedActive)
        #expect(after.file(id: deleted.file.id) == expectedDeleted)
        #expect(after.folders == [expectedFolder])
        #expect(after.links(of: active.file.id) == before.links(of: active.file.id))
        #expect(after.links(of: deleted.file.id) == before.links(of: deleted.file.id))
        #expect(fixture.vault.integrity.all.isEmpty)
    }

    @Test func deletingAGroupRemovesCanonicallyEquivalentNames() throws {
        let composed = "\u{00E9}"
        let decomposed = "e\u{0301}"
        _ = try protect(fixture, ".aws/credentials", groups: [decomposed])
        _ = try fixture.store().protectFolder(fixture.home.url.appending(path: ".aws"), groups: [composed])
        try fixture.database.setUnlockTogether(true, group: decomposed)
        try fixture.database.setUnlockTogether(true, group: composed)

        try fixture.database.deleteGroup(composed)

        #expect(try fixture.database.catalog().groupNames.isEmpty)
    }

    @Test func removingMembersAndClearingMarksAcceptCanonicallyEquivalentNames() throws {
        let composed = "\u{00E9}"
        let decomposed = "e\u{0301}"
        let a = try protect(fixture, ".aws/credentials", groups: [decomposed])
        try fixture.database.setUnlockTogether(true, group: decomposed)

        #expect(try fixture.database.removeFiles([a.file.id], fromGroup: composed) == [a.file.id])
        try fixture.database.setUnlockTogether(false, group: composed)

        let catalog = try fixture.vault.reopen().catalog()
        #expect(catalog.file(id: a.file.id)?.groups.isEmpty == true)
        #expect(catalog.groups.count == 1)
        #expect(!catalog.isMarked(composed))
    }

    @Test func deletingAGroupRollsBackMembershipChangesIfTheMarkCannotBeDeleted() throws {
        _ = try protect(fixture, ".aws/credentials", groups: ["aws"])
        _ = try fixture.store().protectFolder(fixture.home.url.appending(path: ".aws"), groups: ["aws"])
        try fixture.database.setUnlockTogether(true, group: "aws")
        let before = try fixture.database.catalog()
        let connection = try SQLiteConnection(url: fixture.paths.databaseFile, mode: .readWrite)
        _ = try connection.run("""
            CREATE TRIGGER reject_group_deletion BEFORE DELETE ON groups
            BEGIN
                SELECT RAISE(ABORT, 'group deletion rejected');
            END
            """)

        #expect(throws: VaultDatabaseError.self) { try fixture.database.deleteGroup("aws") }
        #expect(try fixture.vault.reopen().catalog() == before)
    }

    @Test func companionsComeFromTheStore() throws {
        let a = try protect(fixture, ".aws/credentials", groups: ["aws"])
        let b = try protect(fixture, ".aws/config", groups: ["aws"])
        let c = try protect(fixture, ".kube/config", groups: ["aws"])
        #expect(try fixture.database.catalog().companions(of: a.file.id).isEmpty)
        try fixture.database.setUnlockTogether(true, group: "aws")
        _ = try fixture.store().delete(fileID: c.file.id)
        #expect(try fixture.database.catalog().companions(of: a.file.id).map(\.id) == [b.file.id])
    }

    @Test func deleteKeepsTheGroupsAndUnprotectAndPurgeRemoveThem() throws {
        let a = try protect(fixture, ".aws/credentials", groups: ["aws", "gcp"])
        let b = try protect(fixture, ".aws/config", groups: ["aws"])
        _ = try fixture.store().delete(fileID: a.file.id)
        #expect(try fixture.database.file(id: a.file.id)?.groups == ["aws", "gcp"], "delete can be undone, so the groups stay")
        _ = try fixture.store().undelete(fileID: a.file.id)
        #expect(try fixture.database.file(id: a.file.id)?.groups == ["aws", "gcp"])

        let unprotected = try fixture.database.markDeleted(fileID: a.file.id, removingLink: a.links[0].id)
        #expect(unprotected.groups.isEmpty)
        #expect(try count(fixture, "SELECT COUNT(*) FROM file_groups WHERE file_id = '\(a.file.id)'") == 0)

        _ = try fixture.store().delete(fileID: b.file.id)
        _ = try fixture.store().purge(fileID: b.file.id)
        #expect(try count(fixture, "SELECT COUNT(*) FROM file_groups") == 0)
    }

    @Test func discardingAnUnfinishedProtectRemovesItsGroups() throws {
        let entry = try protect(fixture, ".aws/credentials", groups: ["aws"])
        let connection = try SQLiteConnection(url: fixture.paths.databaseFile, mode: .readWrite)
        _ = try connection.run("UPDATE links SET dev = NULL, ino = NULL")
        #expect(try fixture.database.discardUnplaced(fileID: entry.file.id))
        #expect(try count(fixture, "SELECT COUNT(*) FROM file_groups") == 0)
        #expect(try count(fixture, "SELECT COUNT(*) FROM files") == 0)
    }
}
