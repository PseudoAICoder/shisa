import CryptoKit
import Foundation
import Security

/// The device recipient's private keys (spec 4.5): an ML-KEM-1024 key and a P-256 key-agreement key. Software keys in
/// tests, Secure Enclave keys in the daemon.
public protocol HybridDeviceSecret {
    var publicKeys: DevicePublicKeys { get }
    func decapsulate(_ encapsulated: Data) throws -> SymmetricKey
    func sharedSecretFromKeyAgreement(with publicKeyShare: P256.KeyAgreement.PublicKey) throws -> SharedSecret
}

public enum RecipientType {
    public static let device = "device"
    public static let deviceAlgorithm = "ML-KEM-1024+P-256"
    public static let recoveryMLKEMX25519 = "recovery-mlkem1024-x25519"
}

public enum DeviceKeyProvider: String, CaseIterable, Sendable {
    case secureEnclave = "secure-enclave"
    case software

    var tag: String { "\(RecipientType.device)/\(RecipientType.deviceAlgorithm)/\(rawValue)" }

    static func from(tag: String) -> Self? {
        return allCases.first { $0.tag == tag }
    }
}

public struct DevicePublicKeys: Equatable, Sendable {
    public let mlkem: MLKEM1024.PublicKey
    public let p256: P256.KeyAgreement.PublicKey
    public let provider: DeviceKeyProvider

    public init(mlkem: MLKEM1024.PublicKey, p256: P256.KeyAgreement.PublicKey, provider: DeviceKeyProvider = .software) {
        self.provider = provider
        self.mlkem = mlkem
        self.p256 = p256
    }

    public static func == (lhs: DevicePublicKeys, rhs: DevicePublicKeys) -> Bool {
        lhs.provider == rhs.provider && lhs.mlkem.rawRepresentation == rhs.mlkem.rawRepresentation
            && lhs.p256.x963Representation == rhs.p256.x963Representation
    }

    var hybridRecipient: HybridRecipient {
        HybridRecipient(type: provider.tag, mlkemPublic: mlkem.rawRepresentation,
                        ecPublic: p256.x963Representation)
    }
}

public struct RecoveryPublicKeys: Equatable, Sendable {
    public let mlkem: MLKEM1024.PublicKey
    public let x25519: Curve25519.KeyAgreement.PublicKey

    public init(mlkem: MLKEM1024.PublicKey, x25519: Curve25519.KeyAgreement.PublicKey) {
        self.mlkem = mlkem
        self.x25519 = x25519
    }

    public static func == (lhs: RecoveryPublicKeys, rhs: RecoveryPublicKeys) -> Bool {
        lhs.mlkem.rawRepresentation == rhs.mlkem.rawRepresentation && lhs.x25519.rawRepresentation == rhs.x25519.rawRepresentation
    }

    var hybridRecipient: HybridRecipient {
        HybridRecipient(type: RecipientType.recoveryMLKEMX25519, mlkemPublic: mlkem.rawRepresentation,
                        ecPublic: x25519.rawRepresentation)
    }
}

public struct RecipientPublicKeys: Equatable, Sendable {
    public let device: DevicePublicKeys
    public let recovery: RecoveryPublicKeys

    public init(device: DevicePublicKeys, recovery: RecoveryPublicKeys) {
        self.device = device
        self.recovery = recovery
    }
}

struct HybridRecipient {
    let type: String
    let mlkemPublic: Data
    let ecPublic: Data
}

/// One entry of a store document's `recipients` list. Fields other than `type`, `kem`, `epk` and `wrapped` are kept
/// as-is.
public struct StoreRecipient: Codable, Equatable, Sendable {
    public var type: String
    public var kem: Data?
    public var epk: Data?
    public var wrapped: Data?
    public var otherFields: [String: JSONValue]

    public init(type: String, kem: Data?, epk: Data?, wrapped: Data?, otherFields: [String: JSONValue] = [:]) {
        self.type = type
        self.kem = kem
        self.epk = epk
        self.wrapped = wrapped
        self.otherFields = otherFields
    }

    private static let knownKeys: Set<String> = ["type", "kem", "epk", "wrapped"]

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: AnyCodingKey.self)
        type = try container.decode(String.self, forKey: AnyCodingKey("type"))
        kem = try container.decodeIfPresent(Data.self, forKey: AnyCodingKey("kem"))
        epk = try container.decodeIfPresent(Data.self, forKey: AnyCodingKey("epk"))
        wrapped = try container.decodeIfPresent(Data.self, forKey: AnyCodingKey("wrapped"))
        var others: [String: JSONValue] = [:]
        for key in container.allKeys where !Self.knownKeys.contains(key.stringValue) {
            others[key.stringValue] = try container.decode(JSONValue.self, forKey: key)
        }
        otherFields = others
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: AnyCodingKey.self)
        for (key, value) in otherFields where !Self.knownKeys.contains(key) {
            try container.encode(value, forKey: AnyCodingKey(key))
        }
        try container.encode(type, forKey: AnyCodingKey("type"))
        try container.encodeIfPresent(kem, forKey: AnyCodingKey("kem"))
        try container.encodeIfPresent(epk, forKey: AnyCodingKey("epk"))
        try container.encodeIfPresent(wrapped, forKey: AnyCodingKey("wrapped"))
    }

    var deviceTag: String? {
        guard type == RecipientType.device, otherFields["algorithm"] == .string(RecipientType.deviceAlgorithm),
              case .string(let name) = otherFields["provider"] else { return nil }
        return DeviceKeyProvider(rawValue: name)?.tag
    }

    var isComplete: Bool { kem != nil && epk != nil && wrapped != nil }
}

/// The JSON document in the `ciphertext` column of a `files` row (spec 4.5).
public struct StoreDocument: Codable, Equatable, Sendable {
    public static let currentVersion = 2

    public var v: Int
    public var id: String
    public var recipients: [StoreRecipient]
    public var sealed: Data

    public init(v: Int = StoreDocument.currentVersion, id: String, recipients: [StoreRecipient], sealed: Data) {
        self.v = v
        self.id = id
        self.recipients = recipients
        self.sealed = sealed
    }

    public static func decode(_ data: Data) throws -> StoreDocument {
        do {
            return try ShisaJSON.decoder().decode(StoreDocument.self, from: data)
        } catch {
            throw StoreCryptoError.malformedDocument
        }
    }

    public func encoded() throws -> Data {
        try ShisaJSON.encoder().encode(self)
    }

    /// Plaintext length implied by the sealed box (combined = 12-byte nonce + ciphertext + 16-byte tag).
    public var plaintextSize: Int? {
        let overhead = 12 + 16
        return sealed.count >= overhead ? sealed.count - overhead : nil
    }
}

public enum StoreCryptoError: Error, Equatable, Sendable {
    case malformedDocument
    case unsupportedVersion(Int)
    case idMismatch
    case invalidID
    case missingRecipient(String)
    case unwrapFailed
    case decryptionFailed
    case encryptionFailed
}

public enum StoreCrypto {
    static let mlkemCiphertextSize = 1568

    static func fileAAD(id: String) -> Data {
        Data("shisa/v2/file/\(id)".utf8)
    }

    static func wrapLabel(type: String, id: String) -> Data {
        Data("shisa/v2/wrap/\(type)/\(id)".utf8)
    }

    /// Encrypts `plaintext` for both recipients under a fresh file key. Needs only public keys.
    public static func seal(
        _ plaintext: some DataProtocol,
        id: String,
        to recipients: RecipientPublicKeys
    ) throws -> StoreDocument {
        guard VaultID.isValid(id) else { throw StoreCryptoError.invalidID }
        let fileKey = try newKey()
        defer { fileKey.wipe() }
        let sealed = try fileKey.withUnsafeBytes {
            try sealLocked(plaintext, using: SymmetricKey(data: $0), authenticating: fileAAD(id: id))
        }
        return StoreDocument(
            id: id,
            recipients: [
                try wrapForDevice(fileKey, id: id, recipient: recipients.device),
                try wrapForRecovery(fileKey, id: id, recipient: recipients.recovery),
            ],
            sealed: sealed
        )
    }

    static func combined(_ box: AES.GCM.SealedBox) throws -> Data {
        guard let combined = box.combined else { throw StoreCryptoError.encryptionFailed }
        return combined
    }

    static func wrapForDevice(_ fileKey: SecureBytes, id: String, recipient: DevicePublicKeys) throws -> StoreRecipient {
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let ecdhSecret = try ephemeral.sharedSecretFromKeyAgreement(with: recipient.p256)
        var entry = try wrap(fileKey, id: id, recipient: recipient.hybridRecipient, mlkem: recipient.mlkem,
                             epk: ephemeral.publicKey.x963Representation, ecdhSecret: ecdhSecret)
        entry.type = RecipientType.device
        entry.otherFields["algorithm"] = .string(RecipientType.deviceAlgorithm)
        entry.otherFields["provider"] = .string(recipient.provider.rawValue)
        return entry
    }

    static func wrapForRecovery(_ fileKey: SecureBytes, id: String, recipient: RecoveryPublicKeys) throws -> StoreRecipient {
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let ecdhSecret = try ephemeral.sharedSecretFromKeyAgreement(with: recipient.x25519)
        return try wrap(fileKey, id: id, recipient: recipient.hybridRecipient, mlkem: recipient.mlkem,
                        epk: ephemeral.publicKey.rawRepresentation, ecdhSecret: ecdhSecret)
    }

    static func wrap(
        _ fileKey: SecureBytes,
        id: String,
        recipient: HybridRecipient,
        mlkem: MLKEM1024.PublicKey,
        epk: Data,
        ecdhSecret: SharedSecret
    ) throws -> StoreRecipient {
        let encapsulation = try mlkem.encapsulate()
        let label = wrapLabel(type: recipient.type, id: id)
        let key = try wrappingKey(material: SecureBytes(count: 64), mlkemSecret: encapsulation.sharedSecret, ecdhSecret: ecdhSecret,
                              kem: encapsulation.encapsulated, epk: epk, recipient: recipient, label: label)
        let wrapped = try fileKey.withUnsafeBytes { bytes in
            try sealLocked(bytes, using: key, authenticating: label)
        }
        return StoreRecipient(type: recipient.type, kem: encapsulation.encapsulated, epk: epk, wrapped: wrapped)
    }

    static func wrappingKey(
        material: SecureBytes,
        mlkemSecret: SymmetricKey,
        ecdhSecret: SharedSecret,
        kem: Data,
        epk: Data,
        recipient: HybridRecipient,
        label: Data
    ) throws -> SymmetricKey {
        defer { material.wipe() }
        return try material.withUnsafeMutableBytes { buffer in
            try mlkemSecret.withUnsafeBytes { first in
                try ecdhSecret.withUnsafeBytes { second in
                    guard first.count == 32, second.count == 32 else { throw StoreCryptoError.unwrapFailed }
                    buffer.copyMemory(from: first)
                    UnsafeMutableRawBufferPointer(rebasing: buffer[32...]).copyMemory(from: second)
                }
            }
            return HKDF<SHA384>.deriveKey(
                inputKeyMaterial: SymmetricKey(data: UnsafeRawBufferPointer(buffer)),
                salt: kem + epk + recipient.mlkemPublic + recipient.ecPublic,
                info: label,
                outputByteCount: 32
            )
        }
    }

    static func unwrap(
        _ candidate: WrappedCandidate,
        output: SecureBytes,
        material: SecureBytes,
        mlkemSecret: SymmetricKey,
        ecdhSecret: SharedSecret,
        recipient: HybridRecipient,
        id: String
    ) throws -> SecureBytes {
        let label = wrapLabel(type: recipient.type, id: id)
        let key = try wrappingKey(material: material, mlkemSecret: mlkemSecret, ecdhSecret: ecdhSecret, kem: candidate.kem, epk: candidate.epk,
                              recipient: recipient, label: label)
        do {
            try openLocked(candidate.wrapped, using: key, authenticating: label, into: output)
            return output
        } catch StoreCryptoError.decryptionFailed {
            throw StoreCryptoError.unwrapFailed
        }
    }

    static func checkHeader(_ document: StoreDocument, expectedID: String) throws {
        guard document.v == StoreDocument.currentVersion else { throw StoreCryptoError.unsupportedVersion(document.v) }
        guard VaultID.isValid(expectedID), document.id == expectedID else { throw StoreCryptoError.idMismatch }
    }

    struct WrappedCandidate {
        let kem: Data
        let epk: Data
        let wrapped: Data
    }

    static func candidates(_ document: StoreDocument, type: String, matching matches: (StoreRecipient) -> Bool) throws -> [WrappedCandidate] {
        let found = document.recipients.compactMap { recipient -> WrappedCandidate? in
            guard matches(recipient), let kem = recipient.kem, let epk = recipient.epk, let wrapped = recipient.wrapped
            else { return nil }
            return WrappedCandidate(kem: kem, epk: epk, wrapped: wrapped)
        }
        guard !found.isEmpty else { throw StoreCryptoError.missingRecipient(type) }
        return found
    }

    /// Unwraps the file key through the device keys. With Secure Enclave keys the decapsulation and the key agreement
    /// are the operations that need the user's approval.
    public static func unwrapFileKey(
        _ document: StoreDocument,
        expectedID: String,
        device: some HybridDeviceSecret
    ) throws -> SecureBytes {
        try checkHeader(document, expectedID: expectedID)
        let recipient = device.publicKeys.hybridRecipient
        let wraps = try candidates(document, type: RecipientType.device) { $0.deviceTag == recipient.type }
        for candidate in wraps {
            try Task.checkCancellation()
            guard candidate.wrapped.count == 60, candidate.kem.count == mlkemCiphertextSize,
                  let epk = try? P256.KeyAgreement.PublicKey(x963Representation: candidate.epk)
            else { continue }
            let output = try SecureBytes(count: 32)
            let material = try SecureBytes(count: 64)
            let mlkemSecret = try device.decapsulate(candidate.kem)
            let ecdhSecret = try device.sharedSecretFromKeyAgreement(with: epk)
            do {
                return try unwrap(candidate, output: output, material: material, mlkemSecret: mlkemSecret,
                                  ecdhSecret: ecdhSecret, recipient: recipient, id: expectedID)
            } catch StoreCryptoError.unwrapFailed { continue }
        }
        throw StoreCryptoError.unwrapFailed
    }

    /// Unwraps the file key through the recovery key.
    public static func unwrapFileKey(
        _ document: StoreDocument,
        expectedID: String,
        recovery: RecoveryKey
    ) throws -> SecureBytes {
        try checkHeader(document, expectedID: expectedID)
        let recipient = recovery.publicKeys.hybridRecipient
        let wraps = try candidates(document, type: recipient.type) { $0.type == recipient.type }
        return try unwrapRecoveryKey(wraps, id: expectedID, recovery: recovery)
    }

    static func unwrapRecoveryKey(_ wraps: [WrappedCandidate], id expectedID: String, recovery: RecoveryKey) throws -> SecureBytes {
        let recipient = recovery.publicKeys.hybridRecipient
        for candidate in wraps {
            try Task.checkCancellation()
            guard candidate.wrapped.count == 60, candidate.kem.count == mlkemCiphertextSize,
                  let epk = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: candidate.epk)
            else { continue }
            let output = try SecureBytes(count: 32)
            let material = try SecureBytes(count: 64)
            guard let mlkemSecret = try? recovery.mlkem.decapsulate(candidate.kem),
                  let ecdhSecret = try? recovery.x25519.sharedSecretFromKeyAgreement(with: epk)
            else { continue }
            do {
                return try unwrap(candidate, output: output, material: material, mlkemSecret: mlkemSecret,
                                  ecdhSecret: ecdhSecret, recipient: recipient, id: expectedID)
            } catch StoreCryptoError.unwrapFailed { continue }
        }
        throw StoreCryptoError.unwrapFailed
    }

    static func newKey() throws -> SecureBytes {
        let key = try SecureBytes(count: 32)
        try key.withUnsafeMutableBytes { bytes in
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, bytes.baseAddress!) == errSecSuccess
            else { throw StoreCryptoError.encryptionFailed }
        }
        return key
    }

    package static func sealLocked(_ plaintext: some DataProtocol, using key: SymmetricKey, authenticating aad: Data) throws -> Data {
        let scratch = try SecureBytes(count: plaintext.count)
        defer { scratch.wipe() }
        let nonce = AES.GCM.Nonce()
        var tag = Data(count: 16)
        return try scratch.withUnsafeMutableBytes { buffer in
            guard plaintext.copyBytes(to: buffer) == buffer.count else { throw StoreCryptoError.encryptionFailed }
            try tag.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
                var message = unsafe MutableRawSpan(_unsafeBytes: buffer)
                var output = unsafe OutputRawSpan(buffer: destination, initializedCount: 0)
                try AES.GCM.seal(inPlace: &message, using: key, nonce: nonce,
                                 authenticating: aad.bytes, tag: &output)
            }
            return Data(nonce) + Data(buffer) + tag
        }
    }

    package static func openLocked(_ combined: Data, using key: SymmetricKey, authenticating aad: Data, into output: SecureBytes) throws {
        do {
            try Task.checkCancellation()
            guard combined.count == output.count + 28 else { throw StoreCryptoError.decryptionFailed }
            let nonce = try AES.GCM.Nonce(data: combined.prefix(12))
            let tag = combined.suffix(16)
            try output.withUnsafeMutableBytes { buffer in
                combined.dropFirst(12).dropLast(16).copyBytes(to: buffer)
                var message = unsafe MutableRawSpan(_unsafeBytes: buffer)
                try AES.GCM.open(inPlace: &message, using: key, nonce: nonce, authenticating: aad.bytes, tag: tag.bytes)
            }
            try Task.checkCancellation()
        } catch {
            output.wipe()
            if error is CancellationError { throw error }
            throw StoreCryptoError.decryptionFailed
        }
    }

    public static func open(_ document: StoreDocument, expectedID: String, fileKey: SecureBytes) throws -> SecureBytes {
        try decrypt(document, expectedID: expectedID) { fileKey }
    }

    static func decrypt(_ document: StoreDocument, expectedID: String, unwrap: () throws -> SecureBytes) throws -> SecureBytes {
        try checkHeader(document, expectedID: expectedID)
        try Task.checkCancellation()
        guard let size = document.plaintextSize else { throw StoreCryptoError.decryptionFailed }
        let output = try SecureBytes(count: size)
        let key = try unwrap()
        try key.withUnsafeBytes { bytes in
            try openLocked(document.sealed, using: SymmetricKey(data: bytes), authenticating: fileAAD(id: expectedID), into: output)
        }
        return output
    }

    public static func decrypt(_ document: StoreDocument, expectedID: String, device: some HybridDeviceSecret) throws -> SecureBytes {
        try decrypt(document, expectedID: expectedID) { try unwrapFileKey(document, expectedID: expectedID, device: device) }
    }

    public static func decrypt(_ document: StoreDocument, expectedID: String, recovery: RecoveryKey) throws -> SecureBytes {
        try decrypt(document, expectedID: expectedID) { try unwrapFileKey(document, expectedID: expectedID, recovery: recovery) }
    }
}
