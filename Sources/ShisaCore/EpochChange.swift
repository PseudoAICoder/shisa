import CryptoKit
import Foundation

/// A new device key: its blobs for the keychain and its public keys for the store.
public struct EpochDeviceKey: Sendable {
    public let blobs: DeviceKeyBlobs
    public let publicKeys: DevicePublicKeys

    public init(blobs: DeviceKeyBlobs, publicKeys: DevicePublicKeys) {
        self.blobs = blobs
        self.publicKeys = publicKeys
    }
}

/// The old and the new device key, both loaded after one approval. Call `end` when done.
public struct UnlockedEpochKeys {
    public let old: any HybridDeviceSecret
    public let new: any HybridDeviceSecret
    public let end: () -> Void

    public init(old: any HybridDeviceSecret, new: any HybridDeviceSecret, end: @escaping () -> Void = {}) {
        self.old = old
        self.new = new
        self.end = end
    }
}

public enum EpochUnlockResult {
    case approved(UnlockedEpochKeys)
    case refused(String)
}

/// The device key work of an epoch change: Secure Enclave keys in the daemon, software keys in tests and the debug
/// test mode.
public protocol EpochKeyProvider: Sendable {
    /// The public keys of stored blobs. Shows no prompt.
    func publicKeys(of blobs: DeviceKeyBlobs) throws -> DevicePublicKeys
    /// Makes a new device key. Shows no prompt.
    func makeDeviceKey() throws -> EpochDeviceKey
    /// Loads both keys under one authentication, so the user approves once (7.4 step 3).
    func unlock(old: DeviceKeyBlobs, new: DeviceKeyBlobs, reason: String) async -> EpochUnlockResult
}

/// Keeps the vault closed: the epoch check or a failed step of the epoch change, with its fix.
public struct EpochRefusal: Error, CustomStringConvertible {
    public let check: RuntimeCheck

    package let cause: (any Error)?

    public init(_ check: RuntimeCheck, cause: (any Error)? = nil) {
        self.check = check
        self.cause = cause
    }

    public var description: String { check.summary }
}

/// The security epoch change of install spec 7.4. It moves the vault from the keychain group of `from` to the
/// group of `to` = `from + 1`. Each step can run again after a crash, and the state of both groups and the store says
/// which steps are done. Before the store is committed, nothing of the old state is changed; the old group's items are
/// deleted only after every new wrap opened, a copy of the store passed its check, and the new rows were committed.
/// No step deletes a file row, ciphertext or a copy of the store.
public struct EpochChange: Sendable {
    public enum Step: String, CaseIterable, Sendable {
        case readOldKey = "read_old_key"
        case copyIntegrityKey = "copy_integrity_key"
        case makeNewKey = "make_new_key"
        case rewrap
        case checkWraps = "check_wraps"
        case copyStore = "copy_store"
        case commit
        case deleteOldItems = "delete_old_items"
    }

    /// The places where a test stops the change, as a crash would.
    enum Point: CaseIterable, Sendable {
        case oldKeyRead
        case integrityKeyCopied
        case newKeyHalfAdded
        case newKeyAdded
        case rewrapped
        case wrapsChecked
        case storeCopied
        case committed
        case oldItemHalfDeleted
        case oldItemsDeleted
    }

    struct InjectedStop: Error {
        let point: Point
    }

    public let database: URL
    public let from: Int
    public let to: Int
    public let oldSecrets: VaultSecrets
    public let newSecrets: VaultSecrets
    public let keys: any EpochKeyProvider
    public let audit: AuditLog
    public let notify: @Sendable (String) -> Void
    var stopAt: (@Sendable (Point) throws -> Void)?
    var corruptAfterCommit: (@Sendable (VaultDatabase) throws -> Void)?

    public init(database: URL, from: Int, to: Int, oldSecrets: VaultSecrets, newSecrets: VaultSecrets,
                keys: any EpochKeyProvider, audit: AuditLog, notify: @escaping @Sendable (String) -> Void) {
        self.database = database
        self.from = from
        self.to = to
        self.oldSecrets = oldSecrets
        self.newSecrets = newSecrets
        self.keys = keys
        self.audit = audit
        self.notify = notify
    }

    public var copyFolder: URL { database.deletingLastPathComponent() }
    public var copyURL: URL { copyFolder.appending(path: SecurityEpochs.storeCopyName(fromEpoch: from)) }

    private func reached(_ point: Point) throws {
        guard let stopAt else { return }
        do {
            try stopAt(point)
        } catch {
            throw InjectedStop(point: point)
        }
    }

    private func record(_ step: Step, _ outcome: String, _ fields: [String: JSONValue] = [:]) {
        var all = fields
        all["step"] = .string(step.rawValue)
        all["outcome"] = .string(outcome)
        all["from"] = .number(Double(from))
        all["to"] = .number(Double(to))
        audit.record(.epochChange, all)
    }

    private func refuse(_ step: Step, _ detail: String, fix: String? = nil, cause: (any Error)? = nil) -> EpochRefusal {
        record(step, "failed", ["detail": .string(detail)])
        let label = InstallLayout().agentLabel
        let defaultFix = "Nothing was lost: the vault stays at epoch \(from), and its keys and store are as they were. "
            + "Unlock the Mac and restart the daemon to try again (`launchctl kickstart -k gui/\(getuid())/\(label)`). "
            + "If it fails again, keep \(VaultDatabase.fileName) and its copies, and recover the files with "
            + "`shisa recover --key <recovery key>`"
        return EpochRefusal(RuntimeCheck(id: .epochChange, outcome: .doNotMount,
                                         detail: "step \(step.rawValue): \(detail)", fix: fix ?? defaultFix), cause: cause)
    }

    private func attempt<T>(_ step: Step, _ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let stop as InjectedStop {
            throw stop
        } catch let refusal as EpochRefusal {
            throw refusal
        } catch SecretItemError.lockedRetryAfterUnlock {
            record(step, "waiting", ["detail": .string("the keychain is locked")])
            throw SecretItemError.lockedRetryAfterUnlock
        } catch {
            throw refuse(step, describeVaultError(error), cause: error)
        }
    }

    /// Runs every step that is not done yet. The store must be at `from`, or at `to` with old items left.
    public func run(now: Date = Date()) async throws {
        record(.readOldKey, "start")
        let integrityKey = try attempt(.readOldKey) { () throws -> SymmetricKey in
            guard let key = try oldSecrets.optionalIntegrityKey() ?? newSecrets.optionalIntegrityKey() else {
                throw refuse(.readOldKey, "no integrity key in the keychain groups of epoch \(from) or \(to)")
            }
            return key
        }
        let db = try attempt(.readOldKey) { try VaultDatabase.open(at: database, integrityKey: integrityKey) }
        if db.epoch == to {
            try finish(store: db, integrityKey: integrityKey)
            return
        }
        guard db.epoch == from else {
            throw refuse(.readOldKey, "the vault is at epoch \(db.epoch), not \(from)")
        }

        let (oldBlobs, oldPublic, live) = try attempt(.readOldKey) { () throws -> (DeviceKeyBlobs, DevicePublicKeys, StoreSnapshot) in
            let blobs = try oldSecrets.deviceKeyBlobs()
            let publicKeys = try keys.publicKeys(of: blobs)
            guard publicKeys == db.recipients.device else {
                throw refuse(.readOldKey, "the device key of epoch \(from) does not match the vault's device public keys")
            }
            return (blobs, publicKeys, try db.snapshot())
        }
        let documents = try attempt(.readOldKey) {
            try live.sealedRows.map { row in (row, try StoreDocument.decode(row.ciphertext)) }
        }
        record(.readOldKey, "done", ["files": .number(Double(documents.count))])
        try reached(.oldKeyRead)

        try attempt(.copyIntegrityKey) {
            if let existing = try newSecrets.optionalIntegrityKey() {
                guard existing == integrityKey else {
                    throw refuse(.copyIntegrityKey, "the keychain group of epoch \(to) holds another integrity key")
                }
            } else {
                try newSecrets.addIntegrityKey(integrityKey)
                guard try newSecrets.optionalIntegrityKey() == integrityKey else {
                    throw refuse(.copyIntegrityKey, "the copied integrity key reads back different")
                }
            }
        }
        record(.copyIntegrityKey, "done")
        try reached(.integrityKeyCopied)

        let newKey = try attempt(.makeNewKey) { try newDeviceKey(oldPublic: oldPublic) }
        try reached(.newKeyAdded)

        let unlocked = await unlockBoth(old: oldBlobs, new: newKey.blobs, contents: Self.contentCount(documents.map(\.0.kind)))
        guard case .approved(let pair) = unlocked else {
            if case .refused(let reason) = unlocked { throw refuse(.rewrap, "the approval did not happen: \(reason)") }
            throw refuse(.rewrap, "no approval")
        }
        defer { pair.end() }

        let rewrapped = try attempt(.rewrap) {
            try documents.map { row, document in
                try (row, document, rewrap(document, id: row.fileID, old: pair.old, to: newKey.publicKeys))
            }
        }
        record(.rewrap, "done", ["files": .number(Double(rewrapped.count))])
        try reached(.rewrapped)

        let changes = try attempt(.checkWraps) {
            try rewrapped.map { row, original, replacement in
                try check(replacement, against: original, id: row.fileID, new: pair.new, newPublic: newKey.publicKeys)
                return RewrappedFile(kind: row.kind, id: row.id, original: row.ciphertext, replacement: try replacement.encoded())
            }
        }
        record(.checkWraps, "done", ["files": .number(Double(changes.count))])
        try reached(.wrapsChecked)

        let copy = try attempt(.copyStore) { try keepCopy(of: db, live: live, integrityKey: integrityKey) }
        record(.copyStore, "done", ["copy": .string(copy.lastPathComponent)])
        try reached(.storeCopied)

        try attempt(.commit) {
            try db.changeEpoch(from: from, to: to, device: newKey.publicKeys, files: changes, now: now)
        }
        try attempt(.commit) {
            try corruptAfterCommit?(db)
            try verifyCommitted(integrityKey: integrityKey, device: newKey.publicKeys, changes: changes)
        } onFailure: {
            try revert(db, oldPublic: oldPublic, changes: changes, now: now)
        }
        record(.commit, "done", ["files": .number(Double(changes.count))])
        try reached(.committed)

        let reopened = try attempt(.deleteOldItems) { try VaultDatabase.open(at: database, integrityKey: integrityKey) }
        try finish(store: reopened, integrityKey: integrityKey)
    }

    private func attempt(_ step: Step, _ body: () throws -> Void, onFailure: () throws -> Void) throws {
        do {
            try body()
        } catch let stop as InjectedStop {
            throw stop
        } catch {
            let reason = (error as? EpochRefusal)?.check.detail ?? describeVaultError(error)
            do {
                try onFailure()
            } catch {
                throw refuse(step, "the check after the commit failed (\(reason)), and the store could not be put back "
                    + "(\(describeVaultError(error)))",
                             fix: "Do not use this vault. The keys of epoch \(from) and the copy \(copyURL.lastPathComponent) "
                                 + "are kept. Recover the files with `shisa recover --key <recovery key> --from \(ShellText.word(copyURL.path(percentEncoded: false)))`")
            }
            throw refuse(step, "the check after the commit failed (\(reason)); the store was put back to epoch \(from)")
        }
    }

    private func newDeviceKey(oldPublic: DevicePublicKeys) throws -> EpochDeviceKey {
        let mlkem = try newSecrets.read(.deviceMLKEM)
        let p256 = try newSecrets.read(.deviceP256)
        if let mlkem, let p256 {
            let blobs = DeviceKeyBlobs(mlkem: mlkem, p256: p256)
            let publicKeys = try keys.publicKeys(of: blobs)
            guard publicKeys != oldPublic else {
                throw refuse(.makeNewKey, "the keychain group of epoch \(to) holds the old device key")
            }
            record(.makeNewKey, "done", ["detail": .string("kept the device key made by an earlier attempt")])
            return EpochDeviceKey(blobs: blobs, publicKeys: publicKeys)
        }
        if mlkem != nil || p256 != nil {
            let half: VaultSecretItem = mlkem != nil ? .deviceMLKEM : .deviceP256
            try newSecrets.delete(half)
            record(.makeNewKey, "removed", ["detail": .string("one half of a device key left by an earlier attempt; one half opens no wrap")])
        }
        let created = try keys.makeDeviceKey()
        try newSecrets.add(.deviceMLKEM, data: created.blobs.mlkem)
        try reached(.newKeyHalfAdded)
        try newSecrets.add(.deviceP256, data: created.blobs.p256)
        let stored = try newSecrets.deviceKeyBlobs()
        guard stored == created.blobs, try keys.publicKeys(of: stored) == created.publicKeys else {
            throw refuse(.makeNewKey, "the new device key reads back different")
        }
        record(.makeNewKey, "done")
        return created
    }

    private func unlockBoth(old: DeviceKeyBlobs, new: DeviceKeyBlobs, contents: String) async -> EpochUnlockResult {
        notify("A Shisa update changes the vault's security keys (security epoch \(from) to \(to)). "
            + "Approve once to move \(contents) to the new key. The vault opens after that.")
        record(.rewrap, "prompt")
        return await keys.unlock(old: old, new: new, reason: "move the vault's \(contents) "
            + "to the new device key of security epoch \(to) after an update")
    }

    static func contentCount(_ kinds: [SealedRow.Kind]) -> String {
        let files = kinds.filter { $0 == .file }.count
        let versions = kinds.count - files
        let fileText = "\(files) file\(files == 1 ? "" : "s")"
        guard versions > 0 else { return fileText }
        return fileText + " and \(versions) old version\(versions == 1 ? "" : "s")"
    }

    func rewrap(_ document: StoreDocument, id: String, old: any HybridDeviceSecret, to newPublic: DevicePublicKeys) throws
        -> StoreDocument {
        let fileKey = try StoreCrypto.unwrapFileKey(document, expectedID: id, device: old)
        let wrap = try StoreCrypto.wrapForDevice(fileKey, id: id, recipient: newPublic)
        var replaced = false
        var recipients: [StoreRecipient] = []
        for recipient in document.recipients {
            if recipient.deviceTag != nil {
                if !replaced { recipients.append(wrap) }
                replaced = true
            } else {
                recipients.append(recipient)
            }
        }
        var result = document
        result.recipients = recipients
        return result
    }

    func check(_ replacement: StoreDocument, against original: StoreDocument, id: String, new: any HybridDeviceSecret,
               newPublic: DevicePublicKeys) throws {
        guard new.publicKeys == newPublic else { throw refuse(.checkWraps, "the loaded new key is not the stored one") }
        guard replacement.v == original.v, replacement.id == original.id, replacement.sealed == original.sealed,
              replacement.recipients.filter({ $0.deviceTag == nil })
                == original.recipients.filter({ $0.deviceTag == nil })
        else { throw refuse(.checkWraps, "file \(id): the new document changes more than the device wrap") }
        let content = try StoreCrypto.decrypt(replacement, expectedID: id, device: new)
        defer { content.wipe() }
        guard content.count == replacement.plaintextSize else { throw refuse(.checkWraps, "file \(id): wrong size") }
    }

    /// Step 5, first half: a copy of the store at `from`, checked and equal to the live store. A copy from an earlier
    /// attempt is used when it is equal; a different one is kept, and the new copy gets the next free name.
    func keepCopy(of db: VaultDatabase, live: StoreSnapshot, integrityKey: SymmetricKey) throws -> URL {
        var candidate = copyURL
        var number = 1
        while FileManager.default.fileExists(atPath: candidate.path(percentEncoded: false)) {
            if let existing = try? VaultDatabase.inspectCopy(at: candidate, integrityKey: integrityKey), existing == live {
                return candidate
            }
            number += 1
            candidate = copyFolder.appending(path: "\(SecurityEpochs.storeCopyName(fromEpoch: from)).\(number)")
        }
        try db.writeCopy(to: candidate)
        let copied = try VaultDatabase.inspectCopy(at: candidate, integrityKey: integrityKey)
        guard copied == live else { throw StoreCopyError.differs(candidate.lastPathComponent) }
        return candidate
    }

    private func verifyCommitted(integrityKey: SymmetricKey, device: DevicePublicKeys, changes: [RewrappedFile]) throws {
        let reopened = try VaultDatabase.open(at: database, integrityKey: integrityKey)
        let snapshot = try reopened.snapshot()
        guard snapshot.epoch == to, snapshot.recipients.device == device else {
            throw StoreCopyError.storeChanged("the epoch or the device key did not commit")
        }
        for change in changes where snapshot.ciphertext(of: change.kind, id: change.id) != change.replacement {
            throw StoreCopyError.storeChanged("\(change.kind.rawValue) \(change.id) did not commit")
        }
    }

    private func revert(_ db: VaultDatabase, oldPublic: DevicePublicKeys, changes: [RewrappedFile], now: Date) throws {
        let back = changes.map { RewrappedFile(kind: $0.kind, id: $0.id, original: $0.replacement, replacement: $0.original) }
        try db.changeEpoch(from: to, to: from, device: oldPublic, files: back, now: now)
        record(.commit, "reverted")
    }

    /// Step 6: deletes the old group's items, only when the store is at `to`, the new group's device key is the store's,
    /// both integrity keys are equal, and a copy of the store at `from` passes its check. Otherwise the items stay.
    func finish(store db: VaultDatabase, integrityKey: SymmetricKey) throws {
        guard try oldSecrets.hasAnyItem() else {
            record(.deleteOldItems, "done", ["detail": .string("no items of epoch \(from) are left")])
            return
        }
        let ready = try attempt(.deleteOldItems) { () throws -> String? in
            guard db.epoch == to else { return "the vault is not at epoch \(to)" }
            guard let newIntegrity = try newSecrets.optionalIntegrityKey(), newIntegrity == integrityKey else {
                return "the keychain group of epoch \(to) has no copy of the integrity key"
            }
            if let oldIntegrity = try oldSecrets.optionalIntegrityKey(), oldIntegrity != newIntegrity {
                return "the integrity keys of epoch \(from) and \(to) differ"
            }
            guard try keys.publicKeys(of: newSecrets.deviceKeyBlobs()) == db.recipients.device else {
                return "the device key of epoch \(to) does not match the vault"
            }
            guard let copy = try? VaultDatabase.inspectCopy(at: copyURL, integrityKey: integrityKey),
                  copy.epoch == from, copy.recipients.recovery == db.recipients.recovery
            else { return "no good copy \(copyURL.lastPathComponent) of the store at epoch \(from)" }
            return nil
        }
        if let ready {
            record(.deleteOldItems, "kept", ["detail": .string(ready)])
            return
        }
        try newSecrets.upgradeIntegrityKey(matching: integrityKey)
        do {
            try oldSecrets.delete(.deviceMLKEM)
            try reached(.oldItemHalfDeleted)
            try oldSecrets.delete(.deviceP256)
            try oldSecrets.deleteIntegrityKey()
        } catch let stop as InjectedStop {
            throw stop
        } catch {
            record(.deleteOldItems, "kept", ["detail": .string("delete failed, tried again at the next start: \(describeVaultError(error))")])
            return
        }
        record(.deleteOldItems, "done")
        try reached(.oldItemsDeleted)
    }
}

/// What the daemon does at start with the store's epoch and the build's (install spec 7.4, 11 row 4).
public struct EpochStartup: Sendable {
    public let epochs: SecurityEpochs
    public let database: URL
    public let secrets: @Sendable (Int) -> VaultSecrets
    public let keys: any EpochKeyProvider
    public let audit: AuditLog
    public let notify: @Sendable (String) -> Void

    public init(epochs: SecurityEpochs, database: URL, secrets: @escaping @Sendable (Int) -> VaultSecrets,
                keys: any EpochKeyProvider, audit: AuditLog, notify: @escaping @Sendable (String) -> Void) {
        self.epochs = epochs
        self.database = database
        self.secrets = secrets
        self.keys = keys
        self.audit = audit
        self.notify = notify
    }

    var change: EpochChange? {
        epochs.previous.map {
            EpochChange(database: database, from: $0, to: epochs.current, oldSecrets: secrets($0), newSecrets: secrets(epochs.current),
                        keys: keys, audit: audit, notify: notify)
        }
    }

    /// Refuses a store that this build may not open, runs a pending epoch change or its last step, and then returns.
    /// Throws `EpochRefusal` to keep the vault closed; a missing or damaged keychain item is thrown as it is, for the
    /// keychain check.
    public func prepare() async throws {
        try await prepare(change: change)
    }

    func prepare(change: EpochChange?) async throws {
        let current = secrets(epochs.current)
        let newKey = try current.optionalIntegrityKey()
        let oldKey = try change?.oldSecrets.optionalIntegrityKey()
        guard let integrityKey = newKey ?? oldKey else {
            if let stored = VaultDatabase.unverifiedEpoch(at: database), stored != epochs.current {
                let check = RuntimeChecks.storeEpoch(epochs, store: stored)
                if check.blocksMount { throw EpochRefusal(check) }
            }
            _ = try current.integrityKey()
            return
        }
        let stored = try VaultDatabase.open(at: database, integrityKey: integrityKey).epoch
        let check = RuntimeChecks.storeEpoch(epochs, store: stored)
        if check.blocksMount { throw EpochRefusal(check) }
        guard let change else { return }
        if let newKey, let oldKey, newKey != oldKey {
            throw EpochRefusal(RuntimeCheck(id: .epochChange, outcome: .doNotMount,
                                            detail: "the integrity keys of epoch \(change.from) and \(change.to) differ",
                                            fix: "Keep \(VaultDatabase.fileName) and its copies, and recover the files with `shisa recover --key <recovery key>`"))
        }
        if stored == change.to {
            guard newKey != nil else {
                _ = try current.integrityKey()
                return
            }
            guard try change.oldSecrets.hasAnyItem() else { return }
        }
        try await change.run()
    }
}
