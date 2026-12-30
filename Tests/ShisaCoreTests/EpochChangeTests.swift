import CryptoKit
import Foundation
import SQLite3
import Synchronization
import Testing
@testable import ShisaCore

private struct InjectedFailure: Error {}

/// A secret store that fails chosen operations, for failures injected into one step.
private final class FaultySecretStore: TestSecretItemStore {
    let inner = InMemorySecretStore()
    let failAdd = Mutex<Set<String>>([])
    let failDelete = Mutex<Bool>(false)
    let failUpgrade = Mutex(false)
    private let upgrades = Mutex(0)
    var upgradeCount: Int { upgrades.withLock { $0 } }

    func upgradeIntegrityKey(matching key: SymmetricKey, service: String) throws {
        upgrades.withLock { $0 += 1 }
        if failUpgrade.withLock({ $0 }) { throw SecretItemError.lockedRetryAfterUnlock }
        #expect(try readIntegrityKey(service: service) == key)
    }

    func read(service: String, account: String) throws -> Data? {
        try inner.read(service: service, account: account)
    }

    func add(service: String, account: String, data: Data) throws {
        if failAdd.withLock({ $0.contains(account) }) { throw SecretItemError.unexpected(status: -1) }
        try inner.add(service: service, account: account, data: data)
    }

    func delete(service: String, account: String) throws {
        if failDelete.withLock({ $0 }) { throw SecretItemError.unexpected(status: -2) }
        try inner.delete(service: service, account: account)
    }

    var count: Int { inner.count }
}

private final class ApprovalCounter: Sendable {
    private let calls = Mutex(0)
    let result: ApprovalResult

    init(_ result: ApprovalResult = .approved) {
        self.result = result
    }

    var count: Int { calls.withLock { $0 } }

    func approve() -> ApprovalResult {
        calls.withLock { $0 += 1 }
        return result
    }
}

/// A store at epoch 1 with active and deleted files, its two keychain groups in memory, and helpers that check which
/// state opens.
private final class EpochRig {
    let home: TempHome
    let names = SecretItemNames(servicePrefix: "tech.samma.apps.shisa.test")
    let oldItems = FaultySecretStore()
    let newItems = FaultySecretStore()
    let oldKey: SoftwareDeviceKey
    let recovery: RecoveryKey
    let integrityKey: SymmetricKey
    let audit: AuditLog
    let approvals: ApprovalCounter
    var plaintexts: [String: Data] = [:]
    var originals: [String: StoreDocument] = [:]
    var activeIDs: [String] = []

    init(active: Int = 3, deleted: Int = 1, approval: ApprovalResult = .approved) throws {
        home = try TempHome()
        oldKey = try SoftwareDeviceKey()
        recovery = try RecoveryKey.generate()
        audit = AuditLog(url: home.paths.auditLog)
        approvals = ApprovalCounter(approval)
        integrityKey = try VaultSecrets(store: oldItems, names: names).create(deviceKey: SoftwareEpochKeys.blobs(of: oldKey))
        let database = try VaultDatabase.create(
            at: home.paths.databaseFile, integrityKey: integrityKey,
            recipients: RecipientPublicKeys(device: oldKey.publicKeys, recovery: recovery.publicKeys), epoch: 1
        )
        for index in 0..<(active + deleted) {
            let id = VaultID.make()
            let content = randomContent(64 + index * 300)
            let document = try StoreCrypto.seal(content, id: id, to: database.recipients)
            let file = VaultFile(id: id, name: "secret-\(index)", size: content.count, mode: 0o600, added: Date())
            try database.insert(file: file, document: document,
                                link: VaultLink(id: VaultID.make(), fileID: id, path: "~/secret-\(index)", added: Date()))
            if index >= active { try database.markDeleted(fileID: id) } else { activeIDs.append(id) }
            plaintexts[id] = content
            originals[id] = document
        }
    }

    var oldSecrets: VaultSecrets { VaultSecrets(store: oldItems, names: names) }
    var newSecrets: VaultSecrets { VaultSecrets(store: newItems, names: names) }
    var database: URL { home.paths.databaseFile }
    var copyURL: URL { home.paths.supportDirectory.appending(path: "vault.sqlite.e1") }

    func keys() -> any EpochKeyProvider {
        let approvals = approvals
        return SoftwareEpochKeys { _ in approvals.approve() }
    }

    func change(keys: (any EpochKeyProvider)? = nil, stopAt: EpochChange.Point? = nil) -> EpochChange {
        var change = EpochChange(database: database, from: 1, to: 2, oldSecrets: oldSecrets, newSecrets: newSecrets,
                                 keys: keys ?? self.keys(), audit: audit, notify: { _ in })
        if let stopAt {
            change.stopAt = { point in if point == stopAt { throw InjectedFailure() } }
        }
        return change
    }

    func startup(_ epochs: SecurityEpochs, change: EpochChange? = nil) -> (EpochStartup, EpochChange?) {
        let old = oldSecrets
        let new = newSecrets
        let startup = EpochStartup(epochs: epochs, database: database, secrets: { $0 == 2 ? new : old }, keys: keys(), audit: audit,
                                   notify: { _ in })
        return (startup, change ?? startup.change)
    }

    func decrypt(_ database: VaultDatabase, device: SoftwareDeviceKey) throws {
        for (id, content) in plaintexts {
            let row = try #require(database.snapshot().files[id])
            let document = try StoreDocument.decode(row)
            #expect(try contents(of: StoreCrypto.decrypt(document, expectedID: id, device: device)) == content)
            #expect(try contents(of: StoreCrypto.decrypt(document, expectedID: id, recovery: recovery)) == content)
        }
    }

    /// The state before the change: epoch 1, the old items complete, every file opens with the old key.
    func expectOldStateOpens() throws {
        #expect(try oldSecrets.integrityKey() == integrityKey)
        let blobs = try oldSecrets.deviceKeyBlobs()
        #expect(blobs == SoftwareEpochKeys.blobs(of: oldKey))
        let database = try VaultDatabase.open(at: database, integrityKey: integrityKey)
        #expect(database.epoch == 1)
        #expect(database.recipients.device == oldKey.publicKeys)
        try decrypt(database, device: oldKey)
        let snapshot = try database.snapshot()
        for (id, document) in originals { #expect(snapshot.files[id] == (try document.encoded())) }
    }

    /// The state after the change: epoch 2, the new items, every file opens with the new key and the recovery key,
    /// the copy is kept and opens with the recovery key.
    @discardableResult
    func expectNewStateOpens(oldItemsGone: Bool = true) throws -> SoftwareDeviceKey {
        #expect(try newSecrets.integrityKey() == integrityKey)
        let newKey = try #require(SoftwareEpochKeys.key(of: newSecrets.deviceKeyBlobs()))
        #expect(newKey.publicKeys != oldKey.publicKeys)
        let database = try VaultDatabase.open(at: database, integrityKey: integrityKey)
        #expect(database.epoch == 2)
        #expect(database.recipients.device == newKey.publicKeys)
        #expect(database.recipients.recovery == recovery.publicKeys)
        try decrypt(database, device: newKey)
        let snapshot = try database.snapshot()
        #expect(Set(snapshot.files.keys) == Set(plaintexts.keys))
        for (id, original) in originals {
            let document = try StoreDocument.decode(try #require(snapshot.files[id]))
            #expect(document.sealed == original.sealed)
            #expect(document.recipients.filter { $0.type == RecipientType.recoveryMLKEMX25519 }
                == original.recipients.filter { $0.type == RecipientType.recoveryMLKEMX25519 })
            #expect(throws: StoreCryptoError.unwrapFailed) { try StoreCrypto.unwrapFileKey(document, expectedID: id, device: oldKey) }
        }
        try expectCopyRecovers()
        if oldItemsGone { #expect(oldItems.count == 0) }
        return newKey
    }

    func expectCopyRecovers() throws {
        let entries = try VaultRecoveryReader.read(at: copyURL)
        #expect(Set(entries.map(\.file.id)) == Set(plaintexts.keys))
        for entry in entries {
            let document = try StoreDocument.decode(entry.ciphertext)
            #expect(try contents(of: StoreCrypto.decrypt(document, expectedID: entry.file.id, recovery: recovery)) == plaintexts[entry.file.id])
            #expect(try contents(of: StoreCrypto.decrypt(document, expectedID: entry.file.id, device: oldKey)) == plaintexts[entry.file.id])
        }
        let copy = try VaultDatabase.inspectCopy(at: copyURL, integrityKey: integrityKey)
        #expect(copy.epoch == 1)
        #expect(copy.recipients.device == oldKey.publicKeys)
        #expect(try posixMode(copyURL) == 0o600)
    }

    func auditSteps() -> [(String, String)] {
        AuditLog.entries(at: audit.url).compactMap { entry in
            guard entry["event"] == .string("epoch_change"), case .string(let step)? = entry["step"],
                  case .string(let outcome)? = entry["outcome"] else { return nil }
            return (step, outcome)
        }
    }

    func rowCount() throws -> Int {
        let connection = try SQLiteConnection(url: database, mode: .readOnlyImmutable)
        guard case .integer(let count)? = try connection.query("SELECT COUNT(*) FROM files").first?.first else { return -1 }
        return Int(count)
    }
}

@Suite struct EpochChangeTests {
    @Test func promptCountsFilesAndOldVersionsApart() {
        #expect(EpochChange.contentCount([.file]) == "1 file")
        #expect(EpochChange.contentCount([.file, .file]) == "2 files")
        #expect(EpochChange.contentCount([.file, .version, .file, .version, .version]) == "2 files and 3 old versions")
        #expect(EpochChange.contentCount([.file, .version]) == "1 file and 1 old version")
    }

    @Test func movesEveryFileToTheNewKeyWithOneApproval() async throws {
        let rig = try EpochRig()
        try await rig.change().run()
        try rig.expectNewStateOpens()
        #expect(rig.approvals.count == 1)
        #expect(try rig.rowCount() == 4)
        let steps = rig.auditSteps()
        for step in EpochChange.Step.allCases {
            #expect(steps.contains { $0.0 == step.rawValue && $0.1 == "done" }, "no audit line for \(step.rawValue)")
        }
    }

    @Test func rewrapsKeptVersionsToTheNewKey() async throws {
        let rig = try EpochRig()
        let id = try #require(rig.activeIDs.first)
        let oldContent = try #require(rig.plaintexts[id])
        let newContent = randomContent(500)
        let before = try VaultDatabase.open(at: rig.database, integrityKey: rig.integrityKey)
        let document = try StoreCrypto.seal(newContent, id: id, to: before.recipients)
        let change = try before.replaceContent(fileID: id, document: document, size: newContent.count, cause: .update)
        rig.plaintexts[id] = newContent
        rig.originals[id] = document
        let versionID = change.version.id
        let oldCiphertext = try #require(try before.snapshot().versions[versionID]).ciphertext

        try await rig.change().run()
        let newKey = try rig.expectNewStateOpens()

        let after = try VaultDatabase.open(at: rig.database, integrityKey: rig.integrityKey)
        let sealed = try #require(try after.snapshot().versions[versionID])
        #expect(sealed.fileID == id)
        #expect(sealed.ciphertext != oldCiphertext)
        let kept = try after.versionDocument(id: versionID)
        #expect(try contents(of: StoreCrypto.decrypt(kept.document, expectedID: id, device: newKey)) == oldContent)
        #expect(try contents(of: StoreCrypto.decrypt(kept.document, expectedID: id, recovery: rig.recovery)) == oldContent)
        #expect(throws: StoreCryptoError.unwrapFailed) {
            try StoreCrypto.unwrapFileKey(kept.document, expectedID: id, device: rig.oldKey)
        }
        let current = try StoreDocument.decode(try #require(try after.snapshot().files[id]))
        #expect(try contents(of: StoreCrypto.decrypt(current, expectedID: id, device: newKey)) == newContent)
    }

    @Test func anEmptyVaultChangesToo() async throws {
        let rig = try EpochRig(active: 0, deleted: 0)
        try await rig.change().run()
        try rig.expectNewStateOpens()
    }

    @Test(arguments: EpochChange.Point.allCases)
    func aCrashAtEachStepResumesAtTheNextStart(point: EpochChange.Point) async throws {
        let rig = try EpochRig()
        await #expect(throws: EpochChange.InjectedStop.self) { try await rig.change(stopAt: point).run() }
        switch point {
        case .committed, .oldItemHalfDeleted, .oldItemsDeleted:
            try rig.expectNewStateOpens(oldItemsGone: point == .oldItemsDeleted)
        default:
            try rig.expectOldStateOpens()
        }
        let (startup, change) = rig.startup(SecurityEpochs(current: 2, previous: 1))
        try await startup.prepare(change: change)
        try rig.expectNewStateOpens()
        let prompts = rig.approvals.count
        let promptedBeforeTheStop: Set<EpochChange.Point> = [.rewrapped, .wrapsChecked, .storeCopied]
        #expect(prompts == (promptedBeforeTheStop.contains(point) ? 2 : 1))

        try await startup.prepare(change: change)
        #expect(rig.approvals.count == prompts)
        try rig.expectNewStateOpens()
    }

    @Test func failedDestinationUpgradeKeepsOldItemsAndRetriesWithoutAnotherPrompt() async throws {
        let rig = try EpochRig()
        rig.newItems.failUpgrade.withLock { $0 = true }
        let (startup, _) = rig.startup(SecurityEpochs(current: 2, previous: 1))
        await #expect(throws: SecretItemError.lockedRetryAfterUnlock) { try await startup.prepare() }
        #expect(rig.oldItems.upgradeCount == 0)
        #expect(rig.oldItems.count == 3)
        #expect(rig.newItems.upgradeCount == 1)
        try rig.expectNewStateOpens(oldItemsGone: false)
        rig.newItems.failUpgrade.withLock { $0 = false }
        try await startup.prepare()
        #expect(rig.approvals.count == 1)
        #expect(rig.newItems.upgradeCount == 2)
        try rig.expectNewStateOpens()
    }

    @Test func exhaustedContentBudgetStopsBeforeCheckingTheDeviceWrap() throws {
        let rig = try EpochRig(active: 1, deleted: 0)
        let id = try #require(rig.activeIDs.first)
        var document = try #require(rig.originals[id])
        document.sealed = Data(count: (64 << 20) + 29)
        let secret = WrongSecret(publicKeys: rig.oldKey.publicKeys)
        #expect(throws: SecureBytesError.allocationFailed) {
            try rig.change().check(document, against: document, id: id, new: secret, newPublic: secret.publicKeys)
        }
    }

    @Test func aDeniedApprovalChangesNothing() async throws {
        let rig = try EpochRig(approval: .denied)
        try rig.newSecrets.addIntegrityKey(rig.integrityKey)
        await #expect(throws: EpochRefusal.self) { try await rig.change().run() }
        #expect(rig.oldItems.upgradeCount == 0)
        #expect(rig.newItems.upgradeCount == 0)
        try rig.expectOldStateOpens()
        #expect(!FileManager.default.fileExists(atPath: rig.copyURL.path(percentEncoded: false)))
        #expect(rig.auditSteps().contains { $0 == ("rewrap", "failed") })
    }

    @Test func aMissingOldKeyStopsAtTheFirstStep() async throws {
        let rig = try EpochRig()
        try rig.oldSecrets.delete(.deviceP256)
        let refusal = await #expect(throws: EpochRefusal.self) { try await rig.change().run() }
        #expect(refusal?.check.detail.hasPrefix("step read_old_key") == true)
        #expect(rig.newItems.count == 0)
        #expect(try VaultDatabase.open(at: rig.database, integrityKey: rig.integrityKey).epoch == 1)
    }

    @Test func anOldKeyThatIsNotTheVaultsStopsAtTheFirstStep() async throws {
        let rig = try EpochRig()
        try rig.oldSecrets.delete(.deviceMLKEM)
        try rig.oldSecrets.delete(.deviceP256)
        let other = try SoftwareDeviceKey()
        let blobs = SoftwareEpochKeys.blobs(of: other)
        try rig.oldSecrets.add(.deviceMLKEM, data: blobs.mlkem)
        try rig.oldSecrets.add(.deviceP256, data: blobs.p256)
        await #expect(throws: EpochRefusal.self) { try await rig.change().run() }
        #expect(rig.newItems.count == 0)
        #expect(rig.approvals.count == 0)
    }

    @Test func anotherIntegrityKeyInTheNewGroupStopsTheChange() async throws {
        let rig = try EpochRig()
        try rig.newSecrets.addIntegrityKey(SymmetricKey(size: .bits256))
        let refusal = await #expect(throws: EpochRefusal.self) { try await rig.change().run() }
        #expect(refusal?.check.detail.hasPrefix("step copy_integrity_key") == true)
        try rig.expectOldStateOpens()
    }

    @Test func aFailedKeychainWriteStopsAtTheNewKey() async throws {
        let rig = try EpochRig()
        rig.newItems.failAdd.withLock { $0 = [SecretItemNames.p256Account] }
        let refusal = await #expect(throws: EpochRefusal.self) { try await rig.change().run() }
        #expect(refusal?.check.detail.hasPrefix("step make_new_key") == true)
        try rig.expectOldStateOpens()
        #expect(refusal?.cause as? SecretItemError == .unexpected(status: -1))
        rig.newItems.failAdd.withLock { $0 = [] }
        try await rig.change().run()
        try rig.expectNewStateOpens()
        #expect(rig.auditSteps().contains { $0 == ("make_new_key", "removed") })
    }

    @Test func aDamagedDeviceWrapStopsTheRewrap() async throws {
        let rig = try EpochRig()
        let id = try #require(rig.activeIDs.first)
        var document = try #require(rig.originals[id])
        let index = try #require(document.recipients.firstIndex { $0.deviceTag != nil })
        document.recipients[index].wrapped = Data(repeating: 7, count: 60)
        let database = try VaultDatabase.open(at: rig.database, integrityKey: rig.integrityKey)
        try database.replaceContent(fileID: id, document: document, size: rig.plaintexts[id]!.count, cause: .update)
        rig.originals[id] = document
        let refusal = await #expect(throws: EpochRefusal.self) { try await rig.change().run() }
        #expect(refusal?.check.detail.hasPrefix("step rewrap") == true)
        #expect(try VaultDatabase.open(at: rig.database, integrityKey: rig.integrityKey).epoch == 1)
        #expect(rig.oldItems.count == 3)
    }

    @Test func aNewKeyThatDoesNotOpenTheWrapsStopsTheCheck() async throws {
        let rig = try EpochRig()
        let approvals = rig.approvals
        let wrong = WrongNewKey(inner: SoftwareEpochKeys { _ in approvals.approve() })
        let refusal = await #expect(throws: EpochRefusal.self) { try await rig.change(keys: wrong).run() }
        #expect(refusal?.check.detail.hasPrefix("step check_wraps") == true)
        try rig.expectOldStateOpens()
        #expect(!FileManager.default.fileExists(atPath: rig.copyURL.path(percentEncoded: false)))
    }

    @Test func aCopyThatCannotBeWrittenStopsBeforeTheCommit() async throws {
        let rig = try EpochRig()
        let folder = rig.home.paths.supportDirectory.path(percentEncoded: false)
        chmod(folder, 0o500)
        defer { chmod(folder, 0o700) }
        let refusal = await #expect(throws: EpochRefusal.self) { try await rig.change().run() }
        #expect(refusal?.check.detail.hasPrefix("step copy_store") == true)
        chmod(folder, 0o700)
        try rig.expectOldStateOpens()
    }

    @Test func aStoreThatChangesBeforeTheCommitIsNotChanged() async throws {
        let rig = try EpochRig()
        var change = rig.change()
        let database = rig.database
        let integrityKey = rig.integrityKey
        let added = Mutex<String?>(nil)
        change.stopAt = { point in
            guard point == .storeCopied else { return }
            let db = try VaultDatabase.open(at: database, integrityKey: integrityKey)
            let id = VaultID.make()
            try db.insert(file: VaultFile(id: id, name: "late", size: 1, mode: 0o600, added: Date()),
                          document: try StoreCrypto.seal(Data([1]), id: id, to: db.recipients),
                          link: VaultLink(id: VaultID.make(), fileID: id, path: "~/late", added: Date()))
            added.withLock { $0 = id }
        }
        let refusal = await #expect(throws: EpochRefusal.self) { try await change.run() }
        #expect(refusal?.check.detail.hasPrefix("step commit") == true)
        try rig.expectOldStateOpens()
        #expect(try rig.rowCount() == 5)
        #expect(rig.oldItems.count == 3)
    }

    @Test func busyCheckpointDoesNotSkipVerificationOrRevert() async throws {
        let rig = try EpochRig()
        let reader = try SQLiteConnection(url: rig.database, mode: .readWrite)
        defer { reader.close() }
        try reader.execute("BEGIN; SELECT * FROM meta")

        var change = rig.change()
        change.corruptAfterCommit = { _ in throw InjectedFailure() }
        let refusal = await #expect(throws: EpochRefusal.self) { try await change.run() }
        #expect(refusal?.check.detail.contains("put back to epoch 1") == true)
        #expect(rig.auditSteps().contains { $0 == ("commit", "reverted") })
        try rig.expectOldStateOpens()

        try await rig.change().run()
        let writer = try SQLiteConnection(url: rig.database, mode: .readWrite)
        defer { writer.close() }
        try writer.execute("SELECT * FROM meta")
        let error = #expect(throws: SQLiteError.self) { try VaultDatabase.checkpoint(writer) }
        #expect(error?.code == SQLITE_BUSY)
        try reader.execute("ROLLBACK")
        try VaultDatabase.checkpoint(writer)
        try rig.expectNewStateOpens()
    }

    @Test func aFailedCheckAfterTheCommitPutsTheStoreBack() async throws {
        let rig = try EpochRig()
        var change = rig.change()
        change.corruptAfterCommit = { _ in throw InjectedFailure() }
        let refusal = await #expect(throws: EpochRefusal.self) { try await change.run() }
        #expect(refusal?.check.detail.contains("put back to epoch 1") == true)
        try rig.expectOldStateOpens()
        #expect(rig.auditSteps().contains { $0 == ("commit", "reverted") })
        try await rig.change().run()
        try rig.expectNewStateOpens()
    }

    @Test func aStoreThatCannotBePutBackKeepsTheOldKeysAndTheCopy() async throws {
        let rig = try EpochRig()
        var change = rig.change()
        change.corruptAfterCommit = { db in
            _ = try db.write(.unchanged) { connection in try connection.run("UPDATE files SET size = size + 1") }
            throw InjectedFailure()
        }
        let refusal = await #expect(throws: EpochRefusal.self) { try await change.run() }
        #expect(refusal?.check.fix?.contains("shisa recover") == true)
        #expect(rig.oldItems.count == 3)
        try rig.expectCopyRecovers()
    }

    @Test func aFailedDeleteOfTheOldItemsKeepsThemAndStillOpens() async throws {
        let rig = try EpochRig()
        rig.oldItems.failDelete.withLock { $0 = true }
        try await rig.change().run()
        try rig.expectNewStateOpens(oldItemsGone: false)
        #expect(rig.oldItems.count == 3)
        #expect(rig.auditSteps().contains { $0 == ("delete_old_items", "kept") })
        rig.oldItems.failDelete.withLock { $0 = false }
        let (startup, change) = rig.startup(SecurityEpochs(current: 2, previous: 1))
        try await startup.prepare(change: change)
        try rig.expectNewStateOpens()
    }

    @Test func theOldItemsStayWithoutAGoodCopy() async throws {
        let rig = try EpochRig()
        await #expect(throws: EpochChange.InjectedStop.self) { try await rig.change(stopAt: .committed).run() }
        let moved = rig.copyURL.deletingLastPathComponent().appending(path: "moved-away")
        try FileManager.default.moveItem(at: rig.copyURL, to: moved)
        let (startup, change) = rig.startup(SecurityEpochs(current: 2, previous: 1))
        try await startup.prepare(change: change)
        #expect(rig.oldItems.count == 3)
        #expect(rig.auditSteps().contains { $0 == ("delete_old_items", "kept") })
        try FileManager.default.moveItem(at: moved, to: rig.copyURL)
        try await startup.prepare(change: change)
        try rig.expectNewStateOpens()
    }

    @Test func anEarlierDifferentCopyIsKeptAndTheNewOneGetsTheNextName() async throws {
        let rig = try EpochRig()
        try FileManager.default.createDirectory(at: rig.home.paths.supportDirectory, withIntermediateDirectories: true)
        try Data("not a store".utf8).write(to: rig.copyURL)
        try await rig.change().run()
        #expect(try Data(contentsOf: rig.copyURL) == Data("not a store".utf8))
        let second = rig.copyURL.deletingLastPathComponent().appending(path: "vault.sqlite.e1.2")
        let copy = try VaultDatabase.inspectCopy(at: second, integrityKey: rig.integrityKey)
        #expect(copy.epoch == 1)
        #expect(try VaultDatabase.open(at: rig.database, integrityKey: rig.integrityKey).epoch == 2)
        #expect(rig.oldItems.count == 3)
    }

    @Test func noCodePathOfTheChangeDeletesCiphertextOrACopy() throws {
        let folder = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/ShisaCore")
        for name in ["EpochChange.swift", "VaultDatabase+EpochChange.swift"] {
            let source = try String(contentsOf: folder.appending(path: name), encoding: .utf8)
            for forbidden in ["DELETE FROM", "removeItem", "purge(", "discardUnplaced", "markDeleted"] {
                #expect(!source.contains(forbidden), "\(name) contains \(forbidden)")
            }
            for line in source.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).hasPrefix("///") && (line.contains("unlink(") || line.contains("rename")) {
                #expect(line.contains("temporaryPath") || line.contains("RENAME_EXCL") || line.contains("operation: \"rename\""),
                        "\(name): \(line)")
            }
        }
    }

    @Test func theCopyIsNeverReplaced() throws {
        let rig = try EpochRig()
        let database = try VaultDatabase.open(at: rig.database, integrityKey: rig.integrityKey)
        try database.writeCopy(to: rig.copyURL)
        let before = try Data(contentsOf: rig.copyURL)
        #expect(throws: FileIOError.self) { try database.writeCopy(to: rig.copyURL) }
        #expect(try Data(contentsOf: rig.copyURL) == before)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: rig.home.paths.supportDirectory.path(percentEncoded: false))
        #expect(!leftovers.contains { $0.contains(".tmp-") })
    }
}

/// Hands out a fresh software key in place of the new key after the approval, so the new wraps do not open.
private struct WrongNewKey: EpochKeyProvider {
    let inner: SoftwareEpochKeys

    func publicKeys(of blobs: DeviceKeyBlobs) throws -> DevicePublicKeys { try inner.publicKeys(of: blobs) }

    func makeDeviceKey() throws -> EpochDeviceKey { try inner.makeDeviceKey() }

    func unlock(old: DeviceKeyBlobs, new: DeviceKeyBlobs, reason: String) async -> EpochUnlockResult {
        guard case .approved(let keys) = await inner.unlock(old: old, new: new, reason: reason) else { return .refused("no") }
        return .approved(UnlockedEpochKeys(old: keys.old, new: WrongSecret(publicKeys: keys.new.publicKeys)))
    }
}

private struct WrongSecret: HybridDeviceSecret {
    let publicKeys: DevicePublicKeys
    let other = try! SoftwareDeviceKey()

    func decapsulate(_ encapsulated: Data) throws -> SymmetricKey { try other.decapsulate(encapsulated) }

    func sharedSecretFromKeyAgreement(with publicKeyShare: P256.KeyAgreement.PublicKey) throws -> SharedSecret {
        try other.sharedSecretFromKeyAgreement(with: publicKeyShare)
    }
}

@Suite struct EpochStartupTests {
    @Test func aNewerVaultIsRefusedByAnOlderBuild() async throws {
        let rig = try EpochRig()
        try await rig.change().run()
        let (startup, _) = rig.startup(SecurityEpochs(current: 1))
        let refusal = await #expect(throws: EpochRefusal.self) { try await startup.prepare(change: nil) }
        #expect(refusal?.check.detail.contains("newer than this build") == true)
        #expect(refusal?.check.fix?.contains("current Shisa pkg") == true)
    }

    @Test func aNewerVaultIsRefusedAlsoWhileTheOldItemsExist() async throws {
        let rig = try EpochRig()
        rig.oldItems.failDelete.withLock { $0 = true }
        try await rig.change().run()
        #expect(rig.oldItems.count == 3)
        let (startup, _) = rig.startup(SecurityEpochs(current: 1))
        let refusal = await #expect(throws: EpochRefusal.self) { try await startup.prepare(change: nil) }
        #expect(refusal?.check.detail.contains("newer than this build") == true)
    }

    @Test func aVaultTwoEpochsBehindNamesTheReleaseItNeeds() async throws {
        let rig = try EpochRig()
        let old = rig.oldSecrets
        let startup = EpochStartup(epochs: SecurityEpochs(current: 3, previous: 2), database: rig.database,
                                   secrets: { $0 == 1 ? old : VaultSecrets(store: InMemorySecretStore(), names: old.names) },
                                   keys: rig.keys(), audit: rig.audit, notify: { _ in })
        let refusal = await #expect(throws: EpochRefusal.self) { try await startup.prepare() }
        #expect(refusal?.check.fix?.contains("from epoch 1 to 2") == true)
        let three = EpochStartup(epochs: SecurityEpochs(current: 3), database: rig.database, secrets: { _ in old },
                                 keys: rig.keys(), audit: rig.audit, notify: { _ in })
        let behind = await #expect(throws: EpochRefusal.self) { try await three.prepare() }
        #expect(behind?.check.fix?.contains("from epoch 1 to 2") == true)
        try rig.expectOldStateOpens()
    }

    @Test func aBuildWithoutThePreviousEpochDoesNotChangeTheVault() async throws {
        let rig = try EpochRig()
        let old = rig.oldSecrets
        let startup = EpochStartup(epochs: SecurityEpochs(current: 2), database: rig.database,
                                   secrets: { $0 == 1 ? old : VaultSecrets(store: InMemorySecretStore(), names: old.names) },
                                   keys: rig.keys(), audit: rig.audit, notify: { _ in })
        let missing = await #expect(throws: EpochRefusal.self) { try await startup.prepare() }
        #expect(missing?.check.detail.contains("cannot change the epoch") == true)
        let sameGroup = EpochStartup(epochs: SecurityEpochs(current: 2), database: rig.database, secrets: { _ in old },
                                     keys: rig.keys(), audit: rig.audit, notify: { _ in })
        let refusal = await #expect(throws: EpochRefusal.self) { try await sameGroup.prepare() }
        #expect(refusal?.check.detail.contains("cannot change the epoch") == true)
        try rig.expectOldStateOpens()
        #expect(rig.approvals.count == 0)
    }

    @Test func theSameEpochOpensWithoutAChange() async throws {
        let rig = try EpochRig()
        let (startup, _) = rig.startup(SecurityEpochs(current: 1))
        try await startup.prepare(change: nil)
        #expect(rig.approvals.count == 0)
        #expect(rig.newItems.count == 0)
    }

    @Test func differentIntegrityKeysInTheTwoGroupsKeepTheVaultClosed() async throws {
        let rig = try EpochRig()
        try rig.newSecrets.addIntegrityKey(SymmetricKey(size: .bits256))
        let (startup, change) = rig.startup(SecurityEpochs(current: 2, previous: 1))
        await #expect(throws: (any Error).self) { try await startup.prepare(change: change) }
        try rig.expectOldStateOpens()
    }

    @Test func theRecoveryKeyReadsTheKeptCopyAfterTheChange() async throws {
        let rig = try EpochRig()
        let (startup, change) = rig.startup(SecurityEpochs(current: 2, previous: 1))
        try await startup.prepare(change: change)
        try rig.expectNewStateOpens()
        try rig.expectCopyRecovers()
    }
}

@Suite struct SecurityEpochsTests {
    @Test func parsesTheInfoPlistKeys() {
        #expect(SecurityEpochs.parse(info: nil) == .missing)
        #expect(SecurityEpochs.parse(info: ["ShisaSecurityEpoch": "2"]) == .valid(SecurityEpochs(current: 2)))
        #expect(SecurityEpochs.parse(info: ["ShisaSecurityEpoch": "2", "ShisaPreviousSecurityEpoch": ""]) == .valid(SecurityEpochs(current: 2)))
        #expect(SecurityEpochs.parse(info: ["ShisaSecurityEpoch": "2", "ShisaPreviousSecurityEpoch": "1"])
            == .valid(SecurityEpochs(current: 2, previous: 1)))
        #expect(SecurityEpochs.parse(info: ["ShisaSecurityEpoch": 3, "ShisaPreviousSecurityEpoch": 2])
            == .valid(SecurityEpochs(current: 3, previous: 2)))
        guard case .invalid = SecurityEpochs.parse(info: ["ShisaSecurityEpoch": "3", "ShisaPreviousSecurityEpoch": "1"]) else {
            Issue.record("a previous epoch two below must be refused")
            return
        }
        guard case .invalid = SecurityEpochs.parse(info: ["ShisaSecurityEpoch": "x"]) else {
            Issue.record("a non-number must be refused")
            return
        }
        #expect(SecurityEpochs.storeCopyName(fromEpoch: 4) == "vault.sqlite.e4")
    }

    @Test func storeEpochRuleWithAPreviousEpoch() {
        #expect(RuntimeChecks.storeEpoch(SecurityEpochs(current: 2, previous: 1), store: 1).outcome == .pass)
        #expect(RuntimeChecks.storeEpoch(SecurityEpochs(current: 2, previous: 1), store: 2).outcome == .pass)
        #expect(RuntimeChecks.storeEpoch(SecurityEpochs(current: 2), store: 1).outcome == .doNotMount)
        #expect(RuntimeChecks.storeEpoch(SecurityEpochs(current: 2, previous: 1), store: 3).outcome == .doNotMount)
        let behind = RuntimeChecks.storeEpoch(SecurityEpochs(current: 4, previous: 3), store: 1)
        #expect(behind.outcome == .doNotMount)
        #expect(behind.fix?.contains("from epoch 1 to 2") == true)
        let layout = InstallLayout(flavor: .release)
        #expect(RuntimeChecks.epochSettings(.invalid("x"), layout: layout).outcome == .doNotMount)
        #expect(RuntimeChecks.epochSettings(.valid(SecurityEpochs(current: 2, previous: 1)), layout: layout).outcome == .pass)
    }
}
