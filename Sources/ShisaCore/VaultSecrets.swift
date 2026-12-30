import CryptoKit
import Foundation
import Synchronization

public enum SecretItemError: Error, Equatable, Sendable, CustomStringConvertible {
    case lockedRetryAfterUnlock
    case missingEntitlement
    case duplicate(service: String, account: String)
    case notFound(service: String, account: String)
    case malformed(service: String, account: String)
    case unexpected(status: Int32)

    public var description: String {
        switch self {
        case .lockedRetryAfterUnlock: "The secret store is locked. Unlock the device and try again."
        case .missingEntitlement: "The device denied access to the secret store."
        case .duplicate: "The secret store already contains this item."
        case .notFound: "A required secret is missing."
        case .malformed: "A required secret is damaged."
        case .unexpected: "The secret store operation failed."
        }
    }
}

/// Generic password items, addressed by service and account. The keychain in the daemon; in memory in tests.
public protocol SecretItemStore: Sendable {
    func read(service: String, account: String) throws -> Data?
    func add(service: String, account: String, data: Data) throws
    func delete(service: String, account: String) throws
    func contains(service: String, account: String) throws -> Bool
    func readIntegrityKey(service: String) throws -> SymmetricKey?
    func addIntegrityKey(_ key: SymmetricKey, service: String) throws
    func upgradeIntegrityKey(matching key: SymmetricKey, service: String) throws
}

/// The service names of the vault's items (install spec 7.1, 7.3).
public struct SecretItemNames: Equatable, Sendable {
    public static let mlkemAccount = "mlkem1024"
    public static let p256Account = "p256"
    public static let integrityAccount = "hmac-sha256"

    public let deviceKeyService: String
    public let integrityKeyService: String

    public init(deviceKeyService: String, integrityKeyService: String) {
        self.deviceKeyService = deviceKeyService
        self.integrityKeyService = integrityKeyService
    }

    public init(servicePrefix: String) {
        self.init(deviceKeyService: servicePrefix + ".device-key", integrityKeyService: servicePrefix + ".integrity-key")
    }
}

public struct DeviceKeyBlobs: Equatable, Sendable {
    public let mlkem: Data
    public let p256: Data

    public init(mlkem: Data, p256: Data) {
        self.mlkem = mlkem
        self.p256 = p256
    }
}

public enum VaultSecretItem: CaseIterable, Sendable {
    case deviceMLKEM
    case deviceP256
}

/// The vault's secret items: the two device key blobs and the 32-byte integrity key.
public struct VaultSecrets: Sendable {
    public static let integrityKeyByteCount = 32

    public let store: any SecretItemStore
    public let names: SecretItemNames

    public init(store: any SecretItemStore, names: SecretItemNames) {
        self.store = store
        self.names = names
    }

    private var items: [(service: String, account: String)] {
        [
            (names.deviceKeyService, SecretItemNames.mlkemAccount),
            (names.deviceKeyService, SecretItemNames.p256Account),
            (names.integrityKeyService, SecretItemNames.integrityAccount),
        ]
    }

    /// Writes new items for a new vault, replacing any left by a vault whose store no longer exists.
    public func create(deviceKey: DeviceKeyBlobs) throws -> SymmetricKey {
        try removeAll()
        let integrityKey = SymmetricKey(size: .bits256)
        do {
            try store.add(service: names.deviceKeyService, account: SecretItemNames.mlkemAccount, data: deviceKey.mlkem)
            try store.add(service: names.deviceKeyService, account: SecretItemNames.p256Account, data: deviceKey.p256)
            try addIntegrityKey(integrityKey)
        } catch {
            try? removeAll()
            throw error
        }
        return integrityKey
    }

    public func integrityKey() throws -> SymmetricKey {
        guard let key = try optionalIntegrityKey() else {
            throw SecretItemError.notFound(service: names.integrityKeyService, account: SecretItemNames.integrityAccount)
        }
        return key
    }

    func addIntegrityKey(_ key: SymmetricKey) throws {
        try store.addIntegrityKey(key, service: names.integrityKeyService)
    }

    /// Replaces a legacy item only after the caller has validated the key against the active vault.
    public func upgradeIntegrityKey(matching key: SymmetricKey) throws {
        try store.upgradeIntegrityKey(matching: key, service: names.integrityKeyService)
    }

    func deleteIntegrityKey() throws {
        try store.delete(service: names.integrityKeyService, account: SecretItemNames.integrityAccount)
    }

    public func deviceKeyBlobs() throws -> DeviceKeyBlobs {
        DeviceKeyBlobs(
            mlkem: try require(service: names.deviceKeyService, account: SecretItemNames.mlkemAccount),
            p256: try require(service: names.deviceKeyService, account: SecretItemNames.p256Account)
        )
    }

    /// True when any of the vault's items exists, also one left by a vault whose store is gone.
    public func hasAnyItem() throws -> Bool {
        for item in items where try store.contains(service: item.service, account: item.account) {
            return true
        }
        return false
    }

    public func removeAll() throws {
        for item in items { try store.delete(service: item.service, account: item.account) }
    }

    private func address(_ item: VaultSecretItem) -> (service: String, account: String) {
        switch item {
        case .deviceMLKEM: (names.deviceKeyService, SecretItemNames.mlkemAccount)
        case .deviceP256: (names.deviceKeyService, SecretItemNames.p256Account)
        }
    }

    /// One item, or nil when it does not exist.
    public func read(_ item: VaultSecretItem) throws -> Data? {
        let (service, account) = address(item)
        return try store.read(service: service, account: account)
    }

    /// Adds one item. Fails when it exists; never replaces one.
    public func add(_ item: VaultSecretItem, data: Data) throws {
        let (service, account) = address(item)
        try store.add(service: service, account: account, data: data)
    }

    public func delete(_ item: VaultSecretItem) throws {
        let (service, account) = address(item)
        try store.delete(service: service, account: account)
    }

    /// The integrity key, or nil when the item does not exist.
    public func optionalIntegrityKey() throws -> SymmetricKey? {
        try store.readIntegrityKey(service: names.integrityKeyService)
    }

    private func require(service: String, account: String) throws -> Data {
        guard let data = try store.read(service: service, account: account) else {
            throw SecretItemError.notFound(service: service, account: account)
        }
        return data
    }
}

#if DEBUG
/// Software test vaults use plain key bytes in memory or in a temporary folder.
public protocol TestSecretItemStore: SecretItemStore {}

extension TestSecretItemStore {
    public func contains(service: String, account: String) throws -> Bool {
        try read(service: service, account: account) != nil
    }

    public func readIntegrityKey(service: String) throws -> SymmetricKey? {
        let account = SecretItemNames.integrityAccount
        guard var data = try read(service: service, account: account) else { return nil }
        defer { data.zeroAndClear() }
        guard data.count == VaultSecrets.integrityKeyByteCount else {
            throw SecretItemError.malformed(service: service, account: account)
        }
        return SymmetricKey(data: data)
    }

    public func upgradeIntegrityKey(matching key: SymmetricKey, service: String) throws {}

    public func addIntegrityKey(_ key: SymmetricKey, service: String) throws {
        try key.withUnsafeBytes { try add(service: service, account: SecretItemNames.integrityAccount, data: Data($0)) }
    }
}

/// The folder of a test vault's secret items: beside the software device key file named by `SHISA_TEST_DEVICE_KEY`,
/// one subfolder for each epoch, in place of the keychain group of that epoch.
public enum TestSecretItems {
    public static func directory(forDeviceKeyFile keyFile: URL, epoch: Int = SecurityEpochs.running.current) -> URL {
        keyFile.deletingLastPathComponent()
            .appending(path: keyFile.lastPathComponent + ".items", directoryHint: .isDirectory)
            .appending(path: "e\(epoch)", directoryHint: .isDirectory)
    }
}

/// Items in memory, for tests. Never touches the keychain.
public final class InMemorySecretStore: TestSecretItemStore {
    private let items = Mutex<[String: Data]>([:])

    public init() {}

    private static func key(_ service: String, _ account: String) -> String { service + "\u{0}" + account }

    public func read(service: String, account: String) throws -> Data? {
        items.withLock { $0[Self.key(service, account)] }
    }

    public func add(service: String, account: String, data: Data) throws {
        try items.withLock { items in
            guard items[Self.key(service, account)] == nil else { throw SecretItemError.duplicate(service: service, account: account) }
            items[Self.key(service, account)] = data
        }
    }

    public func delete(service: String, account: String) throws {
        _ = items.withLock { $0.removeValue(forKey: Self.key(service, account)) }
    }

    public var count: Int { items.withLock { $0.count } }
}

/// Items as files in one folder, for the debug test mode of the CLI and the daemon, which run as separate processes
/// without a keychain group. Never touches the keychain.
public struct FileSecretStore: TestSecretItemStore {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    private func url(_ service: String, _ account: String) -> URL {
        directory.appending(path: "\(service).\(account)")
    }

    public func read(service: String, account: String) throws -> Data? {
        do {
            return try FileIO.readFile(url(service, account), limit: 1 << 16)
        } catch FileIOError.posix(_, _, ENOENT) {
            return nil
        }
    }

    public func add(service: String, account: String, data: Data) throws {
        try FileIO.ensureDirectory(directory)
        do {
            try data.withUnsafeBytes { try FileIO.writeNew(bytes: $0, to: url(service, account)) }
        } catch FileIOError.posix(_, _, EEXIST) {
            throw SecretItemError.duplicate(service: service, account: account)
        }
    }

    public func delete(service: String, account: String) throws {
        let path = url(service, account).path(percentEncoded: false)
        guard unlink(path) == 0 || errno == ENOENT else {
            throw FileIOError.posix(operation: "unlink", path: path, errno: errno)
        }
    }
}
#endif
