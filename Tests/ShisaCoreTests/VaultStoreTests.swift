import CryptoKit
import Foundation
import Testing
@testable import ShisaCore

struct SimulatedCrash: Error {}

final class VaultFixture {
    let home: TempHome
    let vault: TestVault
    let target: URL
    let content: Data

    init(size: Int = 116) throws {
        home = try TempHome()
        vault = try TestVault(paths: home.paths)
        target = home.url.appending(path: ".aws/credentials")
        content = fakeContent(size)
        try writeFile(content, at: target)
    }

    var paths: VaultPaths { home.paths }
    var keys: TestKeys { vault.keys }
    var database: VaultDatabase { vault.database }

    func store(crashAt step: CrashPoint? = nil) -> VaultStore {
        var store = vault.store
        if let step {
            store.faultInjector = { current in
                if current == step { throw SimulatedCrash() }
            }
        }
        return store
    }

    func catalog() throws -> VaultCatalog {
        try database.catalog()
    }

    func siblings() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: target.deletingLastPathComponent().path(percentEncoded: false)).sorted()
    }

    func expectOriginalIntact() throws {
        #expect(!isSymlink(target))
        #expect(try Data(contentsOf: target) == content)
        #expect(try catalog() == VaultCatalog())
        #expect(try siblings() == ["credentials"])
    }

    func expectFullyProtected(linked: Bool = true, mode: UInt16 = 0o600) throws {
        let catalog = try catalog()
        #expect(catalog.files.count == 1)
        let file = try #require(catalog.files.first)
        #expect(file.name == "credentials")
        #expect(file.size == content.count)
        #expect(file.mode == mode)
        #expect(file.state == .active)
        let link = try #require(catalog.links(of: file.id).first)
        #expect(catalog.links.count == 1)
        #expect(link.path == "~/.aws/credentials")
        #expect(link.id != file.id)
        let (device, recovery) = try vault.decryptBoth(fileID: file.id)
        #expect(device == content)
        #expect(recovery == content)
        if linked {
            let destination = try FileManager.default.destinationOfSymbolicLink(atPath: target.path(percentEncoded: false))
            #expect(destination == paths.mountedFile(linkID: link.id, name: "credentials").path(percentEncoded: false))
            #expect(destination.hasPrefix("/"))
            #expect(try siblings() == ["credentials"])
            var info = stat()
            #expect(lstat(target.path(percentEncoded: false), &info) == 0)
            #expect(link.device == Int64(info.st_dev))
            #expect(link.inode == Int64(bitPattern: info.st_ino))
            #expect(link.seen != nil)
        }
    }
}

@Suite struct VaultStoreTests {
    @Test func addProtectsFile() throws {
        let fixture = try VaultFixture()
        let entry = try fixture.store().protect(fixture.target, groups: ["aws"], now: Date(timeIntervalSince1970: 1_796_466_660.9))
        #expect(entry.file.groups == ["aws"])
        #expect(entry.file.added == Date(timeIntervalSince1970: 1_796_466_660))
        #expect(entry.links.map(\.path) == ["~/.aws/credentials"])
        try fixture.expectFullyProtected()
        #expect(try posixMode(fixture.paths.databaseFile) == 0o600)
        #expect(try posixMode(fixture.paths.supportDirectory) == 0o700)
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.paths.supportDirectory.path(percentEncoded: false))
        #expect(names.allSatisfy { $0.hasPrefix("vault.sqlite") })
        #expect(try fixture.store().repair().isEmpty)
    }

    @Test func addRecordsMode() throws {
        let fixture = try VaultFixture()
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: fixture.target.path(percentEncoded: false))
        #expect(try fixture.store().protect(fixture.target).file.mode == 0o640)
    }

    @Test func realFailureAfterZeroingRestoresOriginal() throws {
        let fixture = try VaultFixture()
        let parent = fixture.target.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parent.path(percentEncoded: false))
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path(percentEncoded: false)) }
        #expect(throws: FileIOError.self) { try fixture.store().protect(fixture.target) }
        try fixture.expectOriginalIntact()
    }

    @Test func addReadOnlyFile() throws {
        let fixture = try VaultFixture()
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: fixture.target.path(percentEncoded: false))
        #expect(try fixture.store().protect(fixture.target).file.mode == 0o400)
        try fixture.expectFullyProtected(mode: 0o400)
    }

    @Test func readOnlyFileCrashAfterStoreCompletes() throws {
        let fixture = try VaultFixture()
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: fixture.target.path(percentEncoded: false))
        #expect(throws: InjectedFault.self) { try fixture.store(crashAt: .verified).protect(fixture.target) }
        #expect(try fixture.store().repair().completed.count == 1)
        try fixture.expectFullyProtected(mode: 0o400)
    }

    @Test(arguments: [0, 1, 3389, 2_000_000])
    func addSizes(size: Int) throws {
        let fixture = try VaultFixture(size: size)
        _ = try fixture.store().protect(fixture.target)
        try fixture.expectFullyProtected()
    }

    @Test(arguments: CrashPoint.allCases)
    func crashAfterCommitCompletesOnRepair(step: CrashPoint) throws {
        let fixture = try VaultFixture()
        #expect(throws: InjectedFault.self) { try fixture.store(crashAt: step).protect(fixture.target) }

        try fixture.expectFullyProtected(linked: false)
        if step == .stored || step == .verified {
            #expect(try Data(contentsOf: fixture.target) == fixture.content)
        }
        #expect(try fixture.catalog().links.allSatisfy { !$0.isPlaced })

        let report = try fixture.store().repair()
        #expect(report.completed.count == 1)
        try fixture.expectFullyProtected()
        #expect(try fixture.store().repair().isEmpty)
    }

    @Test func repairDiscardsAnAddWhoseDocumentFailsItsCheck() throws {
        let fixture = try VaultFixture()
        let fileID = "0123456789abcdef"
        let full = try StoreCrypto.seal(fixture.content, id: fileID, to: fixture.keys.publicKeys)
        let deviceOnly = StoreDocument(id: fileID, recipients: [full.recipients[0]], sealed: full.sealed)
        try fixture.database.insert(
            file: VaultFile(id: fileID, name: "credentials", size: fixture.content.count, mode: 0o600, added: Date()),
            document: deviceOnly,
            link: VaultLink(id: "fedcba9876543210", fileID: fileID, path: "~/.aws/credentials", added: Date())
        )
        let report = try fixture.store().repair()
        #expect(report.discarded == [fileID])
        try fixture.expectOriginalIntact()
    }

    @Test func repairRemovesTemporaryFiles() throws {
        let fixture = try VaultFixture()
        _ = try fixture.store().protect(fixture.target)
        try Data("x".utf8).write(to: fixture.paths.supportDirectory.appending(path: ".config.json.tmp-aaaa"))
        let report = try fixture.store().repair()
        #expect(report.removedFiles == [".config.json.tmp-aaaa"])
        try fixture.expectFullyProtected()
    }

    @Test func refusesUnprotectablePaths() throws {
        let fixture = try VaultFixture()
        let store = fixture.store()

        let directory = fixture.home.url.appending(path: "dir")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #expect(throws: VaultStoreError.notRegularFile("~/dir")) { try store.protect(directory) }

        let big = fixture.home.url.appending(path: "big")
        try writeFile(fakeContent(VaultStore.maxFileSize + 1), at: big)
        #expect(throws: VaultStoreError.tooLarge("~/big")) { try store.protect(big) }

        let link = fixture.home.url.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.target)
        #expect(throws: VaultStoreError.notRegularFile("~/link")) { try store.protect(link) }

        let mountLink = fixture.home.url.appending(path: "mountlink")
        try FileManager.default.createSymbolicLink(
            atPath: mountLink.path(percentEncoded: false),
            withDestinationPath: fixture.paths.mountedFile(linkID: "0123456789abcdef", name: "x").path(percentEncoded: false)
        )
        #expect(throws: VaultStoreError.alreadyProtected("~/mountlink")) { try store.protect(mountLink) }

        let onMount = fixture.paths.mountPoint.appending(path: "0123456789abcdef/x")
        try writeFile(fakeContent(3), at: onMount)
        #expect(throws: VaultStoreError.onMount(fixture.paths.tildePath(onMount))) { try store.protect(onMount) }

        #expect(try fixture.catalog() == VaultCatalog())

        _ = try store.protect(fixture.target)
        try FileManager.default.removeItem(at: fixture.target)
        try writeFile(fakeContent(4), at: fixture.target)
        #expect(throws: VaultStoreError.alreadyProtected("~/.aws/credentials")) { try store.protect(fixture.target) }
    }

    @Test func updateReencrypts() throws {
        let fixture = try VaultFixture()
        let entry = try fixture.store().protect(fixture.target)
        let before = try fixture.database.document(fileID: entry.file.id)
        let newContent = Data(fakeContent(300).map { $0 ^ 0x5A })
        let updated = try fixture.store().update(fileID: entry.file.id, content: newContent)
        #expect(updated.file.id == entry.file.id)
        #expect(updated.file.size == 300)
        #expect(try fixture.database.file(id: entry.file.id)?.size == 300)
        #expect(try fixture.database.document(fileID: entry.file.id) != before)
        let (device, recovery) = try fixture.vault.decryptBoth(fileID: entry.file.id)
        #expect(device == newContent)
        #expect(recovery == newContent)
        #expect(throws: VaultDatabaseError.fileNotFound("0000000000000000")) {
            try fixture.store().update(fileID: "0000000000000000", content: Data())
        }
    }

    @Test func updateOfADeletedFileChangesNothing() throws {
        let fixture = try VaultFixture()
        let entry = try fixture.store().protect(fixture.target)
        _ = try fixture.store().delete(fileID: entry.file.id)
        #expect(throws: VaultStoreError.fileDeleted(entry.file.id)) {
            try fixture.store().update(fileID: entry.file.id, content: fakeContent(5))
        }
        _ = try fixture.store().undelete(fileID: entry.file.id)
        try fixture.expectFullyProtected()
    }

    @Test func reimportTakesInAPlainFileThatReplacedTheLink() throws {
        let fixture = try VaultFixture()
        let entry = try fixture.store().protect(fixture.target)
        try FileManager.default.removeItem(at: fixture.target)
        let replacement = fakeContent(77)
        try writeFile(replacement, at: fixture.target)
        let updated = try fixture.store().reimport(fixture.target)
        #expect(updated.file.id == entry.file.id)
        #expect(updated.file.size == 77)
        #expect(isSymlink(fixture.target))
        #expect(try fixture.vault.decryptBoth(fileID: entry.file.id).0 == replacement)
        #expect(LinkCheck.problems(try fixture.catalog(), paths: fixture.paths).isEmpty)
    }
}

extension CrashPoint: CustomTestStringConvertible {
    public var testDescription: String { "\(self)" }
}

@Suite struct NewFileAtADeletedPathTests {
    private func deletedThenReplaced(_ fixture: VaultFixture) throws -> (deleted: FileEntry, newContent: Data) {
        let store = fixture.store()
        let first = try store.protect(fixture.target, groups: ["aws"])
        let deleted = try store.delete(fileID: first.file.id)
        let newContent = fakeContent(77)
        try FileManager.default.removeItem(at: fixture.target)
        try writeFile(newContent, at: fixture.target)
        return (deleted, newContent)
    }

    @Test func aPlainFileAtADeletedFilesPathIsProtectedAsANewFile() throws {
        let fixture = try VaultFixture()
        let (deleted, newContent) = try deletedThenReplaced(fixture)
        let before = try VaultRecoveryReader.read(at: fixture.paths.databaseFile).first { $0.file.id == deleted.file.id }?.ciphertext

        let added = try fixture.store().protect(fixture.target)

        #expect(added.file.id != deleted.file.id)
        #expect(added.file.state == .active)
        #expect(added.links.map(\.path) == ["~/.aws/credentials"])
        #expect(isSymlink(fixture.target))
        let (device, recovery) = try fixture.vault.decryptBoth(fileID: added.file.id)
        #expect(device == newContent && recovery == newContent)
        let catalog = try fixture.catalog()
        #expect(catalog.file(id: deleted.file.id)?.state == .deleted)
        #expect(catalog.links(of: deleted.file.id).isEmpty)
        #expect(catalog.activeLink(path: "~/.aws/credentials")?.fileID == added.file.id)
        let recoverable = try #require(try VaultRecoveryReader.read(at: fixture.paths.databaseFile).first { $0.file.id == deleted.file.id })
        #expect(recoverable.links.isEmpty)
        #expect(recoverable.ciphertext == before)
        let document = try StoreDocument.decode(recoverable.ciphertext)
        #expect(try contents(of: StoreCrypto.decrypt(document, expectedID: deleted.file.id, recovery: fixture.keys.recovery)) == fixture.content)
    }

    @Test func theDeletedFileIsPurgedWithoutTouchingTheNewLink() throws {
        let fixture = try VaultFixture()
        let (deleted, newContent) = try deletedThenReplaced(fixture)
        let store = fixture.store()
        let added = try store.protect(fixture.target)
        #expect(throws: VaultStoreError.noLink(deleted.file.id)) { try store.undelete(fileID: deleted.file.id) }

        let purged = try store.purge(fileID: deleted.file.id)

        #expect(purged.links.isEmpty)
        #expect(try fixture.catalog().files.map(\.id) == [added.file.id])
        #expect(isSymlink(fixture.target))
        #expect(try fixture.vault.decryptBoth(fileID: added.file.id).0 == newContent)
    }

    @Test func aFailedAddPutsTheDeletedFilesLinkBack() throws {
        let fixture = try VaultFixture()
        let (deleted, newContent) = try deletedThenReplaced(fixture)
        let parent = fixture.target.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parent.path(percentEncoded: false))
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path(percentEncoded: false)) }

        #expect(throws: FileIOError.self) { try fixture.store().protect(fixture.target) }

        let catalog = try fixture.catalog()
        #expect(catalog.files.map(\.id) == [deleted.file.id])
        #expect(catalog.links(of: deleted.file.id) == deleted.links)
        #expect(try Data(contentsOf: fixture.target) == newContent)
    }

    @Test func aLinkOfAnActiveFileIsNeverReplaced() throws {
        let fixture = try VaultFixture()
        let store = fixture.store()
        let active = try store.protect(fixture.target)
        try FileManager.default.removeItem(at: fixture.target)
        try writeFile(fakeContent(9), at: fixture.target)
        #expect(throws: VaultStoreError.alreadyProtected("~/.aws/credentials")) { try store.protect(fixture.target) }

        let file = VaultFile(id: "00112233aabbccdd", name: "x", size: 1, mode: 0o600, added: Date())
        let link = VaultLink(id: "44556677eeff0011", fileID: file.id, path: "~/x", added: Date())
        let document = try StoreDocument.decode(try #require(
            try VaultRecoveryReader.read(at: fixture.paths.databaseFile).first?.ciphertext))
        #expect(throws: VaultDatabaseError.fileActive(active.file.id)) {
            try fixture.database.insert(file: file, document: document, link: link, replacing: active.links)
        }
        #expect(try fixture.catalog().files.map(\.id) == [active.file.id])
        #expect(try fixture.catalog().links == active.links)
    }
}

extension VaultStoreTests {
    @Test func reopenedVaultFilesExcludeClearContentAndKeys() throws {
        let fixture = try VaultFixture()
        let id = try fixture.store().protect(fixture.target).file.id
        let document = try fixture.vault.reopen().document(fileID: id)
        let key = try StoreCrypto.unwrapFileKey(document, expectedID: id, device: fixture.keys.device)
        defer { key.wipe() }
        let output = try StoreCrypto.open(document, expectedID: id, fileKey: key)
        defer { output.wipe() }
        #expect(try contents(of: output) == fixture.content)

        let markers = [fixture.content, try contents(of: key), fixture.vault.integrityKey.withUnsafeBytes { Data($0) }]
        let files = try FileManager.default.contentsOfDirectory(at: fixture.paths.supportDirectory, includingPropertiesForKeys: nil)
        #expect(files.contains { $0.lastPathComponent == fixture.paths.databaseFile.lastPathComponent })
        for file in files {
            let data = try Data(contentsOf: file)
            for marker in markers {
                #expect(data.range(of: marker) == nil)
                #expect(data.range(of: marker.base64EncodedData()) == nil)
            }
        }
    }
}

extension VaultStoreTests {
    @Test func failedReviveDoesNotActivateTheOldContent() throws {
        let fixture = try VaultFixture()
        let entry = try fixture.store().protect(fixture.target)
        let deleted = try fixture.store().delete(fileID: entry.file.id)
        try FileManager.default.removeItem(at: fixture.target)
        let replacement = fakeContent(13)
        try writeFile(replacement, at: fixture.target)
        let connection = fixture.database.connection
        try connection.execute("""
            CREATE TRIGGER refuse_version BEFORE INSERT ON versions BEGIN
                SELECT RAISE(ABORT, 'cannot insert a version');
            END;
            """)
        let previous = try VaultDatabase.backupVersion(of: connection)
        #expect(throws: VaultDatabaseError.self) { try fixture.store().revive(fileID: entry.file.id, from: fixture.target) }
        #expect(try VaultDatabase.backupVersion(of: connection) == previous)
        #expect(try fixture.store().entry(fileID: entry.file.id) == deleted)
        #expect(try fixture.catalog().versions.isEmpty)
        #expect(try Data(contentsOf: fixture.target) == replacement)
    }

    @Test func reimportRevokesOldContentEvenIfLinkRepairFails() throws {
        let fixture = try VaultFixture()
        let entry = try fixture.store().protect(fixture.target)
        let grants = GrantTable()
        let previous = try SecureBytes(count: 32)
        grants.add(fileID: entry.file.id, plaintext: previous, source: .open, expiry: .at(.distantFuture))
        try FileManager.default.removeItem(at: fixture.target)
        let replacement = fakeContent(77)
        try writeFile(replacement, at: fixture.target)
        fixture.database.bind(grants: grants, recordEnd: { _ in }, checkpointFailed: { Issue.record("\($0)") })
        grants.observeEnds { [target = fixture.target] ended in
            #expect(ended.map(\.reason) == [.updated])
            #expect(unlink(target.path) == 0)
        }
        #expect(throws: FileIOError.self) { try fixture.store().reimport(fixture.target) }
        #expect(previous.wiped)
        #expect(try fixture.vault.decryptBoth(fileID: entry.file.id).0 == replacement)
    }
}
