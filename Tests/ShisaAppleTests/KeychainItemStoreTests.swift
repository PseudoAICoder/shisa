import CryptoKit
import Foundation
import Security
import ShisaCore
import Synchronization
import Testing
@testable import ShisaApple

@Suite struct KeychainConfigurationTests {
    @Test func releaseAndDebugUseSeparateGroupsAndServices() {
        let release = KeychainConfiguration.release()
        let debug = KeychainConfiguration.debug()
        #expect(release.accessGroup == "SWIFTPM000.local.swiftpm.shisa.e1")
        #expect(debug.accessGroup == "SWIFTPM000.local.swiftpm.shisa.debug.e1")
        #expect(release.names == SecretItemNames(deviceKeyService: "local.swiftpm.shisa.device-key",
                                                 integrityKeyService: "local.swiftpm.shisa.integrity-key"))
        #expect(debug.names == SecretItemNames(deviceKeyService: "local.swiftpm.shisa.debug.device-key",
                                               integrityKeyService: "local.swiftpm.shisa.debug.integrity-key"))
        #expect(KeychainConfiguration.release(epoch: 2).accessGroup == "SWIFTPM000.local.swiftpm.shisa.e2")
        #expect(KeychainConfiguration.current == debug)
    }
}

@Suite struct KeychainQueryTests {
    let store = KeychainItemStore(configuration: .release())

    @Test func everyQueryNamesTheDataProtectionKeychainAndTheGroup() {
        let queries = [
            store.baseQuery(service: "s", account: "a"),
            store.readQuery(service: "s", account: "a"),
            store.addQuery(service: "s", account: "a", data: Data([1])),
        ]
        for query in queries {
            #expect(query[kSecClass as String] as? String == kSecClassGenericPassword as String)
            #expect(query[kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(query[kSecAttrAccessGroup as String] as? String == "SWIFTPM000.local.swiftpm.shisa.e1")
            #expect(query[kSecAttrService as String] as? String == "s")
            #expect(query[kSecAttrAccount as String] as? String == "a")
        }
    }

    @Test func readAsksForOneItemsData() {
        let query = store.readQuery(service: "s", account: "a")
        #expect(query[kSecReturnData as String] as? Bool == true)
        #expect(query[kSecMatchLimit as String] as? String == kSecMatchLimitOne as String)
        #expect(query[kSecAttrAccessible as String] == nil)
    }

    @Test func addMakesAnItemOnlyThisUnlockedMacCanRead() {
        let query = store.addQuery(service: "s", account: "a", data: Data([1, 2, 3]))
        #expect(query[kSecAttrAccessible as String] as? String == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        #expect(query[kSecAttrSynchronizable as String] as? Bool == false)
        #expect(query[kSecValueData as String] as? Data == Data([1, 2, 3]))
        #expect(query[kSecReturnData as String] == nil)
    }

    @Test func deleteMatchesOnlyTheOneItem() {
        let query = store.baseQuery(service: "s", account: "a")
        #expect(Set(query.keys) == Set([kSecClass, kSecUseDataProtectionKeychain, kSecAttrAccessGroup, kSecAttrService,
                                        kSecAttrAccount].map { $0 as String }))
    }
}

@Suite struct KeychainErrorTests {
    @Test func statusesMapToDistinctErrors() {
        func map(_ status: OSStatus) -> SecretItemError? { KeychainItemStore.error(for: status, service: "s", account: "a") }
        #expect(map(errSecSuccess) == nil)
        #expect(map(-25308) == .lockedRetryAfterUnlock)
        #expect(map(-34018) == .missingEntitlement)
        #expect(map(-25299) == .duplicate(service: "s", account: "a"))
        #expect(map(-25300) == .notFound(service: "s", account: "a"))
        #expect(map(-50) == .unexpected(status: -50))
        #expect(errSecInteractionNotAllowed == -25308 && errSecMissingEntitlement == -34018)
    }

    @Test func secretStoreErrorsDoNotExposeNativeDiagnostics() {
        #expect(SecretItemError.lockedRetryAfterUnlock.description == "The secret store is locked. Unlock the device and try again.")
        #expect(SecretItemError.missingEntitlement.description == "The device denied access to the secret store.")
        #expect(SecretItemError.unexpected(status: -50).description == "The secret store operation failed.")
        let missing = SecretItemError.notFound(service: "private.service", account: "private.account")
        #expect(missing.description == "A required secret is missing.")
    }
}

final class FailingSecretStore: TestSecretItemStore {
    let inner = InMemorySecretStore()
    let failOnAdd: Int
    let added = AtomicCounter()

    init(failOnAdd: Int) {
        self.failOnAdd = failOnAdd
    }

    func read(service: String, account: String) throws -> Data? { try inner.read(service: service, account: account) }

    func add(service: String, account: String, data: Data) throws {
        if added.next() == failOnAdd { throw SecretItemError.lockedRetryAfterUnlock }
        try inner.add(service: service, account: account, data: data)
    }

    func delete(service: String, account: String) throws { try inner.delete(service: service, account: account) }
}

final class AtomicCounter: Sendable {
    private let value = Mutex(0)
    func next() -> Int { value.withLock { $0 += 1; return $0 } }
}

@Suite struct VaultSecretsTests {
    let names = KeychainConfiguration.debug().names
    let blobs = DeviceKeyBlobs(mlkem: Data(repeating: 1, count: 40), p256: Data(repeating: 2, count: 30))

    @Test func createStoresThreeItemsAndReadsThemBack() throws {
        let store = InMemorySecretStore()
        let secrets = VaultSecrets(store: store, names: names)
        let key = try secrets.create(deviceKey: blobs)
        #expect(store.count == 3)
        #expect(try secrets.deviceKeyBlobs() == blobs)
        #expect(try secrets.integrityKey() == key)
        #expect(key.bitCount == 256)
        #expect(try store.read(service: names.deviceKeyService, account: "mlkem1024") == blobs.mlkem)
        #expect(try store.read(service: names.deviceKeyService, account: "p256") == blobs.p256)
        #expect(try store.read(service: names.integrityKeyService, account: "hmac-sha256")?.count == 32)
    }

    @Test func createReplacesItemsLeftByAnEarlierVault() throws {
        let store = InMemorySecretStore()
        let secrets = VaultSecrets(store: store, names: names)
        let first = try secrets.create(deviceKey: blobs)
        let second = try secrets.create(deviceKey: DeviceKeyBlobs(mlkem: Data([9]), p256: Data([8])))
        #expect(first != second)
        #expect(store.count == 3)
        #expect(try secrets.deviceKeyBlobs().mlkem == Data([9]))
    }

    @Test func hasAnyItemSeesEachItemAlone() throws {
        let store = InMemorySecretStore()
        let secrets = VaultSecrets(store: store, names: names)
        #expect(try !secrets.hasAnyItem())
        for (service, account) in [(names.deviceKeyService, "mlkem1024"), (names.deviceKeyService, "p256"), (names.integrityKeyService, "hmac-sha256")] {
            try store.add(service: service, account: account, data: Data([1]))
            #expect(try secrets.hasAnyItem())
            try store.delete(service: service, account: account)
        }
        #expect(try !secrets.hasAnyItem())
    }

    @Test(arguments: [1, 2, 3])
    func aFailedCreateLeavesNoItems(_ failing: Int) throws {
        let store = FailingSecretStore(failOnAdd: failing)
        let secrets = VaultSecrets(store: store, names: names)
        #expect(throws: SecretItemError.lockedRetryAfterUnlock) { try secrets.create(deviceKey: blobs) }
        #expect(store.inner.count == 0)
    }

    @Test func missingAndDamagedItemsAreClearErrors() throws {
        let store = InMemorySecretStore()
        let secrets = VaultSecrets(store: store, names: names)
        #expect(throws: SecretItemError.notFound(service: names.integrityKeyService, account: "hmac-sha256")) {
            try secrets.integrityKey()
        }
        try store.add(service: names.integrityKeyService, account: "hmac-sha256", data: Data(repeating: 0, count: 16))
        #expect(throws: SecretItemError.malformed(service: names.integrityKeyService, account: "hmac-sha256")) {
            try secrets.integrityKey()
        }
        #expect(throws: SecretItemError.notFound(service: names.deviceKeyService, account: "mlkem1024")) {
            try secrets.deviceKeyBlobs()
        }
        try secrets.removeAll()
        #expect(store.count == 0)
    }

    @Test func fileItemsActLikeTheKeychain() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "shisa-items-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: home) }
        let store = FileSecretStore(directory: TestSecretItems.directory(forDeviceKeyFile: home.appending(path: "device.key")))
        #expect(store.directory.lastPathComponent == "e\(SecurityEpochs.running.current)")
        #expect(store.directory.deletingLastPathComponent().lastPathComponent == "device.key.items")
        let secrets = VaultSecrets(store: store, names: names)
        let key = try secrets.create(deviceKey: blobs)
        #expect(throws: SecretItemError.duplicate(service: names.deviceKeyService, account: "p256")) {
            try store.add(service: names.deviceKeyService, account: "p256", data: Data())
        }
        #expect(try VaultSecrets(store: FileSecretStore(directory: store.directory), names: names).integrityKey() == key)
        try secrets.removeAll()
        #expect(try store.read(service: names.deviceKeyService, account: "p256") == nil)
    }
}

@Suite struct IntegrityKeyEnvelopeTests {
    private let service = "test.integrity-key"

    private func envelope(group: String = "test.e1") -> IntegrityKeyEnvelope {
        IntegrityKeyEnvelope(group: group, service: service, generate: {
            let key = P256.KeyAgreement.PrivateKey()
            return (key.rawRepresentation, key.publicKey)
        }, agree: { blob, peer in
            try P256.KeyAgreement.PrivateKey(rawRepresentation: blob).sharedSecretFromKeyAgreement(with: peer)
        })
    }

    @Test func migrationPreservesTheKeyAndOnlyUpdatesOnce() throws {
        let key = SymmetricKey(size: .bits256)
        var legacy = key.withUnsafeBytes { Data($0) }
        var stored = Data()
        let migrated = try envelope().load(&legacy)
        #expect(legacy.isEmpty)
        legacy = key.withUnsafeBytes { Data($0) }
        try envelope().upgrade(&legacy, matching: migrated) { stored = $0 }
        #expect(legacy.isEmpty)
        #expect(migrated == key)
        #expect(stored.count > VaultSecrets.integrityKeyByteCount)
        #expect(key.withUnsafeBytes { stored.range(of: Data($0)) } == nil)
        try envelope().upgrade(&stored, matching: key) { _ in Issue.record("Unexpected second migration") }
        let reopened = try envelope().load(&stored)
        #expect(reopened == key)
    }

    @Test func migrationFailureLeavesTheOriginalItemUsable() throws {
        let key = SymmetricKey(size: .bits256)
        let original = key.withUnsafeBytes { Data($0) }
        var item = original
        #expect(throws: SecretItemError.lockedRetryAfterUnlock) {
            try envelope().upgrade(&item, matching: key) { _ in throw SecretItemError.lockedRetryAfterUnlock }
        }
        #expect(item.isEmpty)
        var retry = original
        var saved = Data()
        try envelope().upgrade(&retry, matching: key) { saved = $0 }
        let recovered = try envelope().load(&saved)
        #expect(recovered == key)
    }

    @Test(arguments: [false, true])
    func unavailableKeychainDuringMigrationCanRetry(afterUpdate: Bool) throws {
        let key = SymmetricKey(size: .bits256)
        var stored = key.withUnsafeBytes { Data($0) }
        var item = stored
        #expect(throws: SecretItemError.unexpected(status: errSecNotAvailable)) {
            try KeychainItemStore.upgrade(&item, matching: key, envelope: envelope(), update: { wrapped in
                guard afterUpdate else { return errSecNotAvailable }
                stored = wrapped
                return errSecSuccess
            }, readBack: {
                #expect(afterUpdate)
                try KeychainItemStore.check(errSecNotAvailable, service: service, account: SecretItemNames.integrityAccount)
                return nil
            })
        }
        #expect((stored.count > VaultSecrets.integrityKeyByteCount) == afterUpdate)
        #expect(try envelope().load(&stored) == key)
    }

    @Test func mismatchedLegacyItemIsNeverReplaced() throws {
        var legacy = Data(repeating: 1, count: 32)
        let expected = SymmetricKey(size: .bits256)
        #expect(throws: SecretItemError.malformed(service: service, account: SecretItemNames.integrityAccount)) {
            try envelope().upgrade(&legacy, matching: expected) { _ in Issue.record("Replaced a different key") }
        }
        #expect(legacy.isEmpty)
    }

    @Test func temporaryFailuresKeepTheirErrorAndDoNotReplaceTheKey() throws {
        let key = SymmetricKey(size: .bits256)
        var legacy = key.withUnsafeBytes { Data($0) }
        let unavailable = IntegrityKeyEnvelope(group: "test.e1", service: service, generate: {
            throw DeviceKeyError.secureEnclaveUnavailable
        }, agree: { _, _ in throw SecureBytesError.allocationFailed })
        #expect(throws: DeviceKeyError.secureEnclaveUnavailable) {
            try unavailable.upgrade(&legacy, matching: key) { _ in Issue.record("Unexpected write") }
        }
        var saved = try envelope().wrap(key)
        #expect(throws: SecureBytesError.allocationFailed) {
            try unavailable.load(&saved)
        }
        #expect(try envelope().load(&saved) == key)
    }

    @Test func failedVerificationDoesNotReplaceTheItem() throws {
        let broken = IntegrityKeyEnvelope(group: "test.e1", service: service, generate: envelope().generate, agree: { _, peer in
            try P256.KeyAgreement.PrivateKey().sharedSecretFromKeyAgreement(with: peer)
        })
        var item = Data(repeating: 9, count: 32)
        #expect(throws: SecretItemError.malformed(service: service, account: SecretItemNames.integrityAccount)) {
            try broken.upgrade(&item, matching: SymmetricKey(data: Data(repeating: 9, count: 32))) { _ in Issue.record("Replaced without verification") }
        }
    }

    @Test func epochCopyMustBeWrappedForTheNewGroup() throws {
        let key = SymmetricKey(size: .bits256)
        var stored = try envelope().wrap(key)
        let next = envelope(group: "test.e2")
        #expect(throws: SecretItemError.malformed(service: service, account: SecretItemNames.integrityAccount)) {
            try next.load(&stored)
        }
        var copied = try next.wrap(key)
        let loaded = try next.load(&copied)
        #expect(loaded == key)
        copied[copied.count - 1] ^= 1
        #expect(throws: SecretItemError.malformed(service: service, account: SecretItemNames.integrityAccount)) {
            try next.load(&copied)
        }
    }
}

extension DeviceKeyTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHISA_TEST_KEYCHAIN_GROUP"] != nil,
                   "needs a test runner signed for SHISA_TEST_KEYCHAIN_GROUP"))
    func entitledKeychainPreservesTheLegacyItemUntilUpgrade() throws {
        let group = try #require(ProcessInfo.processInfo.environment["SHISA_TEST_KEYCHAIN_GROUP"])
        let store = KeychainItemStore(accessGroup: group)
        let service = "shisa.test.\(UUID().uuidString)"
        let account = SecretItemNames.integrityAccount
        let key = SymmetricKey(size: .bits256)
        let legacy = key.withUnsafeBytes { Data($0) }
        try store.add(service: service, account: account, data: legacy)
        defer { try? store.delete(service: service, account: account) }
        #expect(try store.readIntegrityKey(service: service) == key)
        #expect(try store.read(service: service, account: account) == legacy)
        try store.upgradeIntegrityKey(matching: key, service: service)
        let saved = try #require(try store.read(service: service, account: account))
        #expect(saved.count > legacy.count)
        #expect(try store.readIntegrityKey(service: service) == key)
        try store.upgradeIntegrityKey(matching: key, service: service)
        #expect(try store.read(service: service, account: account) == saved)
    }


    @Test func enclaveWrapPreservesLegacyIntegrityKeyAcrossReload() throws {
        let service = "synthetic.integrity"
        let group = "synthetic.e1"
        let original = SymmetricKey(size: .bits256)
        var item = original.withUnsafeBytes { Data($0) }
        var persisted = Data()
        let writer = IntegrityKeyEnvelope.secureEnclave(group: group, service: service)
        try writer.upgrade(&item, matching: original) { persisted = $0 }
        #expect(item.isEmpty)
        #expect(original.withUnsafeBytes { persisted.range(of: Data($0)) } == nil)
        let reader = IntegrityKeyEnvelope.secureEnclave(group: group, service: service)
        let loaded = try reader.load(&persisted)
        #expect(loaded == original)
    }
}
