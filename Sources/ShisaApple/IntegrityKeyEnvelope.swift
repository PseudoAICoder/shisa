import CryptoKit
import Foundation
import Security
import ShisaCore

struct IntegrityKeyEnvelope {
    typealias PublicKey = P256.KeyAgreement.PublicKey
    private static let version = Data("shisa-integrity-p256-hkdf-sha256-aeskw-v1\0".utf8)
    private static let publicKeySize = 65
    private static let wrappedSize = VaultSecrets.integrityKeyByteCount + 8

    let group: String
    let service: String
    let generate: () throws -> (blob: Data, publicKey: PublicKey)
    let agree: (Data, PublicKey) throws -> SharedSecret

    static func secureEnclave(group: String, service: String) -> Self {
        Self(group: group, service: service, generate: {
            guard SecureEnclave.isAvailable else { throw DeviceKeyError.secureEnclaveUnavailable }
            guard let access = SecAccessControlCreateWithFlags(
                nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage], nil
            ) else { throw DeviceKeyError.accessControl("integrity key") }
            let key = try enclaveOperation { try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access) }
            return (key.dataRepresentation, key.publicKey)
        }, agree: { blob, peer in
            guard SecureEnclave.isAvailable else { throw DeviceKeyError.secureEnclaveUnavailable }
            return try enclaveOperation {
                let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: blob)
                return try key.sharedSecretFromKeyAgreement(with: peer)
            }
        })
    }

    private static func enclaveOperation<T>(_ operation: () throws -> T) throws -> T {
        do {
            return try operation()
        } catch {
            if DeviceKey.isLocked(error) { throw SecretItemError.lockedRetryAfterUnlock }
            throw DeviceKeyError.integrityKeyUnavailable
        }
    }

    private var malformed: SecretItemError {
        .malformed(service: service, account: SecretItemNames.integrityAccount)
    }

    private func wrappingKey(_ secret: SharedSecret, header: Data) -> SymmetricKey {
        let address = [group, service, SecretItemNames.integrityAccount].joined(separator: "\0")
        return secret.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: Data(SHA256.hash(data: header)), sharedInfo: Data(address.utf8), outputByteCount: 32
        )
    }

    func wrap(_ key: SymmetricKey) throws -> Data {
        guard key.bitCount == VaultSecrets.integrityKeyByteCount * 8 else { throw malformed }
        let (blob, recipient) = try generate()
        let sender = P256.KeyAgreement.PrivateKey()
        let secret = try sender.sharedSecretFromKeyAgreement(with: recipient)
        let header = Self.version + sender.publicKey.x963Representation + blob
        let wrapped = try AES.KeyWrap.wrap(key, using: wrappingKey(secret, header: header))
        let envelope = header + wrapped
        guard try unwrap(envelope) == key else { throw malformed }
        return envelope
    }

    private func unwrap(_ envelope: Data) throws -> SymmetricKey {
        guard envelope.starts(with: Self.version),
              envelope.count > Self.version.count + Self.publicKeySize + Self.wrappedSize else { throw malformed }
        let header = envelope.dropLast(Self.wrappedSize)
        let payload = header.dropFirst(Self.version.count)
        guard let peer = try? PublicKey(x963Representation: payload.prefix(Self.publicKeySize)) else { throw malformed }
        let secret = try agree(Data(payload.dropFirst(Self.publicKeySize)), peer)
        let key = wrappingKey(secret, header: header)
        guard let result = try? AES.KeyWrap.unwrap(envelope.suffix(Self.wrappedSize), using: key) else { throw malformed }
        return result
    }

    func load(_ item: inout Data) throws -> SymmetricKey {
        guard item.count == VaultSecrets.integrityKeyByteCount else { return try unwrap(item) }
        let legacy = try SecureBytes(consuming: &item)
        defer { legacy.wipe() }
        return try legacy.withUnsafeBytes { SymmetricKey(data: $0) }
    }

    func upgrade(_ item: inout Data, matching expected: SymmetricKey, replace: (Data) throws -> Void) throws {
        let legacy = item.count == VaultSecrets.integrityKeyByteCount
        guard try load(&item) == expected else { throw malformed }
        if legacy { try replace(wrap(expected)) }
    }
}
