import CryptoKit
import Foundation

public enum BackupEncryptionError: LocalizedError, Equatable {
    case invalidFormat, authenticationFailed

    public var errorDescription: String? {
        switch self {
        case .invalidFormat: "The encrypted backup is incomplete or uses an unsupported format."
        case .authenticationFailed: "The recovery key does not match this backup or the backup is damaged."
        }
    }
}

public enum BackupEncryption {
    private static let magic = Data("SHISABACKUP".utf8)
    private static let prefix = magic + Data([2])
    private static let context = "backup/v2"

    public static func isArchive(_ data: Data) -> Bool {
        data.starts(with: magic)
    }

    public static func seal(_ snapshot: Data, recipient: RecoveryPublicKeys) throws -> Data {
        let key = try StoreCrypto.newKey()
        defer { key.wipe() }
        let wrap = try StoreCrypto.wrapForRecovery(key, id: context, recipient: recipient)
        guard let kem = wrap.kem, kem.count == StoreCrypto.mlkemCiphertextSize,
              let ephemeral = wrap.epk, ephemeral.count == 32,
              let wrapped = wrap.wrapped, wrapped.count == 60 else { throw StoreCryptoError.encryptionFailed }
        let header = prefix + kem + ephemeral + wrapped
        return try key.withUnsafeBytes {
            try header + StoreCrypto.combined(AES.GCM.seal(snapshot, using: SymmetricKey(data: $0), authenticating: header))
        }
    }

    public static func open(_ archive: Data, recovery: RecoveryKey) throws -> Data {
        let headerSize = prefix.count + StoreCrypto.mlkemCiphertextSize + 32 + 60
        guard archive.starts(with: prefix), archive.count >= headerSize + 28 else { throw BackupEncryptionError.invalidFormat }
        var body = archive.dropFirst(prefix.count)
        func take(_ count: Int) -> Data {
            defer { body = body.dropFirst(count) }
            return Data(body.prefix(count))
        }
        let wrap = StoreCrypto.WrappedCandidate(kem: take(StoreCrypto.mlkemCiphertextSize), epk: take(32), wrapped: take(60))
        do {
            let key = try StoreCrypto.unwrapRecoveryKey([wrap], id: context, recovery: recovery)
            defer { key.wipe() }
            return try key.withUnsafeBytes {
                try AES.GCM.open(AES.GCM.SealedBox(combined: body), using: SymmetricKey(data: $0),
                                 authenticating: archive.prefix(headerSize))
            }
        } catch let error as SecureBytesError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw BackupEncryptionError.authenticationFailed
        }
    }
}
