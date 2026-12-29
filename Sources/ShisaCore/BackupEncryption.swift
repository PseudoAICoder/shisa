import CommonCrypto
import CryptoKit
import Foundation

public enum BackupEncryptionError: LocalizedError, Equatable {
    case emptyPassphrase
    case invalidFormat
    case keyDerivationFailed
    case authenticationFailed

    public var errorDescription: String? {
        switch self {
        case .emptyPassphrase: "Enter a backup passphrase."
        case .invalidFormat: "The encrypted backup is incomplete or uses an unsupported format."
        case .keyDerivationFailed: "Shisa could not derive the backup key."
        case .authenticationFailed: "The backup passphrase is incorrect or the backup is damaged."
        }
    }
}

/// A public backup key and its passphrase-protected private seed. Safe to store for unattended backups.
public struct BackupEncryption: Codable, Sendable, Equatable {
    private typealias KeyPair = XWingMLKEM768X25519
    private static let suite = HPKE.Ciphersuite.XWingMLKEM768X25519_SHA256_AES_GCM_256
    private static let magic = Data("SHISABACKUP".utf8)
    private static let rounds: UInt32 = 600_000
    private static let prefix = magic + Data([1, 1]) + withUnsafeBytes(of: rounds.bigEndian) { Data($0) }
    private static let saltSize = 16
    private static let publicKeySize = 1216
    private static let protectedSeedSize = 12 + 32 + 16
    private static let encapsulationSize = 1120
    private static let wrappedKeySize = 32 + 16

    private let parameters: Data
    private let publicKey: Data
    private let protectedSeed: Data

    public static func create(passphrase: String) throws -> Self {
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let parameters = prefix + salt
        let key = try deriveKey(passphrase: passphrase, parameters: parameters)
        let pair = try KeyPair.PrivateKey.generate()
        let publicKey = pair.publicKey.rawRepresentation
        var seed = pair.seedRepresentation
        defer { seed.zeroAndClear() }
        let box = try AES.GCM.seal(seed, using: key, authenticating: parameters + publicKey)
        return try Self(parameters: parameters, publicKey: publicKey, protectedSeed: StoreCrypto.combined(box))
    }

    public func seal(_ snapshot: Data) throws -> Data {
        guard parameters.count == Self.prefix.count + Self.saltSize, parameters.starts(with: Self.prefix),
              publicKey.count == Self.publicKeySize, protectedSeed.count == Self.protectedSeedSize
        else { throw BackupEncryptionError.invalidFormat }
        let recipient = try KeyPair.PublicKey(rawRepresentation: publicKey)
        var header = parameters + publicKey + protectedSeed
        var sender = try HPKE.Sender(recipientKey: recipient, ciphersuite: Self.suite, info: header)
        let key = SymmetricKey(size: .bits256)
        var bytes = key.withUnsafeBytes { Data($0) }
        defer { bytes.zeroAndClear() }
        header.append(sender.encapsulatedKey)
        header.append(try sender.seal(bytes))
        let sealed = try AES.GCM.seal(snapshot, using: key, authenticating: header)
        return try header + StoreCrypto.combined(sealed)
    }

    public static func isArchive(_ data: Data) -> Bool {
        data.starts(with: magic)
    }

    public static func open(_ archive: Data, passphrase: String) throws -> Data {
        let parameterSize = prefix.count + saltSize
        let headerSize = parameterSize + publicKeySize + protectedSeedSize + encapsulationSize + wrappedKeySize
        guard archive.starts(with: prefix), archive.count >= headerSize + 12 + 16
        else { throw BackupEncryptionError.invalidFormat }
        var remaining = archive[...]
        func take(_ count: Int) -> Data {
            defer { remaining = remaining.dropFirst(count) }
            return Data(remaining.prefix(count))
        }
        let parameters = take(parameterSize)
        let publicKey = take(publicKeySize)
        let protectedSeed = take(protectedSeedSize)
        let encapsulation = take(encapsulationSize)
        let wrappedKey = take(wrappedKeySize)
        let key = try deriveKey(passphrase: passphrase, parameters: parameters)
        do {
            let box = try AES.GCM.SealedBox(combined: protectedSeed)
            var seed = try AES.GCM.open(box, using: key, authenticating: parameters + publicKey)
            defer { seed.zeroAndClear() }
            let pair = try KeyPair.PrivateKey(seedRepresentation: seed, publicKey: nil)
            guard pair.publicKey.rawRepresentation == publicKey else { throw BackupEncryptionError.invalidFormat }
            var recipient = try HPKE.Recipient(
                privateKey: pair, ciphersuite: suite, info: parameters + publicKey + protectedSeed,
                encapsulatedKey: encapsulation
            )
            var bytes = try recipient.open(wrappedKey)
            defer { bytes.zeroAndClear() }
            return try AES.GCM.open(
                AES.GCM.SealedBox(combined: remaining), using: SymmetricKey(data: bytes),
                authenticating: archive.prefix(headerSize)
            )
        } catch {
            throw BackupEncryptionError.authenticationFailed
        }
    }

    private static func deriveKey(passphrase: String, parameters: Data) throws -> SymmetricKey {
        guard !passphrase.isEmpty else { throw BackupEncryptionError.emptyPassphrase }
        var password = Data(passphrase.precomposedStringWithCanonicalMapping.utf8)
        defer { password.zeroAndClear() }
        var output = Data(count: 32)
        defer { output.zeroAndClear() }
        let status = password.withUnsafeBytes { input in
            parameters.suffix(saltSize).withUnsafeBytes { salt in
                output.withUnsafeMutableBytes { result in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2), input.bindMemory(to: Int8.self).baseAddress, input.count,
                        salt.bindMemory(to: UInt8.self).baseAddress, salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds,
                        result.bindMemory(to: UInt8.self).baseAddress, result.count
                    )
                }
            }
        }
        guard status == kCCSuccess else { throw BackupEncryptionError.keyDerivationFailed }
        return SymmetricKey(data: output)
    }
}
