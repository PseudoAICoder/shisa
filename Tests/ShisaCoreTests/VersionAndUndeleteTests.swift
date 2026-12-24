import Darwin
import Foundation
import Testing
@testable import ShisaCore

@Suite struct VersionTests {
    @Test func anUpdateKeepsTheOldCiphertextAsAVersionBoundToTheFile() throws {
        let fixture = try VaultFixture()
        let entry = try fixture.store().protect(fixture.target)
        let before = try fixture.database.document(fileID: entry.file.id).encoded()
        let newContent = fakeContent(40)
        _ = try fixture.store().update(fileID: entry.file.id, content: newContent)

        let versions = try fixture.catalog().versions(of: entry.file.id)
        let version = try #require(versions.first)
        #expect(versions.count == 1)
        #expect(version.cause == .update)
        #expect(version.size == fixture.content.count)
        let (stored, document) = try fixture.database.versionDocument(id: version.id)
        #expect(stored == version)
        #expect(try document.encoded() == before)
        let old = try contents(of: StoreCrypto.decrypt(document, expectedID: entry.file.id, recovery: fixture.keys.recovery))
        #expect(old == fixture.content)
        let (device, recovery) = try fixture.vault.decryptBoth(fileID: entry.file.id)
        #expect(device == newContent && recovery == newContent)
        try fixture.store().verifyVersion(id: version.id)
    }

    @Test func aReimportKeepsTheOldContentWithItsCause() throws {
        let fixture = try VaultFixture()
        let entry = try fixture.store().protect(fixture.target)
        try FileManager.default.removeItem(at: fixture.target)
        try writeFile(fakeContent(12), at: fixture.target)
        _ = try fixture.store().reimport(fixture.target)
        #expect(try fixture.catalog().versions(of: entry.file.id).map(\.cause) == [.reimport])
    }

    @Test func aVersionCopyThatDoesNotReadBackStopsTheWholeChange() throws {
        let fixture = try VaultFixture()
        let entry = try fixture.store().protect(fixture.target)
        let before = try fixture.database.document(fileID: entry.file.id).encoded()
        let connection = try SQLiteConnection(url: fixture.paths.databaseFile, mode: .readWrite)
        try connection.execute("""
            CREATE TRIGGER spoil AFTER INSERT ON versions BEGIN
                UPDATE versions SET ciphertext = x'00' WHERE id = NEW.id;
            END
            """)
        #expect(throws: VaultDatabaseError.versionNotKept(entry.file.id)) {
            try fixture.store().update(fileID: entry.file.id, content: fakeContent(9))
        }
        #expect(try fixture.database.document(fileID: entry.file.id).encoded() == before)
        #expect(try fixture.catalog().versions.isEmpty)
    }

    @Test func purgeRemovesTheVersionsOfADeletedFile() throws {
        let fixture = try VaultFixture()
        let entry = try fixture.store().protect(fixture.target)
        _ = try fixture.store().update(fileID: entry.file.id, content: fakeContent(5))
        _ = try fixture.store().delete(fileID: entry.file.id)
        _ = try fixture.store().purge(fileID: entry.file.id)
        let rows = try SQLiteConnection(url: fixture.paths.databaseFile, mode: .readOnlyImmutable).query("SELECT COUNT(*) FROM versions")
        #expect(rows.first?.first == .integer(0))
    }

    @Test func purgeVersionsRemovesOnlyTheNamedFilesVersions() throws {
        let fixture = try VaultFixture()
        let first = try fixture.store().protect(fixture.target)
        let other = fixture.home.url.appending(path: ".kube/config")
        try writeFile(fakeContent(30), at: other)
        let second = try fixture.store().protect(other)
        for id in [first.file.id, second.file.id] {
            _ = try fixture.store().update(fileID: id, content: fakeContent(7))
            _ = try fixture.store().update(fileID: id, content: fakeContent(8))
        }
        let removed = try fixture.database.purgeVersions(fileIDs: [first.file.id])
        #expect(removed.count == 2 && removed.allSatisfy { $0.fileID == first.file.id })
        #expect(try fixture.catalog().versions.map(\.fileID) == [second.file.id, second.file.id])
        #expect(try fixture.database.purgeVersions(fileIDs: nil).count == 2)
        #expect(try fixture.catalog().versions.isEmpty)
        #expect(try fixture.catalog().files.count == 2, "the files stay")
    }

    @Test func aVersionRowWithABadMACIsLeftOut() throws {
        let fixture = try VaultFixture()
        let entry = try fixture.store().protect(fixture.target)
        _ = try fixture.store().update(fileID: entry.file.id, content: fakeContent(5))
        let version = try #require(try fixture.catalog().versions.first)
        let connection = try SQLiteConnection(url: fixture.paths.databaseFile, mode: .readWrite)
        _ = try connection.run("UPDATE versions SET size = 1 WHERE id = ?", [.text(version.id)])
        #expect(try fixture.vault.reopen().catalog().versions.isEmpty)
        #expect(fixture.vault.integrity.all == [IntegrityFailure(table: "versions", key: version.id)])
    }
}

@Suite struct RemovedLinkTests {
    @Test func markRemovedKeepsTheLinkRowAtItsPathAndClearsItsInode() throws {
        let fixture = try VaultFixture()
        let entry = try fixture.store().protect(fixture.target)
        let link = try #require(entry.links.first)
        try FileManager.default.removeItem(at: fixture.target)
        let file = try fixture.database.markRemoved(fileID: entry.file.id, linkID: link.id)
        #expect(file.state == .deleted && file.deletedAt != nil)
        let kept = try #require(try fixture.vault.reopen().link(id: link.id))
        #expect(kept.path == "~/.aws/credentials")
        #expect(kept.device == nil && kept.inode == nil)
        #expect(try fixture.catalog().deletedFile(linkPath: "~/.aws/credentials")?.id == entry.file.id)
        #expect(throws: VaultDatabaseError.linkNotFound("0000000000000000")) {
            try fixture.database.markRemoved(fileID: entry.file.id, linkID: "0000000000000000")
        }
    }

    @Test func undeletePutsARemovedLinkBackAtItsPath() throws {
        let fixture = try VaultFixture()
        let entry = try fixture.store().protect(fixture.target)
        let link = try #require(entry.links.first)
        try FileManager.default.removeItem(at: fixture.target)
        try fixture.database.markRemoved(fileID: entry.file.id, linkID: link.id)

        let back = try fixture.store().undelete(fileID: entry.file.id)
        #expect(back.file.state == .active)
        #expect(isSymlink(fixture.target))
        let placed = try #require(back.links.first)
        #expect(placed.isPlaced)
        guard case .inPlace = LinkLocator(paths: fixture.paths).locate(placed, name: back.file.name) else {
            Issue.record("expected the link back in place")
            return
        }
        #expect(try fixture.siblings() == ["credentials"], "no temporary link is left")
    }

    @Test func undeleteOfAnExplicitDeleteKeepsTheLinkThatIsInPlace() throws {
        let fixture = try VaultFixture()
        let entry = try fixture.store().protect(fixture.target)
        let inode = try #require(entry.links.first?.inode)
        _ = try fixture.store().delete(fileID: entry.file.id)
        let back = try fixture.store().undelete(fileID: entry.file.id)
        #expect(back.links.first?.inode == inode)
    }

    @Test func undeleteRefusesAPathThatAnotherFileNowUses() throws {
        let fixture = try VaultFixture()
        let entry = try fixture.store().protect(fixture.target)
        let link = try #require(entry.links.first)
        try FileManager.default.removeItem(at: fixture.target)
        try fixture.database.markRemoved(fileID: entry.file.id, linkID: link.id)
        try writeFile(Data("other".utf8), at: fixture.target)
        #expect(throws: VaultStoreError.pathTaken("~/.aws/credentials")) { try fixture.store().undelete(fileID: entry.file.id) }
        try FileManager.default.removeItem(at: fixture.target)
        try FileManager.default.createSymbolicLink(at: fixture.target, withDestinationURL: fixture.home.url.appending(path: "x"))
        #expect(throws: VaultStoreError.pathTaken("~/.aws/credentials")) { try fixture.store().undelete(fileID: entry.file.id) }
        #expect(try fixture.database.file(id: entry.file.id)?.state == .deleted)
    }

    @Test func undeleteRefusesAPathWhoseFolderIsMissing() throws {
        let fixture = try VaultFixture()
        let entry = try fixture.store().protect(fixture.target)
        let link = try #require(entry.links.first)
        try FileManager.default.removeItem(at: fixture.target.deletingLastPathComponent())
        try fixture.database.markRemoved(fileID: entry.file.id, linkID: link.id)
        #expect(throws: VaultStoreError.folderMissing("~/.aws/credentials")) { try fixture.store().undelete(fileID: entry.file.id) }
        #expect(try fixture.database.file(id: entry.file.id)?.state == .deleted)
    }
}
