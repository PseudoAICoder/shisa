import CryptoKit
import Foundation
import ShisaCore
import ShisaXPC
import Synchronization
import Testing
@testable import ShisaControl

/// A vault that the initializer made, served by a `ControlHandler`.
private final class ServedVault {
    let home: SetupHome
    let factory = SoftwareKeyFactory()
    let oldKey: String
    let store: VaultStore
    let unlocker: FakeUnlocker
    let handler: ControlHandler
    let audit: AuditLog
    let front = DaemonHandler(events: EventHub(), UnavailableHandler(.starting))

    init(crashAt: VaultInitializer.Step? = nil) throws {
        home = try SetupHome()
        let paths = home.paths
        oldKey = try VaultInitializer(paths: paths, factory: factory).create()
        let database = try factory.openDatabase(paths)
        store = VaultStore(paths: paths, database: database)
        unlocker = FakeUnlocker(deviceKey: try SoftwareDeviceKey())
        audit = AuditLog(url: paths.auditLog)
        let grants = GrantTable(coolOffSeconds: 30)
        let gate = Gate(grants: grants, unlocker: unlocker, audit: audit, ownerUID: getuid(), settings: GateSettings(config: Config())) { id in
            try database.document(fileID: id)
        }
        var initializer = VaultInitializer(paths: paths, factory: factory)
        initializer.crashAt = crashAt
        let signal = Signal()
        self.signal = signal
        handler = ControlHandler(
            paths: paths, store: store, volume: VaultVolume(paths: paths, catalog: VaultCatalog(), grants: grants, gate: gate), grants: grants,
            gate: gate, unlocker: unlocker, audit: audit, config: Config(), mounted: { true }, reload: {}, initializer: initializer,
            vaultClosed: front.vaultChanged, vaultReplaced: { signal.count.withLock { $0 += 1 } }
        )
        front.replace(handler)
    }

    final class Signal: Sendable { let count = Mutex(0) }
    let signal: Signal

    var paths: VaultPaths { home.paths }
    var reopens: Int { signal.count.withLock { $0 } }

    func replace(_ role: CallerRole = .app, replaceKeys: Bool = true) -> ControlResponse {
        let peer = FakePeer(role: role)
        AuditCaller.$role.withValue(role) { handler.handle(.initialize(replaceKeys: replaceKeys), peer: peer) }
        return peer.sent.last ?? .ok
    }

    func protect(_ name: String = "key") throws -> FileEntry {
        let url = home.url.appending(path: name)
        try sampleContent(20).write(to: url)
        return try store.protect(url)
    }

    var setAside: [String] {
        get throws {
            try FileManager.default.contentsOfDirectory(atPath: paths.supportDirectory.path(percentEncoded: false))
                .filter { $0.contains(".replaced-") && !$0.hasSuffix("-wal") && !$0.hasSuffix("-shm") }
        }
    }
}

@Suite struct ReplaceKeysTests {
    static let appRefusal = "This vault has files. A new recovery key needs the CLI."

    @Test(arguments: [CallerRole.cli, .app]) func anEmptyVaultGetsNewKeysAfterOneApproval(_ role: CallerRole) throws {
        let vault = try ServedVault()
        guard case .initialized(let newKey) = vault.replace(role) else {
            Issue.record("expected a recovery key")
            return
        }
        let request = try #require(vault.unlocker.calls.withLock { $0 }.first)
        #expect(vault.unlocker.callCount == 1 && request.reason == .replaceEmptyVault && request.files.isEmpty)
        #expect(PromptText.reason(for: request)
            == "make a new recovery key for the empty vault. The recovery key that you have now stops working")
        #expect(newKey != vault.oldKey && vault.store.database.isClosed && vault.reopens == 1)
        let database = try vault.factory.openDatabase(vault.paths)
        #expect(database.recipients.recovery == (try RecoveryKey.parse(newKey)).publicKeys)
        #expect(database.recipients.device == vault.factory.key?.publicKeys)
        #expect(try vault.setAside.count == 1)
        let line = try #require(AuditLog.entries(at: vault.audit.url).last)
        #expect(line["event"] == .string("init") && line["role"] == .string(role.description) && line["replaced"] == .bool(true))
    }

    @Test func eachKindOfEntryRefusesWithoutAPrompt() throws {
        let file = try ServedVault()
        _ = try file.protect()
        let deleted = try ServedVault()
        _ = try deleted.store.delete(fileID: try deleted.protect().file.id)
        let folder = try ServedVault()
        let url = folder.home.url.appending(path: "watched", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        _ = try folder.store.protectFolder(url, groups: [])
        for vault in [file, deleted, folder] {
            let before = try Data(contentsOf: vault.paths.databaseFile)
            #expect(vault.replace(.app) == .error(code: .exists, message: Self.appRefusal))
            #expect(vault.replace(.cli) == .error(code: .exists, message: VaultInitializer.vaultExistsMessage(vault.paths)))
            #expect(vault.unlocker.callCount == 0 && vault.reopens == 0 && !vault.store.database.isClosed)
            #expect(try Data(contentsOf: vault.paths.databaseFile) == before)
        }
    }

    @Test func withoutReplaceKeysAnExistingVaultIsRefused() throws {
        let vault = try ServedVault()
        #expect(isErrorCode(vault.replace(.cli, replaceKeys: false), .exists))
        #expect(vault.unlocker.callCount == 0)
    }

    @Test func aRefusedPromptChangesNothing() throws {
        let vault = try ServedVault()
        let key = try vault.factory.secrets.integrityKey()
        vault.unlocker.set(.refuse(.denied))
        #expect(isErrorCode(vault.replace(), .denied))
        #expect(try vault.factory.secrets.integrityKey() == key && vault.setAside.isEmpty)
        #expect(!vault.store.database.isClosed && vault.reopens == 0)
    }

    @Test func aFileThatComesDuringThePromptIsKept() throws {
        let vault = try ServedVault()
        let store = vault.store
        let url = vault.home.url.appending(path: "late")
        try sampleContent(20).write(to: url)
        let added = Mutex<String?>(nil)
        vault.unlocker.set(.approveAfter { added.withLock { $0 = try? store.protect(url).file.id } })
        #expect(vault.replace() == .error(code: .exists, message: Self.appRefusal))
        let id = try #require(added.withLock { $0 })
        #expect(try store.database.file(id: id) != nil)
        #expect(vault.reopens == 0)
    }

    @Test(arguments: VaultInitializer.Step.allCases) func aCrashLeavesAVaultThatOpensOrAStateWhereInitWorks(_ step: VaultInitializer.Step) throws {
        let vault = try ServedVault(crashAt: step)
        _ = vault.replace()
        let initializer = VaultInitializer(paths: vault.paths, factory: vault.factory)
        if FileManager.default.fileExists(atPath: vault.paths.databaseFile.path(percentEncoded: false)) {
            let database = try vault.factory.openDatabase(vault.paths)
            #expect(try database.catalog() == VaultCatalog())
            try VaultInitializer.creationFinished(vault.paths)
        } else {
            let key = try initializer.create(mayReplaceKeys: false)
            #expect(try vault.factory.openDatabase(vault.paths).recipients.recovery == RecoveryKey.parse(key).publicKeys)
            #expect(try vault.home.creationFiles.isEmpty)
            #expect(try vault.setAside.count == 1)
            let aside = vault.paths.supportDirectory.appending(path: try #require(vault.setAside.first))
            #expect(try Data(contentsOf: aside).starts(with: Data("SQLite format 3".utf8)), "the replaced store is kept")
        }
        #expect(!FileManager.default.fileExists(atPath: VaultInitializer.marker(vault.paths).path(percentEncoded: false)))
    }

    @Test(arguments: [VaultInitializer.Step.marked, .storeSetAside, .secretsCreated, .storeWritten, .storeCreated, .storeInPlace])
    func aCrashOfTheFirstInitLeavesNoDeadEnd(_ step: VaultInitializer.Step) throws {
        let home = try SetupHome()
        let factory = SoftwareKeyFactory()
        var crashing = VaultInitializer(paths: home.paths, factory: factory)
        crashing.crashAt = step
        #expect(throws: VaultInitializer.Crash.self) { try crashing.create() }
        if !FileManager.default.fileExists(atPath: home.paths.databaseFile.path(percentEncoded: false)) {
            _ = try VaultInitializer(paths: home.paths, factory: factory).create()
        }
        #expect(try factory.openDatabase(home.paths).catalog() == VaultCatalog())
        try VaultInitializer.creationFinished(home.paths)
        #expect(try home.creationFiles.isEmpty)
    }

    @Test func theOldHandlerIsOutOfUseBeforeTheNewRecoveryKeyGoesOut() throws {
        let vault = try ServedVault()
        let peer = NextRequestPeer(vault.front)
        vault.front.handle(.initialize(replaceKeys: true), peer: peer)
        guard case .initialized? = peer.sent.last else {
            Issue.record("expected a recovery key")
            return
        }
        #expect(peer.nextStates == [.starting] && vault.reopens == 1)
    }

    @Test func aReplacementThatFailsAfterTheCloseLeavesTheOldHandlerToo() throws {
        let vault = try ServedVault(crashAt: .secretsCreated)
        let peer = NextRequestPeer(vault.front)
        vault.front.handle(.initialize(replaceKeys: true), peer: peer)
        #expect(isErrorCode(try #require(peer.sent.last), .failure))
        #expect(peer.nextStates == [.starting] && vault.reopens == 1)
    }

    @Test func aReplacementThatFailsBeforeTheCloseKeepsTheHandler() throws {
        let vault = try ServedVault(crashAt: .marked)
        let peer = NextRequestPeer(vault.front)
        vault.front.handle(.initialize(replaceKeys: true), peer: peer)
        #expect(isErrorCode(try #require(peer.sent.last), .failure))
        #expect(peer.nextStates == [.open] && vault.reopens == 0)
    }

    @Test func theAppMayNotDeleteTheKeysOfAVaultWhoseStoreIsMissing() throws {
        let vault = try ServedVault()
        try FileManager.default.removeItem(at: vault.paths.databaseFile)
        let setup = VaultSetupHandler(paths: vault.paths, factory: vault.factory)
        let app = FakePeer(role: .app)
        setup.handle(.initialize(replaceKeys: true), peer: app)
        #expect(app.sent == [.error(code: .exists, message: VaultInitializer.keysExistMessage)])
        let cli = FakePeer(role: .cli)
        setup.handle(.initialize(replaceKeys: true), peer: cli)
        guard case .initialized? = cli.sent.last else {
            Issue.record("expected a recovery key")
            return
        }
    }
}

@Suite struct DaemonHandlerTests {
    @Test func eventsWorkWhileTheVaultStaysClosed() throws {
        let hub = EventHub()
        let check = RuntimeCheck(id: .installLocation, outcome: .doNotMount, detail: "x", fix: nil)
        hub.report(.checkFailed(check))
        let name = "test.closed.\(UUID().uuidString.prefix(8))"
        let listener = XPCControlListener(service: .anonymous(name: name), admission: .test,
                                          handler: DaemonHandler(events: hub, UnavailableHandler(.closed(check))))
        listener.start()
        defer { listener.stop() }
        func connect() throws -> XPCControlClient {
            try XPCControlClient.connect(to: .endpoint(listener.endpoint!, name: name), peerCheck: .off, testRole: .app, helloTimeout: 5)
        }
        let events = try connect().subscribe(after: 0, timeout: 5)
        #expect(try events.next(timeout: 5).data.check?.id == "install_location")
        guard case .status(let report) = try connect().call(.status, timeout: 5) else {
            Issue.record("expected a status")
            return
        }
        #expect(report.vault == .closed(check))
        #expect(report.checks == [check.result])
        let error = try connect().call(.list, timeout: 5)
        #expect(error == .error(code: .failure, message: check.result.detail, check: CheckReference(.installLocation)))
        #expect(try connect().call(.shown(id: 1, visible: true), timeout: 5) == .ok)
    }

    @Test func theAuditLineOfAChangeNamesTheRoleOfTheCaller() async throws {
        let rig = try ControlRig()
        let front = DaemonHandler(events: EventHub(), rig.handler)
        front.handle(.lock, peer: FakePeer(role: .app))
        front.handle(.lock, peer: FakePeer(role: .cli))
        let lines = AuditLog.entries(at: rig.paths.auditLog).filter { $0["event"] == .string("lock") }
        #expect(lines.map { $0["role"] } == [.string("app"), .string("cli")])
    }

    @Test func statusGivesTheHoldReasons() throws {
        let rig = try ControlRig()
        let handler = ControlHandler(paths: rig.paths, store: rig.store, volume: rig.volume, grants: rig.grants, gate: rig.gate, unlocker: rig.unlocker,
                                     audit: rig.audit, config: Config(), mounted: { true }, reload: {}, holdReasons: { ["a test reason"] })
        for (handler, reasons) in [(handler, ["a test reason"]), (rig.handler, [])] {
            let peer = FakePeer()
            handler.handle(.status, peer: peer)
            guard case .status(let report)? = peer.sent.last else {
                Issue.record("expected a status")
                return
            }
            #expect(report.holdReasons == reasons && report.vault == .open)
        }
    }
}
