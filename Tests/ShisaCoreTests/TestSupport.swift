import CryptoKit
import Foundation
import Synchronization
@testable import ShisaCore

final class TempHome {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "shisa-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    var paths: VaultPaths { VaultPaths(home: url) }
}

final class FakeClock: TimeSource {
    private let current: Mutex<Date>

    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        current = Mutex(start)
    }

    func now() -> Date { current.withLock { $0 } }

    func advance(by seconds: TimeInterval) {
        current.withLock { $0 = $0.addingTimeInterval(seconds) }
    }
}

struct TestKeys {
    let device: SoftwareDeviceKey
    let recovery: RecoveryKey

    init() throws {
        device = try SoftwareDeviceKey()
        recovery = try RecoveryKey.generate()
    }

    var publicKeys: RecipientPublicKeys {
        RecipientPublicKeys(device: device.publicKeys, recovery: recovery.publicKeys)
    }
}

final class IntegrityLog: Sendable {
    private let failures = Mutex<[IntegrityFailure]>([])

    var all: [IntegrityFailure] { failures.withLock { $0 } }

    func record(_ failure: IntegrityFailure) {
        failures.withLock { $0.append(failure) }
    }
}

struct TestVault {
    let paths: VaultPaths
    let keys: TestKeys
    let integrityKey: SymmetricKey
    let database: VaultDatabase
    let integrity: IntegrityLog

    init(paths: VaultPaths, keys: TestKeys? = nil, now: Date = Date()) throws {
        self.paths = paths
        let keys = try keys ?? TestKeys()
        self.keys = keys
        integrityKey = SymmetricKey(size: .bits256)
        let integrity = IntegrityLog()
        self.integrity = integrity
        database = try VaultDatabase.create(at: paths.databaseFile, integrityKey: integrityKey, recipients: keys.publicKeys,
                                            epoch: 1, now: now) { integrity.record($0) }
    }

    var store: VaultStore { VaultStore(paths: paths, database: database) }

    func reopen() throws -> VaultDatabase {
        let integrity = integrity
        return try VaultDatabase.open(at: paths.databaseFile, integrityKey: integrityKey) { integrity.record($0) }
    }

    func decryptBoth(fileID: String) throws -> (Data, Data) {
        let document = try database.document(fileID: fileID)
        let device = try contents(of: StoreCrypto.decrypt(document, expectedID: fileID, device: keys.device))
        let recovery = try contents(of: StoreCrypto.decrypt(document, expectedID: fileID, recovery: keys.recovery))
        return (device, recovery)
    }
}

func fakeContent(_ count: Int) -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    for i in bytes.indices { bytes[i] = UInt8(truncatingIfNeeded: i &* 31 &+ 7) | 1 }
    return Data(bytes)
}

func randomContent(_ count: Int) -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    arc4random_buf(&bytes, count)
    return Data(bytes)
}

func contents(of secure: SecureBytes) throws -> Data {
    try secure.withUnsafeBytes { Data($0) }
}

func writeFile(_ data: Data, at url: URL, mode: Int = 0o600) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path(percentEncoded: false))
}

func isSymlink(_ url: URL) -> Bool {
    (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path(percentEncoded: false))) != nil
}

func posixMode(_ url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
    return (attributes[.posixPermissions] as? Int ?? 0) & 0o777
}
