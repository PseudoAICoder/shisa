import CryptoKit
import Foundation

/// Unwraps file keys after one approval. One session may serve several files: one authenticated
/// Secure Enclave context allows multiple key operations.
public protocol UnlockSession: Sendable {
    var accessSeconds: Int? { get }
    func unwrapFileKey(_ document: StoreDocument, expectedID: String) throws -> SecureBytes
}

extension UnlockSession {
    public var accessSeconds: Int? { nil }

    /// Unwraps the file key and decrypts the content into locked memory.
    public func decrypt(_ document: StoreDocument, expectedID: String) throws -> SecureBytes {
        try decrypt(document, expectedID: expectedID, checkAccess: {})
    }

    package func decrypt(_ document: StoreDocument, expectedID: String, checkAccess: () throws -> Void) throws -> SecureBytes {
        var unwrapped: SecureBytes?
        defer { unwrapped?.wipe() }
        return try StoreCrypto.decrypt(document, expectedID: expectedID) {
            try checkAccess()
            let key = try unwrapFileKey(document, expectedID: expectedID)
            unwrapped = key
            try checkAccess()
            try Task.checkCancellation()
            return key
        }
    }
}

public enum UnlockOutcome: Sendable {
    case approved(any UnlockSession)
    case refused(ApprovalResult)
}

/// Asks for approval of a request and, when approved, returns a session that can decrypt the request's files.
/// The daemon depends only on this protocol: debug builds can pair a test `Approver` with a software key; the
/// Secure Enclave unlocker's `LAContext` both shows the prompt and authorises the key operations.
/// Implementations must return soon after their task is cancelled; the gate cancels an unanswered prompt.
public protocol Unlocker: Sendable {
    var screenLocked: Bool { get }
    func unlock(_ request: ApprovalRequest) async -> UnlockOutcome
}

extension Unlocker {
    public var screenLocked: Bool { false }
}

#if DEBUG
public enum SoftwareDeviceKeyError: Error, Equatable, Sendable {
    case badLength
    case invalidKey
}

/// Software stand-ins for the two device keys, for tests and debug test mode. `rawRepresentation` is the 64-byte
/// ML-KEM-1024 seed followed by the 32-byte P-256 private key.
public struct SoftwareDeviceKey: HybridDeviceSecret, Sendable {
    static let mlkemSeedByteCount = 64
    static let p256ByteCount = 32

    public let mlkem: MLKEM1024.PrivateKey
    public let p256: P256.KeyAgreement.PrivateKey

    public init() throws {
        mlkem = try MLKEM1024.PrivateKey()
        p256 = P256.KeyAgreement.PrivateKey()
    }

    public init(rawRepresentation raw: Data) throws {
        guard raw.count == Self.mlkemSeedByteCount + Self.p256ByteCount else { throw SoftwareDeviceKeyError.badLength }
        do {
            mlkem = try MLKEM1024.PrivateKey(seedRepresentation: raw.prefix(Self.mlkemSeedByteCount), publicKey: nil)
            p256 = try P256.KeyAgreement.PrivateKey(rawRepresentation: raw.suffix(Self.p256ByteCount))
        } catch {
            throw SoftwareDeviceKeyError.invalidKey
        }
    }

    public var rawRepresentation: Data {
        mlkem.seedRepresentation + p256.rawRepresentation
    }

    public var publicKeys: DevicePublicKeys {
        DevicePublicKeys(mlkem: mlkem.publicKey, p256: p256.publicKey)
    }

    public func decapsulate(_ encapsulated: Data) throws -> SymmetricKey {
        try mlkem.decapsulate(encapsulated)
    }

    public func sharedSecretFromKeyAgreement(with publicKeyShare: P256.KeyAgreement.PublicKey) throws -> SharedSecret {
        try p256.sharedSecretFromKeyAgreement(with: publicKeyShare)
    }
}

/// An `UnlockSession` over software device keys that need no authentication of their own.
public struct SoftwareKeySession: UnlockSession {
    let key: SoftwareDeviceKey

    public let accessSeconds: Int?

    public init(key: SoftwareDeviceKey, accessSeconds: Int? = nil) {
        self.accessSeconds = accessSeconds
        self.key = key
    }

    public func unwrapFileKey(_ document: StoreDocument, expectedID: String) throws -> SecureBytes {
        try StoreCrypto.unwrapFileKey(document, expectedID: expectedID, device: key)
    }
}

/// Asks an `Approver` and, on approval, hands out a session over software device keys. For tests only:
/// the keys themselves are unprotected, so the approval is the only gate.
public struct ApproverUnlocker: Unlocker {
    let approver: any Approver
    let session: SoftwareKeySession

    public init(approver: any Approver, deviceKey: SoftwareDeviceKey, accessSeconds: Int? = nil) {
        self.approver = approver
        self.session = SoftwareKeySession(key: deviceKey, accessSeconds: accessSeconds)
    }

    public func unlock(_ request: ApprovalRequest) async -> UnlockOutcome {
        let result = await approver.approve(request)
        if Task.isCancelled { return .refused(.cancelled) }
        guard result == .approved else { return .refused(result) }
        return .approved(session)
    }
}

/// Software device keys for an epoch change in tests and the debug test mode. The blobs are the keys themselves (the
/// ML-KEM seed and the raw P-256 key); placeholder blobs from an older test vault stand for `fallback`.
public struct SoftwareEpochKeys: EpochKeyProvider {
    let fallback: SoftwareDeviceKey?
    let approve: @Sendable (String) async -> ApprovalResult

    public init(fallback: SoftwareDeviceKey? = nil, approve: @escaping @Sendable (String) async -> ApprovalResult) {
        self.fallback = fallback
        self.approve = approve
    }

    public static func key(of blobs: DeviceKeyBlobs) -> SoftwareDeviceKey? {
        try? SoftwareDeviceKey(rawRepresentation: blobs.mlkem + blobs.p256)
    }

    public static func blobs(of key: SoftwareDeviceKey) -> DeviceKeyBlobs {
        DeviceKeyBlobs(mlkem: key.mlkem.seedRepresentation, p256: key.p256.rawRepresentation)
    }

    func resolve(_ blobs: DeviceKeyBlobs) throws -> SoftwareDeviceKey {
        guard let key = Self.key(of: blobs) ?? fallback else { throw SoftwareDeviceKeyError.invalidKey }
        return key
    }

    public func publicKeys(of blobs: DeviceKeyBlobs) throws -> DevicePublicKeys {
        try resolve(blobs).publicKeys
    }

    public func makeDeviceKey() throws -> EpochDeviceKey {
        let key = try SoftwareDeviceKey()
        return EpochDeviceKey(blobs: Self.blobs(of: key), publicKeys: key.publicKeys)
    }

    public func unlock(old: DeviceKeyBlobs, new: DeviceKeyBlobs, reason: String) async -> EpochUnlockResult {
        let result = await approve(reason)
        guard result == .approved else { return .refused("\(result)") }
        do {
            return .approved(UnlockedEpochKeys(old: try resolve(old), new: try resolve(new)))
        } catch {
            return .refused("\(error)")
        }
    }
}
#endif
