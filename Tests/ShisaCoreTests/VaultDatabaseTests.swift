import CryptoKit
import Foundation
import SQLite3
import Synchronization
import Testing
@testable import ShisaCore

private func raw(_ paths: VaultPaths) throws -> SQLiteConnection {
    try SQLiteConnection(url: paths.databaseFile, mode: .readWrite)
}

private func checkpoint(_ connection: SQLiteConnection) throws {
    try connection.execute("PRAGMA wal_checkpoint(TRUNCATE)")
}

private func addFile(_ fixture: VaultFixture, at relative: String = ".aws/credentials", content: Data? = nil) throws -> FileEntry {
    let url = fixture.home.url.appending(path: relative)
    if relative != ".aws/credentials" || content != nil { try writeFile(content ?? fakeContent(50), at: url) }
    return try fixture.store().protect(url)
}

@Suite struct VaultDatabaseSchemaTests {
    @Test func schemaAndSettingsFollowTheSpec() throws {
        let fixture = try VaultFixture()
        _ = try addFile(fixture)
        let connection = try raw(fixture.paths)
        func columns(_ table: String) throws -> [String] {
            try connection.query("SELECT name FROM pragma_table_info('\(table)')").compactMap { $0.first?.textValue }
        }
        #expect(try columns("meta") == ["k", "v", "mac"])
        #expect(try columns("keys") == ["role", "type", "mlkem_public", "ec_public", "added", "mac"])
        #expect(try columns("files") == ["id", "name", "size", "mode", "added", "updated", "state", "deleted_at", "ciphertext", "mac"])
        #expect(try columns("links") == ["id", "file_id", "path", "dev", "ino", "added", "seen", "mac"])
        #expect(try columns("folders") == ["id", "path", "added", "mac"])
        #expect(try columns("file_groups") == ["file_id", "grp", "mac"])
        #expect(try columns("folder_groups") == ["folder_id", "grp", "mac"])
        #expect(try columns("groups") == ["name", "unlock_together", "changed", "mac"])
        #expect(try connection.query("PRAGMA journal_mode") == [[.text("wal")]])
        let foreignKeys = try connection.query("SELECT \"table\", \"from\", \"to\" FROM pragma_foreign_key_list('links')")
        #expect(foreignKeys == [[.text("files"), .text("file_id"), .text("id")]])
        #expect(try connection.query("SELECT \"table\", \"from\", \"to\" FROM pragma_foreign_key_list('file_groups')")
            == [[.text("files"), .text("file_id"), .text("id")]])
        #expect(try connection.query("SELECT \"table\", \"from\", \"to\" FROM pragma_foreign_key_list('folder_groups')")
            == [[.text("folders"), .text("folder_id"), .text("id")]])
        let meta = try connection.query("SELECT k, v FROM meta ORDER BY k")
        #expect(meta.map { $0[0] } == [.text("created"), .text("epoch"), .text("format")])
        #expect(meta[2][1] == .blob(Data("5".utf8)))
        #expect(meta[1][1] == .blob(Data("1".utf8)))
        let macs = try connection.query("SELECT length(mac) FROM meta UNION ALL SELECT length(mac) FROM keys "
            + "UNION ALL SELECT length(mac) FROM files UNION ALL SELECT length(mac) FROM links")
        #expect(macs.count == 3 + 2 + 1 + 1)
        #expect(macs.allSatisfy { $0 == [.integer(32)] })
        let wal = URL(filePath: fixture.paths.databaseFile.path(percentEncoded: false) + "-wal")
        let walSize = (try? FileManager.default.attributesOfItem(atPath: wal.path(percentEncoded: false))[.size] as? Int) ?? 0
        #expect(walSize == 0, "every write transaction ends with a TRUNCATE checkpoint")
    }

    @Test func createRefusesAnExistingFile() throws {
        let home = try TempHome()
        let vault = try TestVault(paths: home.paths)
        #expect(throws: VaultDatabaseError.exists(home.paths.databaseFile.path(percentEncoded: false))) {
            try VaultDatabase.create(at: home.paths.databaseFile, integrityKey: vault.integrityKey, recipients: vault.keys.publicKeys, epoch: 1)
        }
        #expect(try vault.reopen().epoch == 1)
    }

    @Test func openRefusesAMissingStore() throws {
        let home = try TempHome()
        #expect(throws: VaultDatabaseError.missing(home.paths.databaseFile.path(percentEncoded: false))) {
            try VaultDatabase.open(at: home.paths.databaseFile, integrityKey: SymmetricKey(size: .bits256))
        }
    }

    @Test func rowMACEncodingIsFixed() {
        let key = SymmetricKey(data: Data(repeating: 7, count: 32))
        let a = RowMAC.compute(table: "links", columns: [.text("ab"), .null, .integer(1)], key: key)
        let b = RowMAC.compute(table: "links", columns: [.text("a"), .text("b"), .integer(1)], key: key)
        let c = RowMAC.compute(table: "files", columns: [.text("ab"), .null, .integer(1)], key: key)
        let d = RowMAC.compute(table: "links", columns: [.blob(Data("ab".utf8)), .null, .integer(1)], key: key)
        #expect(Set([a, b, c, d]).count == 4)
        #expect(RowMAC.verify(a, table: "links", columns: [.text("ab"), .null, .integer(1)], key: key))
        #expect(RowMAC.encode(.integer(-1)) == Data([1, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]))
        #expect(RowMAC.encode(.text("é")) == Data([2, 0, 0, 0, 0, 0, 0, 0, 2, 0xC3, 0xA9]))
    }
}

@Suite struct VaultDatabaseTransactionTests {
    @Test func aFailureMidAddLeavesNothing() throws {
        let fixture = try VaultFixture()
        let entry = try addFile(fixture)
        let takenLinkID = try #require(entry.links.first?.id)
        let fileID = "0123456789abcdef"
        let document = try StoreCrypto.seal(fakeContent(9), id: fileID, to: fixture.keys.publicKeys)
        #expect(throws: VaultDatabaseError.self) {
            try fixture.database.insert(
                file: VaultFile(id: fileID, name: "x", size: 9, mode: 0o600, added: Date()), document: document,
                link: VaultLink(id: takenLinkID, fileID: fileID, path: "~/x", added: Date())
            )
        }
        #expect(try fixture.database.file(id: fileID) == nil)
        #expect(try fixture.catalog().files.map(\.id) == [entry.file.id])
        let count = try raw(fixture.paths).query("SELECT count(*) FROM files")
        #expect(count == [[.integer(1)]])
    }

    @Test func aFailedAddThroughTheStoreLeavesNoRows() throws {
        let fixture = try VaultFixture()
        let parent = fixture.target.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parent.path(percentEncoded: false))
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path(percentEncoded: false)) }
        #expect(throws: (any Error).self) { try fixture.store().protect(fixture.target) }
        #expect(try raw(fixture.paths).query("SELECT (SELECT count(*) FROM files) + (SELECT count(*) FROM links)") == [[.integer(0)]])
    }
}

@Suite struct RowMACTamperTests {
    @Test func aChangedMetaRowStopsOpen() throws {
        let fixture = try VaultFixture()
        try raw(fixture.paths).run("UPDATE meta SET v = ? WHERE k = 'epoch'", [.blob(Data("0".utf8))])
        #expect(throws: VaultDatabaseError.integrity(IntegrityFailure(table: "meta", key: "epoch"))) { try fixture.vault.reopen() }
    }

    @Test func aChangedRecoveryKeyStopsOpen() throws {
        let fixture = try VaultFixture()
        let attacker = try RecoveryKey.generate()
        try raw(fixture.paths).run(
            "UPDATE keys SET mlkem_public = ?, ec_public = ? WHERE role = 'recovery'",
            [.blob(attacker.publicKeys.mlkem.rawRepresentation), .blob(attacker.publicKeys.x25519.rawRepresentation)]
        )
        #expect(throws: VaultDatabaseError.integrity(IntegrityFailure(table: "keys", key: "recovery"))) { try fixture.vault.reopen() }
    }

    @Test func anotherIntegrityKeyStopsOpen() throws {
        let fixture = try VaultFixture()
        #expect(throws: VaultDatabaseError.self) {
            try VaultDatabase.open(at: fixture.paths.databaseFile, integrityKey: SymmetricKey(size: .bits256))
        }
    }

    @Test func aChangedFileRowIsAbsentAndReported() throws {
        let fixture = try VaultFixture()
        let entry = try addFile(fixture)
        let other = try addFile(fixture, at: ".kube/config")
        try raw(fixture.paths).run("UPDATE files SET size = 1 WHERE id = ?", [.text(entry.file.id)])
        let reopened = try fixture.vault.reopen()
        let catalog = try reopened.catalog()
        #expect(catalog.files.map(\.id) == [other.file.id])
        #expect(catalog.links.map(\.fileID) == [other.file.id])
        #expect(throws: VaultDatabaseError.fileNotFound(entry.file.id)) { try reopened.document(fileID: entry.file.id) }
        #expect(try reopened.link(id: entry.links[0].id) == nil)
        #expect(fixture.vault.integrity.all == [IntegrityFailure(table: "files", key: entry.file.id)])
    }

    @Test func aSwappedCiphertextIsAbsent() throws {
        let fixture = try VaultFixture()
        let first = try addFile(fixture)
        let second = try addFile(fixture, at: ".kube/config")
        try raw(fixture.paths).run(
            "UPDATE files SET ciphertext = (SELECT ciphertext FROM files WHERE id = ?) WHERE id = ?",
            [.text(second.file.id), .text(first.file.id)]
        )
        #expect(try fixture.vault.reopen().catalog().files.map(\.id) == [second.file.id])
    }

    @Test func aChangedLinkRowIsAbsentAndReported() throws {
        let fixture = try VaultFixture()
        let entry = try addFile(fixture)
        let linkID = entry.links[0].id
        try raw(fixture.paths).run("UPDATE links SET path = '~/.ssh/elsewhere' WHERE id = ?", [.text(linkID)])
        let reopened = try fixture.vault.reopen()
        #expect(try reopened.catalog().links.isEmpty)
        #expect(try reopened.catalog().files.map(\.id) == [entry.file.id])
        #expect(try reopened.link(id: linkID) == nil)
        _ = try reopened.catalog()
        #expect(fixture.vault.integrity.all == [IntegrityFailure(table: "links", key: linkID)])
    }

    @Test func aRowMovedToAnotherTableFails() throws {
        let key = SymmetricKey(size: .bits256)
        let columns: [SQLiteValue] = [.text("9f2c41d07ab3e655"), .blob(Data())]
        let mac = RowMAC.compute(table: "meta", columns: columns, key: key)
        #expect(!RowMAC.verify(mac, table: "keys", columns: columns, key: key))
    }
}

@Suite struct ReadOnlyCopyTests {
    @Test func aCopyOpensImmutableAndReadOnly() throws {
        let fixture = try VaultFixture()
        let entry = try addFile(fixture)
        let backup = fixture.home.url.appending(path: "backup", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        let copy = backup.appending(path: VaultDatabase.fileName)
        try FileManager.default.copyItem(at: fixture.paths.databaseFile, to: copy)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: copy.path(percentEncoded: false))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: backup.path(percentEncoded: false))
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backup.path(percentEncoded: false)) }
        let before = try Data(contentsOf: copy)

        let files = try VaultRecoveryReader.read(at: copy)
        #expect(files.map(\.file.id) == [entry.file.id])
        #expect(files[0].links.map(\.path) == ["~/.aws/credentials"])
        let plaintext = try StoreCrypto.decrypt(StoreDocument.decode(files[0].ciphertext), expectedID: entry.file.id,
                                                recovery: fixture.keys.recovery)
        #expect(try contents(of: plaintext) == fixture.content)
        #expect(try FileManager.default.contentsOfDirectory(atPath: backup.path(percentEncoded: false)) == [VaultDatabase.fileName])
        #expect(try Data(contentsOf: copy) == before)
    }

    @Test func aMissingCopyIsAClearError() throws {
        let home = try TempHome()
        let missing = home.url.appending(path: "nothing/vault.sqlite")
        #expect(throws: VaultDatabaseError.missing(missing.path(percentEncoded: false))) { try VaultRecoveryReader.read(at: missing) }
    }
}

@Suite struct RemoveInThreeStepsTests {
    @Test func deleteUndeleteAndPurge() throws {
        let fixture = try VaultFixture()
        let entry = try addFile(fixture)
        let id = entry.file.id

        #expect(throws: VaultStoreError.fileActive(id)) { try fixture.store().purge(fileID: id) }
        #expect(throws: VaultDatabaseError.fileActive(id)) { try fixture.database.purge(fileID: id) }

        let deleted = try fixture.store().delete(fileID: id, now: Date(timeIntervalSince1970: 1_800_000_000.5))
        #expect(deleted.file.state == .deleted)
        #expect(deleted.file.deletedAt == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(deleted.links.count == 1, "delete keeps the links; they resolve to no file")
        #expect(throws: VaultDatabaseError.fileDeleted(id)) { try fixture.database.document(fileID: id) }
        #expect(try fixture.catalog().activeLinks.isEmpty)

        let undeleted = try fixture.store().undelete(fileID: id)
        #expect(undeleted.file.state == .active)
        #expect(undeleted.file.deletedAt == nil)
        #expect(try fixture.vault.decryptBoth(fileID: id).1 == fixture.content)

        _ = try fixture.store().delete(fileID: id)
        let purged = try fixture.store().purge(fileID: id)
        #expect(purged.file.id == id)
        #expect(try fixture.catalog() == VaultCatalog())
        #expect(!isSymlink(fixture.target), "purge removes links that still point at the purged file")
        #expect(try raw(fixture.paths).query("SELECT count(*) FROM links") == [[.integer(0)]])
        #expect(throws: VaultDatabaseError.fileNotFound(id)) { try fixture.store().undelete(fileID: id) }
    }

    @Test func unprotectMarksDeletedAndRemovesTheLink() throws {
        let fixture = try VaultFixture()
        let entry = try addFile(fixture)
        #expect(throws: VaultDatabaseError.linkNotFound("aaaaaaaaaaaaaaaa")) {
            try fixture.database.markDeleted(fileID: entry.file.id, removingLink: "aaaaaaaaaaaaaaaa")
        }
        let file = try fixture.database.markDeleted(fileID: entry.file.id, removingLink: entry.links[0].id)
        #expect(file.state == .deleted)
        #expect(try fixture.catalog().links.isEmpty)
    }

    @Test func undeleteRefusesAnUnprotectedFile() throws {
        let fixture = try VaultFixture()
        let entry = try addFile(fixture)
        try fixture.database.markDeleted(fileID: entry.file.id, removingLink: entry.links[0].id)
        #expect(throws: VaultStoreError.noLink(entry.file.id)) { try fixture.store().undelete(fileID: entry.file.id) }
        #expect(try fixture.database.file(id: entry.file.id)?.state == .deleted)
    }

}

@Suite struct LinkMoveTests {
    @Test func aMovedLinkIsFoundByDeviceAndInode() throws {
        let fixture = try VaultFixture()
        let entry = try addFile(fixture)
        let link = entry.links[0]
        let moved = fixture.home.url.appending(path: "elsewhere/creds")
        try FileManager.default.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: fixture.target, to: moved)

        let locator = LinkLocator(paths: fixture.paths)
        guard case .moved(let placement) = locator.locate(link, name: "credentials") else {
            Issue.record("expected the link to be found at its new place, got \(locator.locate(link, name: "credentials"))")
            return
        }
        #expect(placement.path == "~/elsewhere/creds")
        #expect(placement.inode == link.inode)
        #expect(locator.currentPath(link, name: "credentials") == "~/elsewhere/creds")

        let scan = LinkCheck.scan(try fixture.catalog(), paths: fixture.paths)
        #expect(scan.problems.isEmpty)
        #expect(scan.moved == [MovedLink(linkID: link.id, placement: placement)])

        let updated = try fixture.database.updateLink(id: link.id, path: placement.path, device: placement.device, inode: placement.inode,
                                                      seen: Date())
        #expect(updated.path == "~/elsewhere/creds")
        #expect(try fixture.vault.reopen().link(id: link.id)?.path == "~/elsewhere/creds")
        guard case .inPlace = locator.locate(updated, name: "credentials") else {
            Issue.record("expected the updated link to be in place")
            return
        }
        let rescan = LinkCheck.scan(try fixture.catalog(), paths: fixture.paths)
        #expect(rescan.moved.isEmpty && rescan.problems.isEmpty && rescan.unsettled.isEmpty)
    }

    @Test func missingReplacedAndWrongTargetAreProblems() throws {
        let fixture = try VaultFixture()
        let first = try addFile(fixture)
        let second = try addFile(fixture, at: ".kube/config")
        let third = try addFile(fixture, at: ".netrc")

        try FileManager.default.removeItem(at: fixture.target)
        let kube = fixture.home.url.appending(path: ".kube/config")
        try FileManager.default.removeItem(at: kube)
        try writeFile(fakeContent(4), at: kube)
        let netrc = fixture.home.url.appending(path: ".netrc")
        try FileManager.default.removeItem(at: netrc)
        try FileManager.default.createSymbolicLink(atPath: netrc.path(percentEncoded: false), withDestinationPath: "/etc/hosts")

        let problems = LinkCheck.problems(try fixture.catalog(), paths: fixture.paths)
        #expect(problems.sorted { $0.path < $1.path } == [
            LinkProblem(linkID: first.links[0].id, fileID: first.file.id, path: "~/.aws/credentials", kind: .missing),
            LinkProblem(linkID: second.links[0].id, fileID: second.file.id, path: "~/.kube/config", kind: .replaced),
            LinkProblem(linkID: third.links[0].id, fileID: third.file.id, path: "~/.netrc", kind: .wrongTarget),
        ].sorted { $0.path < $1.path })
    }

    @Test func aCopyOfALinkActsAsTheSameLink() throws {
        let fixture = try VaultFixture()
        let entry = try addFile(fixture)
        let copy = fixture.home.url.appending(path: "copy")
        try FileManager.default.createSymbolicLink(
            atPath: copy.path(percentEncoded: false),
            withDestinationPath: try FileManager.default.destinationOfSymbolicLink(atPath: fixture.target.path(percentEncoded: false))
        )
        guard case .inPlace(let placement) = LinkLocator(paths: fixture.paths).locate(entry.links[0], name: "credentials") else {
            Issue.record("the original link is still in place")
            return
        }
        #expect(placement.path == "~/.aws/credentials")
    }
}

@Suite struct VaultGrantCommitTests {
    enum Change: CaseIterable, Sendable {
        case update, reimport, revive, delete, remove, unprotect

        var reason: GrantEndReason {
            switch self {
            case .update, .reimport, .revive: .updated
            case .delete, .remove: .deleted
            case .unprotect: .unprotected
            }
        }
    }

    @Test(arguments: Change.allCases, [SQLITE_BUSY, SQLITE_LOCKED])
    func revokesAccessBeforeFailedCheckpoint(_ change: Change, checkpointError: Int32) throws {
        let fixture = try GateFixture(settings: GateSettings(config: Config()), sizes: [52])
        let store = fixture.vault.store
        let database = store.database
        let grants = fixture.grants
        let file = fixture.entries[0]
        let id = file.id
        let target = store.paths.expand(file.path)
        let replacement = fakeContent(29)
        let old = try SecureBytes(count: file.size)
        grants.add(fileID: id, plaintext: old, source: .open, expiry: .at(.distantFuture))
        let handle = try fixture.volume.open(path: fixture.path(file), flags: O_RDONLY, callerUID: getuid()).get()
        defer { fixture.volume.release(handle: handle) }
        #expect(try fixture.readAll(handle: handle, size: file.size).get().count == file.size)
        if change == .revive { try database.markDeleted(fileID: id) }
        if change == .reimport || change == .revive {
            try FileManager.default.removeItem(at: target)
            try writeFile(replacement, at: target)
        }

        let audit = Mutex<[EndedGrant]>([])
        let failures = Mutex<[Int32]>([])
        let connection = database.connection
        database.bind(grants: grants, recordEnd: { end in audit.withLock { $0.append(end) } }, checkpointFailed: { error in
            guard case VaultDatabaseError.database(let failure) = error else {
                Issue.record(error)
                return
            }
            failures.withLock { $0.append(failure.code) }
            if checkpointError == SQLITE_LOCKED {
                do { try connection.execute("ROLLBACK") } catch { Issue.record(error) }
            }
        })
        let pending = grants.approvalEpoch
        let reader = try raw(store.paths)
        if checkpointError == SQLITE_BUSY { try reader.execute("BEGIN; SELECT * FROM files") }
        let committed = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        grants.observeEnds { ended in
            #expect(ended.map(\.reason) == [change.reason])
            committed.signal()
            #expect(resume.wait(timeout: .now() + 5) == .success)
        }
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { finished.signal() }
            do {
                switch change {
                case .update: _ = try store.update(fileID: id, content: replacement)
                case .reimport: _ = try store.reimport(target)
                case .revive: _ = try store.revive(fileID: id, from: target)
                case .delete: _ = try store.delete(fileID: id)
                case .remove: try database.markRemoved(fileID: id, linkID: file.linkID)
                case .unprotect: try database.markDeleted(fileID: id, removingLink: file.linkID)
                }
            } catch {
                Issue.record(error)
            }
        }
        do {
            defer { resume.signal() }
            try #require(committed.wait(timeout: .now() + 5) == .success)
            let current = try #require(try database.file(id: id))
            #expect(current.state == (change.reason == .updated ? .active : .deleted))
            if change.reason == .updated { #expect(current.size == replacement.count) }
            #expect(failures.withLock { $0.isEmpty })
            #expect(old.wiped)
            #expect(fixture.readAll(handle: handle, size: file.size) == .failure(.permissionDenied))
            let stale = try SecureBytes(count: file.size)
            let grant = NewGrant(fileID: id, plaintext: stale, source: .open, expiry: .at(.distantFuture))
            #expect(grants.install([grant], epoch: pending) == nil)
            #expect(stale.wiped)
            if checkpointError == SQLITE_LOCKED { try connection.execute("BEGIN IMMEDIATE") }
        }
        try #require(finished.wait(timeout: .now() + 5) == .success)
        #expect(audit.withLock { $0.map(\.reason) } == [change.reason])
        #expect(failures.withLock { !$0.isEmpty && $0.allSatisfy { $0 == checkpointError } })
        if checkpointError == SQLITE_BUSY { try reader.execute("ROLLBACK") }
        try database.connection.truncateWAL()
        if change.reason == .updated {
            #expect(try database.catalog().versions(of: id).count == 1)
            #expect(try fixture.vault.decryptBoth(fileID: id).0 == replacement)
        }
    }

    @Test func aChangeWithoutAnActiveGrantCancelsOnlyAffectedApprovals() throws {
        let fixture = try VaultFixture()
        let entry = try addFile(fixture)
        let grants = GrantTable()
        fixture.database.bind(grants: grants, recordEnd: { _ in Issue.record("No active grant") },
                              checkpointFailed: { Issue.record($0) })
        let pending = grants.approvalEpoch
        _ = try fixture.store().update(fileID: entry.file.id, content: fakeContent(24))
        #expect(!grants.isCurrent(pending, fileIDs: [entry.file.id], endOnLock: false))
        #expect(grants.isCurrent(pending, fileIDs: ["other"], endOnLock: false))
    }

    @Test func failedCommitKeepsTheOldContentButRequiresNewApproval() throws {
        let fixture = try VaultFixture()
        let entry = try addFile(fixture)
        let database = fixture.database
        let grants = GrantTable()
        let ended = Mutex<[EndedGrant]>([])
        database.bind(grants: grants, recordEnd: { end in ended.withLock { $0.append(end) } },
                      checkpointFailed: { Issue.record($0) })
        let old = try SecureBytes(count: 32)
        grants.add(fileID: entry.file.id, plaintext: old, source: .open, expiry: .at(.distantFuture))
        let pending = grants.approvalEpoch
        #expect(throws: VaultDatabaseError.linkNotFound("missing")) {
            try database.markDeleted(fileID: entry.file.id, removingLink: "missing")
        }
        #expect(!old.wiped)
        #expect(grants.isCurrent(pending, fileIDs: [entry.file.id], endOnLock: true))
        try database.connection.execute("""
            CREATE TABLE deferred_link (owner TEXT REFERENCES files(id) DEFERRABLE INITIALLY DEFERRED);
            CREATE TRIGGER fail_commit AFTER UPDATE ON files BEGIN
                INSERT INTO deferred_link VALUES ('missing');
            END;
            """)
        #expect(throws: VaultDatabaseError.self) {
            try fixture.store().update(fileID: entry.file.id, content: fakeContent(71))
        }
        #expect(old.wiped)
        #expect(!grants.isCurrent(pending, fileIDs: [entry.file.id], endOnLock: true))
        #expect(ended.withLock { $0.map(\.reason) } == [.updated])
        #expect(try database.catalog().versions.isEmpty)
        #expect(try fixture.vault.decryptBoth(fileID: entry.file.id).0 == fixture.content)
    }
}
