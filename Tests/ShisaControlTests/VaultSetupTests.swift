import CryptoKit
import Darwin
import Foundation
import ShisaApple
import ShisaCore
import ShisaXPC
import Synchronization
import Testing
@testable import ShisaControl

final class SoftwareKeyFactory: DeviceKeyFactory, @unchecked Sendable {
    private(set) var key: SoftwareDeviceKey?
    let items = InMemorySecretStore()
    let secrets: VaultSecrets

    init(store: (any SecretItemStore)? = nil) {
        secrets = VaultSecrets(store: store ?? items, names: SecretItemNames(servicePrefix: "test.shisa"))
    }

    func makeDeviceKey() throws -> NewDeviceKey {
        let key = try SoftwareDeviceKey()
        self.key = key
        let placeholder = Data("software-test-key".utf8)
        return NewDeviceKey(blobs: DeviceKeyBlobs(mlkem: placeholder, p256: placeholder), publicKeys: key.publicKeys)
    }

    func openDatabase(_ paths: VaultPaths) throws -> VaultDatabase {
        try VaultDatabase.open(at: paths.databaseFile, integrityKey: secrets.integrityKey())
    }
}

/// Runs `action` at the first new secret item, so a test can act in the middle of a creation.
final class HookedSecretStore: TestSecretItemStore {
    private let items = InMemorySecretStore()
    private let action: @Sendable () throws -> Void

    init(_ action: @escaping @Sendable () throws -> Void) {
        self.action = action
    }

    func read(service: String, account: String) throws -> Data? { try items.read(service: service, account: account) }

    func add(service: String, account: String, data: Data) throws {
        if items.count == 0 { try action() }
        try items.add(service: service, account: account, data: data)
    }

    func delete(service: String, account: String) throws { try items.delete(service: service, account: account) }
}

final class SetupHome {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "shisa-setup-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    var paths: VaultPaths { VaultPaths(home: url) }

    /// The files of the vault folder that a creation uses only before the store has its name.
    var creationFiles: [String] {
        get throws {
            try FileManager.default.contentsOfDirectory(atPath: paths.supportDirectory.path(percentEncoded: false))
                .filter { $0.hasPrefix("vault.sqlite.new") || $0 == "vault.creating" }.sorted()
        }
    }
}

private func mode(_ url: URL) throws -> Int {
    (try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.posixPermissions] as? Int ?? 0) & 0o777
}

@Suite struct VaultInitializerTests {
    @Test func createsTheVaultAndReturnsAUsableRecoveryKey() throws {
        let home = try SetupHome()
        let factory = SoftwareKeyFactory()
        let text = try VaultInitializer(paths: home.paths, factory: factory).create()
        #expect(text.hasPrefix("SHRK-2-"))
        let recovery = try RecoveryKey.parse(text)

        let database = try factory.openDatabase(home.paths)
        #expect(database.recipients.device == factory.key?.publicKeys)
        #expect(database.recipients.recovery == recovery.publicKeys)
        #expect(database.epoch == 1)
        #expect(try database.catalog() == VaultCatalog())
        #expect(factory.items.count == 3)
        #expect(try Config.load(from: home.paths.configFile) == Config())

        #expect(try mode(home.paths.supportDirectory) == 0o700)
        #expect(try mode(home.paths.databaseFile) == 0o600)
        #expect(try mode(home.paths.mountPoint) == 0o500)
        #expect(try mode(home.paths.mountPoint.deletingLastPathComponent()) == 0o700)
        let names = try FileManager.default.contentsOfDirectory(atPath: home.paths.supportDirectory.path(percentEncoded: false))
        #expect(!names.contains("keys.json") && !names.contains("index.json") && !names.contains("store"))
        #expect(!names.contains("control.sock"))
    }

    @Test func theNewStoreIsOneCompleteFile() throws {
        let home = try SetupHome()
        let factory = SoftwareKeyFactory()
        let text = try VaultInitializer(paths: home.paths, factory: factory).create()
        let names = try FileManager.default.contentsOfDirectory(atPath: home.paths.supportDirectory.path(percentEncoded: false))
        #expect(names.filter { $0.hasPrefix("vault.") } == ["vault.sqlite"])
        let copy = try VaultDatabase.inspectCopy(at: home.paths.databaseFile, integrityKey: factory.secrets.integrityKey())
        #expect(try copy.recipients.recovery == RecoveryKey.parse(text).publicKeys)
    }

    @Test func theSideFilesOfAnEarlierCreationHoldNothingAndGo() throws {
        let home = try SetupHome()
        let factory = SoftwareKeyFactory()
        let device = try factory.makeDeviceKey()
        let recovery = try RecoveryKey.generate()
        let key = try factory.secrets.create(deviceKey: device.blobs)
        let new = home.paths.supportDirectory.appending(path: "vault.sqlite.new")
        try VaultDatabase.create(at: new, integrityKey: key, recipients: RecipientPublicKeys(device: device.publicKeys, recovery: recovery.publicKeys),
                                 epoch: 1).close()
        try FileManager.default.moveItem(at: new, to: home.paths.databaseFile)
        #expect(try home.creationFiles == ["vault.sqlite.new-shm", "vault.sqlite.new-wal"])
        let wal = home.paths.supportDirectory.appending(path: "vault.sqlite.new-wal")
        #expect(try Data(contentsOf: wal).isEmpty)

        let database = try factory.openDatabase(home.paths)
        try VaultInitializer.creationFinished(home.paths)
        #expect(try home.creationFiles.isEmpty)
        #expect(database.recipients.recovery == recovery.publicKeys)
        database.close()
        #expect(try factory.openDatabase(home.paths).recipients.device == device.publicKeys)
    }

    @Test func aMarkThatCannotBeRemovedDoesNotLoseTheRecoveryKey() throws {
        let home = try SetupHome()
        let mark = VaultInitializer.marker(home.paths).path(percentEncoded: false)
        let factory = SoftwareKeyFactory(store: HookedSecretStore { #expect(chflags(mark, UInt32(UF_IMMUTABLE)) == 0) })
        defer { chflags(mark, 0) }
        let text = try VaultInitializer(paths: home.paths, factory: factory).create()
        #expect(FileManager.default.fileExists(atPath: mark))
        #expect(try factory.openDatabase(home.paths).recipients.recovery == RecoveryKey.parse(text).publicKeys)
    }

    @Test func refusesWhenAVaultExistsAndChangesNothing() throws {
        let home = try SetupHome()
        let factory = SoftwareKeyFactory()
        _ = try VaultInitializer(paths: home.paths, factory: factory).create()
        let before = try Data(contentsOf: home.paths.databaseFile)
        let key = try factory.secrets.integrityKey()
        for replace in [false, true] {
            #expect(throws: ControlFailure.self) { try VaultInitializer(paths: home.paths, factory: factory).create(replaceKeys: replace) }
        }
        #expect(try Data(contentsOf: home.paths.databaseFile) == before)
        #expect(try factory.secrets.integrityKey() == key)
    }

    @Test func refusesWhenKeychainItemsOfThisEpochExistAndTheStoreIsGone() throws {
        let home = try SetupHome()
        let factory = SoftwareKeyFactory()
        _ = try VaultInitializer(paths: home.paths, factory: factory).create()
        try FileManager.default.removeItem(at: home.paths.databaseFile)
        let blobs = try factory.secrets.deviceKeyBlobs()
        let key = try factory.secrets.integrityKey()
        #expect(throws: ControlFailure(.exists, VaultInitializer.keysExistMessage)) {
            try VaultInitializer(paths: home.paths, factory: factory).create()
        }
        #expect(VaultInitializer.keysExistMessage.contains("--replace-keys"))
        #expect(try factory.secrets.deviceKeyBlobs() == blobs)
        #expect(try factory.secrets.integrityKey() == key)
        #expect(!FileManager.default.fileExists(atPath: home.paths.databaseFile.path(percentEncoded: false)))
    }

    @Test func replaceKeysMakesNewItemsAndANewStore() throws {
        let home = try SetupHome()
        let factory = SoftwareKeyFactory()
        let first = try VaultInitializer(paths: home.paths, factory: factory).create()
        let firstDevice = factory.key?.publicKeys
        let firstIntegrity = try factory.secrets.integrityKey()
        try FileManager.default.removeItem(at: home.paths.databaseFile)
        let second = try VaultInitializer(paths: home.paths, factory: factory).create(replaceKeys: true)
        #expect(first != second)
        #expect(factory.key?.publicKeys != firstDevice)
        #expect(try factory.secrets.integrityKey() != firstIntegrity)
        #expect(factory.items.count == 3)
        let database = try factory.openDatabase(home.paths)
        #expect(database.recipients.recovery == (try RecoveryKey.parse(second)).publicKeys)
    }

    @Test func aFailedStoreCreateRemovesTheNewSecretItems() throws {
        let home = try SetupHome()
        try FileManager.default.createDirectory(at: home.paths.supportDirectory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: home.paths.databaseFile.path(percentEncoded: false),
                                                   withDestinationPath: "/nonexistent/vault.sqlite")
        let factory = SoftwareKeyFactory()
        #expect(throws: ControlFailure.self) { try VaultInitializer(paths: home.paths, factory: factory).create() }
        #expect(factory.items.count == 0)
    }

    @Test func eachInitGivesADifferentRecoveryKey() throws {
        let first = try VaultInitializer(paths: try SetupHome().paths, factory: SoftwareKeyFactory()).create()
        let second = try VaultInitializer(paths: try SetupHome().paths, factory: SoftwareKeyFactory()).create()
        #expect(first != second)
    }

    @Test func theDebugSoftwareKeyPathWritesAKeyFileTheDaemonCanLoad() throws {
        let home = try SetupHome()
        let keyFile = home.url.appending(path: "device.key")
        let factory = DeviceKeyFactories.current(environment: ["SHISA_TEST_DEVICE_KEY": keyFile.path(percentEncoded: false)])
        let text = try VaultInitializer(paths: home.paths, factory: factory).create()
        #expect(text.hasPrefix("SHRK-2-"))
        let key = try SoftwareDeviceKey(rawRepresentation: Data(contentsOf: keyFile))
        let items = FileSecretStore(directory: TestSecretItems.directory(forDeviceKeyFile: keyFile))
        let secrets = VaultSecrets(store: items, names: factory.secrets.names)
        let database = try VaultDatabase.open(at: home.paths.databaseFile, integrityKey: secrets.integrityKey())
        #expect(database.recipients.device == key.publicKeys)
        #expect(try mode(keyFile) == 0o600)
    }

    @Test func withoutTheTestVariableTheSecureEnclaveFactoryIsUsed() {
        #expect(DeviceKeyFactories.current(environment: [:]) is SecureEnclaveDeviceKeyFactory)
    }
}

@Suite(.serialized) struct VaultSetupHandlerTests {
    final class Fixture {
        let home: SetupHome
        let factory = SoftwareKeyFactory()
        let handler: VaultSetupHandler
        let name = "test.setup.\(UUID().uuidString.prefix(8))"
        let listener: XPCControlListener

        init() throws {
            home = try SetupHome()
            handler = VaultSetupHandler(paths: home.paths, factory: factory)
            listener = XPCControlListener(service: .anonymous(name: name), admission: .test, handler: handler)
            listener.start()
        }

        deinit {
            listener.stop()
        }

        func connect() throws -> XPCControlClient {
            try XPCControlClient.connect(to: .endpoint(listener.endpoint!, name: name), peerCheck: .off, helloTimeout: 5)
        }
    }

    @Test func withoutAVaultOnlyInitAndLockAreAnswered() throws {
        let fixture = try Fixture()
        let client = try fixture.connect()
        let status = try client.call(.status, timeout: 5)
        guard case .status(let report) = status else {
            Issue.record("expected a status")
            return
        }
        #expect(report.vault.state == .none && !report.mounted)
        #expect(status.refusal?.code == .notFound)
        #expect(status.refusal?.message.contains("shisa init") == true)
        #expect(isErrorCode(try client.call(.list, timeout: 5), .notFound))
        #expect(try client.call(.lock, timeout: 5) == .ok)
    }

    @Test func initReturnsTheRecoveryKeyOnceAndWakesTheDaemon() throws {
        let fixture = try Fixture()
        let woke = DispatchSemaphore(value: 0)
        let handler = fixture.handler
        Thread.detachNewThread {
            handler.waitUntilCreated()
            woke.signal()
        }
        let client = try fixture.connect()
        guard case .initialized(let text) = try client.call(.initialize(replaceKeys: false), timeout: 10) else {
            Issue.record("expected the recovery key")
            return
        }
        #expect(try RecoveryKey.parse(text).publicKeys == fixture.factory.openDatabase(fixture.home.paths).recipients.recovery)
        #expect(woke.wait(timeout: .now() + 5) == .success)
        #expect(isErrorCode(try client.call(.initialize(replaceKeys: false), timeout: 5), .failure))
    }

    @Test func theSetupHandlerIsOutOfUseBeforeTheRecoveryKeyGoesOut() throws {
        let home = try SetupHome()
        let front = DaemonHandler(events: EventHub(), UnavailableHandler(.starting))
        let setup = VaultSetupHandler(paths: home.paths, factory: SoftwareKeyFactory(), vaultCreated: front.vaultChanged)
        front.replace(setup)
        let peer = NextRequestPeer(front)
        front.handle(.initialize(replaceKeys: false), peer: peer)
        guard case .initialized? = peer.sent.last else {
            Issue.record("expected the recovery key")
            return
        }
        #expect(peer.nextStates == [.starting])
        setup.waitUntilCreated()
    }

    @Test func aFailedCreationKeepsTheSetupHandler() throws {
        let home = try SetupHome()
        let fails = Mutex(true)
        let factory = SoftwareKeyFactory(store: HookedSecretStore {
            if fails.withLock({ $0 }) { throw ControlFailure(.failure, "no item") }
        })
        let front = DaemonHandler(events: EventHub(), UnavailableHandler(.starting))
        front.replace(VaultSetupHandler(paths: home.paths, factory: factory, vaultCreated: front.vaultChanged))
        let peer = NextRequestPeer(front)
        front.handle(.initialize(replaceKeys: false), peer: peer)
        #expect(peer.sent == [.error(code: .failure, message: "no item")] && peer.nextStates == [.none])
        fails.withLock { $0 = false }
        front.handle(.initialize(replaceKeys: false), peer: peer)
        guard case .initialized? = peer.sent.last else {
            Issue.record("expected the recovery key")
            return
        }
        #expect(peer.nextStates == [.none, .starting])
    }

    @Test func aRefusedInitCanBeTriedAgainWithReplaceKeys() throws {
        let fixture = try Fixture()
        _ = try fixture.factory.secrets.create(deviceKey: DeviceKeyBlobs(mlkem: Data([1]), p256: Data([2])))
        let client = try fixture.connect()
        guard case .error(.exists, let message, _) = try client.call(.initialize(replaceKeys: false), timeout: 5) else {
            Issue.record("expected exists")
            return
        }
        #expect(message.contains("--replace-keys"))
        guard case .initialized = try client.call(.initialize(replaceKeys: true), timeout: 10) else {
            Issue.record("expected the recovery key")
            return
        }
        #expect(try fixture.factory.secrets.deviceKeyBlobs().mlkem != Data([1]))
    }

    @Test func damagedRowCannotInsertTerminalCommandsInRecoveryAdvice() throws {
        let failure = IntegrityFailure(table: "keys", key: "key\u{1b}[2J\n`cmd`")
        let check = RuntimeChecks.secrets(failure: describeVaultError(VaultDatabaseError.integrity(failure)))
        let handler = UnavailableHandler(closedBy: check)
        let peer = FakePeer()
        handler.handle(.status, peer: peer)
        handler.handle(.initialize(replaceKeys: false), peer: peer)
        let fix = try #require(check.fix)
        let expected = ShellText.printable(check.detail) + " " + fix
        #expect(peer.sent.map { $0.refusal?.message } == [expected, expected])
        #expect(!expected.contains("\u{1b}"))
        #expect(!expected.contains("\n"))
        #expect(expected.contains("`shisa recover"))
    }

    @Test func unavailableIncludesRepairAdviceForOrdinaryCommandsAndStatus() {
        let check = RuntimeCheck(id: .installLocation, outcome: .doNotMount, detail: "Bad location.", fix: "Reinstall Shisa.")
        let handler = UnavailableHandler(closedBy: check)
        let peer = FakePeer()
        handler.handle(.status, peer: peer)
        handler.handle(.initialize(replaceKeys: false), peer: peer)
        #expect(peer.sent.map { $0.refusal?.message } == Array(repeating: "Bad location. Reinstall Shisa.", count: 2))
    }

    @Test func unavailableAnswersEverythingButLockWithItsMessage() {
        let handler = UnavailableHandler(.locked)
        let peer = FakePeer()
        handler.handle(.status, peer: peer)
        handler.handle(.lock, peer: peer)
        handler.handle(.initialize(replaceKeys: false), peer: peer)
        let message = "The secret store is locked. Unlock the device and try again."
        #expect(peer.sent == [.status(StatusReport(closed: .locked)), .ok, .error(code: .failure, message: message)])
        #expect(peer.sent[0].refusal?.message == message)
    }
}
