import CryptoKit
import Darwin
import Dispatch
import Foundation
import ShisaApple
import ShisaCore
import Synchronization

package struct NewDeviceKey {
    package let blobs: DeviceKeyBlobs
    package let publicKeys: DevicePublicKeys

    package init(blobs: DeviceKeyBlobs, publicKeys: DevicePublicKeys) {
        self.blobs = blobs
        self.publicKeys = publicKeys
    }
}

package protocol DeviceKeyFactory: Sendable {
    var secrets: VaultSecrets { get }
    func makeDeviceKey() throws -> NewDeviceKey
}

package struct SecureEnclaveDeviceKeyFactory: DeviceKeyFactory {
    package let secrets: VaultSecrets

    package init(configuration: KeychainConfiguration = .current) {
        secrets = VaultSecrets(store: KeychainItemStore(configuration: configuration), names: configuration.names)
    }

    package func makeDeviceKey() throws -> NewDeviceKey {
        do {
            let key = try DeviceKey.create()
            return NewDeviceKey(blobs: key.blobs, publicKeys: key.publicKeys)
        } catch SecretItemError.lockedRetryAfterUnlock {
            throw ControlFailure(.failure, SecretItemError.lockedRetryAfterUnlock.description)
        } catch {
            throw ControlFailure(.failure, "Could not create the device keys.")
        }
    }
}

#if DEBUG
package struct SoftwareDeviceKeyFactory: DeviceKeyFactory {
    package static let environmentName = "SHISA_TEST_DEVICE_KEY"
    package static let placeholderBlob = Data("software-test-key".utf8)

    package let keyFile: URL

    package init(keyFile: URL) {
        self.keyFile = keyFile
    }

    package var secrets: VaultSecrets {
        VaultSecrets(store: FileSecretStore(directory: TestSecretItems.directory(forDeviceKeyFile: keyFile)),
                     names: KeychainConfiguration.current.names)
    }

    package func makeDeviceKey() throws -> NewDeviceKey {
        do {
            let key = try SoftwareDeviceKey()
            Darwin.unlink(keyFile.path(percentEncoded: false))
            try key.rawRepresentation.withUnsafeBytes { try FileIO.writeNew(bytes: $0, to: keyFile) }
            return NewDeviceKey(blobs: DeviceKeyBlobs(mlkem: Self.placeholderBlob, p256: Self.placeholderBlob), publicKeys: key.publicKeys)
        } catch {
            throw ControlFailure(.failure, "cannot write the test device key: \(describeVaultError(error))")
        }
    }
}
#endif

package enum DeviceKeyFactories {
    package static func current(environment: [String: String] = ProcessInfo.processInfo.environment) -> any DeviceKeyFactory {
        #if DEBUG
        if let path = environment[SoftwareDeviceKeyFactory.environmentName], !path.isEmpty {
            return SoftwareDeviceKeyFactory(keyFile: URL(filePath: path))
        }
        #endif
        return SecureEnclaveDeviceKeyFactory()
    }
}

/// Makes a new vault: the device key, the keychain items and the store (design spec 4.9 `init`, install spec 7).
/// Runs in the daemon, because only the daemon has the keychain group.
///
/// The store gets its final name only when it is complete. While `vault.creating` exists and `vault.sqlite` does not, the
/// keychain items belong to a creation that stopped early, so a new `init` may replace them. Thus a crash at any step
/// leaves a vault that opens or a state in which `init` works again.
package struct VaultInitializer: Sendable {
    package enum Step: CaseIterable, Sendable {
        case marked, storeClosed, storeFileSetAside, storeSetAside, secretsCreated, storeWritten, storeCreated, storeInPlace
    }

    /// Stands for a stop of the daemon in a test: no cleanup runs after it.
    struct Crash: Error {
        let step: Step
    }

    package let paths: VaultPaths
    package let factory: any DeviceKeyFactory
    var crashAt: Step?

    package init(paths: VaultPaths, factory: any DeviceKeyFactory) {
        self.paths = paths
        self.factory = factory
    }

    static func marker(_ paths: VaultPaths) -> URL {
        paths.supportDirectory.appending(path: "vault.creating")
    }

    private static func newStore(_ paths: VaultPaths) -> URL {
        paths.supportDirectory.appending(path: "\(VaultDatabase.fileName).new")
    }

    /// Call it after the vault opened: its keychain items are complete, and a store that opens has all of its rows, so it
    /// needs no file that a creation left under the name `vault.sqlite.new`.
    package static func creationFinished(_ paths: VaultPaths) throws {
        try removeNewStore(paths)
        let marker = marker(paths)
        guard exists(marker) else { return }
        try remove(marker)
        try FileIO.fsyncDirectory(paths.supportDirectory)
    }

    /// Makes a vault where none exists. `mayReplaceKeys` is false for a caller that may not delete the keys of an earlier
    /// vault whose store is missing.
    package func create(replaceKeys: Bool = false, mayReplaceKeys: Bool = true, now: Date = Date()) throws -> String {
        guard !Self.exists(paths.databaseFile) else {
            throw ControlFailure(.exists, Self.vaultExistsMessage(paths))
        }
        return try describingFailures {
            if try factory.secrets.hasAnyItem(), !Self.exists(Self.marker(paths)), !(replaceKeys && mayReplaceKeys) {
                throw ControlFailure(.exists, Self.keysExistMessage)
            }
            return try build(replacing: nil, now: now)
        }
    }

    /// Replaces a vault that has no entry. The caller holds the lock of all changes to `database` and has the approval.
    /// After a return or an error, `database.isClosed` says whether the vault must be opened again. The replaced store
    /// stays beside the new one as `vault.sqlite.replaced-<time>`.
    package func replace(_ database: VaultDatabase, now: Date = Date()) throws -> String {
        try describingFailures {
            guard try database.hasNoEntry() else { throw ControlFailure(.exists, Self.vaultExistsMessage(paths)) }
            return try build(replacing: database, now: now)
        }
    }

    private func build(replacing old: VaultDatabase?, now: Date) throws -> String {
        try FileIO.ensureDirectory(paths.supportDirectory)
        try FileIO.ensureDirectory(paths.logDirectory)
        let mountPoint = paths.mountPoint
        if old == nil {
            try FileIO.ensureDirectory(mountPoint)
            _ = chmod(mountPoint.path(percentEncoded: false), 0o500)
        }

        let device = try factory.makeDeviceKey()
        let recovery = try RecoveryKey.generate()
        if !Self.exists(paths.configFile) {
            try Config().save(to: paths.configFile)
        }
        try FileIO.atomicWrite(Data(), to: Self.marker(paths))
        try reached(.marked)
        if let old {
            old.close()
            try reached(.storeClosed)
        }
        try setStoreAside(now: now)
        try reached(.storeSetAside)
        do {
            let integrityKey = try factory.secrets.create(deviceKey: device.blobs)
            try reached(.secretsCreated)
            try createStore(integrityKey: integrityKey, recipients: RecipientPublicKeys(device: device.publicKeys, recovery: recovery.publicKeys), now: now)
        } catch let crash as Crash {
            throw crash
        } catch {
            try? factory.secrets.removeAll()
            throw error
        }
        try reached(.storeInPlace)
        try? Self.creationFinished(paths)
        return recovery.text
    }

    private func createStore(integrityKey: SymmetricKey, recipients: RecipientPublicKeys, now: Date) throws {
        let new = Self.newStore(paths)
        try Self.removeNewStore(paths)
        let store = try VaultDatabase.create(at: new, integrityKey: integrityKey, recipients: recipients,
                                             epoch: KeychainConfiguration.securityEpoch, now: now)
        try reached(.storeWritten)
        try store.closeAsOneFile()
        try reached(.storeCreated)
        try FileIO.renameExclusively(from: new, to: paths.databaseFile)
        do {
            try FileIO.fsyncDirectory(paths.supportDirectory)
        } catch {
            try Self.remove(paths.databaseFile)
            throw error
        }
    }

    private static func removeNewStore(_ paths: VaultPaths) throws {
        for suffix in storeSuffixes { try remove(adding(suffix, to: newStore(paths))) }
    }

    private static let storeSuffixes = ["", "-wal", "-shm"]

    /// Moves the store and its side files away. The store goes first: without its `-wal` file it could not open, and
    /// without the store `init` works again and moves the side files that are left before it makes a new store.
    private func setStoreAside(now: Date) throws {
        let present = Self.storeSuffixes.filter { Self.exists(Self.adding($0, to: paths.databaseFile)) }
        guard !present.isEmpty else { return }
        let base = "\(VaultDatabase.fileName).replaced-\(Int(now.timeIntervalSince1970))"
        let names = [base] + (2...1000).map { "\(base).\($0)" }
        guard let aside = names.map({ paths.supportDirectory.appending(path: $0) })
            .first(where: { name in Self.storeSuffixes.allSatisfy { !Self.exists(Self.adding($0, to: name)) } })
        else { throw ControlFailure(.failure, "cannot keep the replaced vault: too many copies in \(paths.tildePath(paths.supportDirectory))") }
        for suffix in present {
            try FileIO.renameExclusively(from: Self.adding(suffix, to: paths.databaseFile), to: Self.adding(suffix, to: aside))
            if suffix.isEmpty { try reached(.storeFileSetAside) }
        }
        try FileIO.fsyncDirectory(paths.supportDirectory)
    }

    private func reached(_ step: Step) throws {
        if step == crashAt { throw Crash(step: step) }
    }

    private static func adding(_ suffix: String, to url: URL) -> URL {
        url.deletingLastPathComponent().appending(path: url.lastPathComponent + suffix)
    }

    private static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path(percentEncoded: false), &info) == 0
    }

    private static func remove(_ url: URL) throws {
        let path = url.path(percentEncoded: false)
        guard unlink(path) == 0 || errno == ENOENT else { throw FileIOError.posix(operation: "unlink", path: path, errno: errno) }
    }

    private func describingFailures<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let failure as ControlFailure {
            throw failure
        } catch let crash as Crash {
            throw crash
        } catch SecretItemError.lockedRetryAfterUnlock {
            throw ControlFailure(.failure, SecretItemError.lockedRetryAfterUnlock.description)
        } catch {
            throw ControlFailure(.failure, "cannot create the vault: \(describeVaultError(error))")
        }
    }

    package static func vaultExistsMessage(_ paths: VaultPaths) -> String {
        "a vault already exists at \(paths.tildePath(paths.supportDirectory)); nothing was changed"
    }

    package static var keysExistMessage: String {
        "the secret store already holds the device key of an earlier vault (security epoch \(KeychainConfiguration.securityEpoch)); "
            + "nothing was changed. To make new keys, run `shisa init --replace-keys`"
    }
}

/// The daemon's handler while no vault exists: it answers `status` and `init` and refuses the rest.
package final class VaultSetupHandler: ControlRequestHandling {
    private let paths: VaultPaths
    private let factory: any DeviceKeyFactory
    private let audit: AuditLog?
    private let checks: [CheckResult]
    private let vaultCreated: @Sendable () -> Void
    private let creating = Mutex(false)
    private let created = DispatchSemaphore(value: 0)

    /// Calls `vaultCreated` before the reply with the recovery key goes out, so the next request of the client does not
    /// come to this handler.
    package init(paths: VaultPaths, factory: any DeviceKeyFactory, audit: AuditLog? = nil, checks: [CheckResult] = [],
                 vaultCreated: @escaping @Sendable () -> Void = {}) {
        self.paths = paths
        self.factory = factory
        self.audit = audit
        self.checks = checks
        self.vaultCreated = vaultCreated
    }

    /// Returns after the reply with the recovery key was sent.
    package func waitUntilCreated() {
        created.wait()
    }

    package func handle(_ request: ControlRequest, peer: any ControlPeer) {
        switch request {
        case .initialize(let replaceKeys):
            let claimed = creating.withLock { busy in
                guard !busy else { return false }
                busy = true
                return true
            }
            guard claimed else {
                peer.send(.error(code: .failure, message: "another `shisa init` is running"))
                return
            }
            do {
                let recoveryKey = try VaultInitializer(paths: paths, factory: factory)
                    .create(replaceKeys: replaceKeys, mayReplaceKeys: peer.role == .cli)
                audit?.record(.initialize, ["replaced": .bool(false)])
                vaultCreated()
                peer.send(.initialized(recoveryKey: recoveryKey))
                created.signal()
            } catch let failure as ControlFailure {
                creating.withLock { $0 = false }
                peer.send(.error(code: failure.code, message: failure.message, check: failure.check))
            } catch {
                creating.withLock { $0 = false }
                peer.send(.error(code: .failure, message: describeVaultError(error)))
            }
        default:
            UnavailableHandler(.none, checks: checks).handle(request, peer: peer)
        }
    }
}

/// The daemon's handler while the vault is not open: `status` says why, and each other request gets that as its error.
/// `lock` still succeeds: no grant is live.
package struct UnavailableHandler: ControlRequestHandling {
    package let vault: VaultStatus

    private let checks: [CheckResult]
    private let nativeCheck: RuntimeCheck?

    package init(_ vault: VaultStatus, checks: [CheckResult] = []) {
        self.checks = checks
        self.vault = vault
        nativeCheck = nil
    }

    package init(closedBy check: RuntimeCheck, checks: [CheckResult] = []) {
        self.checks = checks
        vault = .closed(check)
        var evidence = check
        evidence.detail = ShellText.printable(check.detail)
        nativeCheck = evidence
    }

    private var report: StatusReport {
        var result = StatusReport(closed: vault, checks: checks)
        result.nativeCheck = nativeCheck
        return result
    }

    package func handle(_ request: ControlRequest, peer: any ControlPeer) {
        switch request {
        case .lock:
            peer.send(.ok)
        case .status:
            peer.send(.status(report))
        default:
            guard let refusal = report.clientRefusal else { return }
            peer.send(.error(code: refusal.code, message: refusal.message, check: vault.check?.reference))
        }
    }
}

/// The first handler of each request: it serves the events in every state of the daemon, also when the vault stays closed
/// or does not exist, and gives each other request to the handler of the current state. Each audit line of a request
/// names the role of its caller.
package final class DaemonHandler: ControlRequestHandling {
    private let events: EventHub
    private let current: Mutex<any ControlRequestHandling>

    package let checks: [CheckResult]

    package init(events: EventHub, _ first: any ControlRequestHandling, checks: [CheckResult] = []) {
        self.checks = checks
        self.events = events
        current = Mutex(first)
    }

    /// Changes who answers new requests. A request that already runs keeps its handler.
    package func replace(_ handler: any ControlRequestHandling) {
        current.withLock { $0 = handler }
    }

    /// New requests get the state `starting` until `replace` names the handler of the new vault.
    package func vaultChanged() {
        replace(UnavailableHandler(.starting, checks: checks))
    }

    package func handle(_ request: ControlRequest, peer: any ControlPeer) {
        switch request {
        case .subscribe(let after):
            stream(after: after, to: peer)
        case .shown(let id, let visible):
            events.app.answer(id, visible: visible)
            peer.send(.ok)
        default:
            let handler = current.withLock { $0 }
            AuditCaller.$role.withValue(peer.role) { handler.handle(request, peer: peer) }
        }
    }

    private func stream(after: Int?, to peer: any ControlPeer) {
        let app = events.app
        guard let subscription = events.subscribe(after: after, role: peer.role, opened: {
            peer.openStream(.subscribed) { request in
                guard case .shown(let id, let visible) = request else {
                    return .error(code: .usage, message: "the request \(request.operation.rawValue) needs its own connection")
                }
                app.answer(id, visible: visible)
                return .ok
            }
        }, deliver: { peer.send(.event($0)) }, closed: { peer.closeStream() }) else {
            peer.send(.error(code: .failure, message: "Event IDs are unavailable."))
            return
        }
        defer { events.unsubscribe(subscription) }
        while !peer.waitForClosure(timeout: 3600) {}
    }
}
