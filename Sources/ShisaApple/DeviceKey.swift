import CryptoKit
import Foundation
import LocalAuthentication
import Security
import ShisaCore

public enum DeviceKeyError: Error, Equatable, Sendable, CustomStringConvertible {
    case integrityKeyUnavailable
    case secureEnclaveUnavailable
    case accessControl(String)
    case creationFailed(String)
    case unreadableBlob(String)
    case publicKeyMismatch

    public var description: String {
        switch self {
        case .integrityKeyUnavailable: "the Secure Enclave could not process the integrity key. Unlock the Mac and try again."
        case .secureEnclaveUnavailable: "this Mac has no Secure Enclave"
        case .accessControl(let message): "cannot build the key's access control: \(message)"
        case .creationFailed(let message): "the Secure Enclave did not create the keys (is the screen locked?): \(message)"
        case .unreadableBlob(let message): "the device key blobs cannot be used on this Mac: \(message)"
        case .publicKeyMismatch: "the device key blobs do not match the device public keys in the vault"
        }
    }
}

/// The vault's device keys (spec 4.5): an ML-KEM-1024 key and a P-256 key-agreement key inside this Mac's Secure
/// Enclave, each usable only with user presence (Touch ID, a paired Apple Watch or the login password) while the Mac is
/// unlocked. The blobs are the keys' `dataRepresentation`, which only this Secure Enclave can use; they go in the
/// keychain (install spec 7.1) and the public keys in the vault's `keys` table.
public struct DeviceKey: Sendable {
    public let mlkemBlob: Data
    public let p256Blob: Data
    public let publicKeys: DevicePublicKeys

    static func isLocked(_ error: any Error) -> Bool {
        var current: (any Error)? = error
        var visited = Set<ObjectIdentifier>()
        while let error = current {
            if case CryptoKitError.underlyingCoreCryptoError(let code) = error, code == errSecInteractionNotAllowed { return true }
            let native = error as NSError
            guard visited.insert(ObjectIdentifier(native)).inserted else { return false }
            if native.domain == NSOSStatusErrorDomain && native.code == Int(errSecInteractionNotAllowed) { return true }
            current = native.userInfo[NSUnderlyingErrorKey] as? any Error
        }
        return false
    }

    /// Creates both keys. Shows no prompt. Fails while the screen is locked.
    public static func create() throws -> DeviceKey {
        guard SecureEnclave.isAvailable else { throw DeviceKeyError.secureEnclaveUnavailable }
        do {
            let mlkem = try SecureEnclave.MLKEM1024.PrivateKey(accessControl: accessControl())
            let p256 = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: accessControl())
            return DeviceKey(
                mlkemBlob: mlkem.dataRepresentation,
                p256Blob: p256.dataRepresentation,
                publicKeys: DevicePublicKeys(mlkem: mlkem.publicKey, p256: p256.publicKey, provider: .secureEnclave)
            )
        } catch let error as DeviceKeyError {
            throw error
        } catch {
            if isLocked(error) { throw SecretItemError.lockedRetryAfterUnlock }
            throw DeviceKeyError.creationFailed(describe(error))
        }
    }

    /// Reads the stored blobs and checks them against the expected public keys. Shows no prompt: only key operations
    /// need the user.
    public init(mlkemBlob: Data, p256Blob: Data, expectedPublicKeys: DevicePublicKeys) throws {
        guard SecureEnclave.isAvailable else { throw DeviceKeyError.secureEnclaveUnavailable }
        let loaded: SecureEnclaveDeviceSecret
        do {
            loaded = try SecureEnclaveDeviceSecret(mlkemBlob: mlkemBlob, p256Blob: p256Blob, context: nil)
        } catch {
            if Self.isLocked(error) { throw SecretItemError.lockedRetryAfterUnlock }
            throw DeviceKeyError.unreadableBlob(describe(error))
        }
        guard loaded.publicKeys == expectedPublicKeys else { throw DeviceKeyError.publicKeyMismatch }
        self.init(mlkemBlob: mlkemBlob, p256Blob: p256Blob, publicKeys: loaded.publicKeys)
    }

    init(mlkemBlob: Data, p256Blob: Data, publicKeys: DevicePublicKeys) {
        self.mlkemBlob = mlkemBlob
        self.p256Blob = p256Blob
        self.publicKeys = publicKeys
    }

    static func accessControl() throws -> SecAccessControl {
        var error: Unmanaged<CFError>?
        guard let control = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            [.privateKeyUsage, .userPresence],
            &error
        ) else {
            throw DeviceKeyError.accessControl(error.map { describe($0.takeRetainedValue()) } ?? "unknown error")
        }
        return control
    }
}

extension DeviceKey {
    public var blobs: DeviceKeyBlobs {
        DeviceKeyBlobs(mlkem: mlkemBlob, p256: p256Blob)
    }

    public init(blobs: DeviceKeyBlobs, expectedPublicKeys: DevicePublicKeys) throws {
        try self.init(mlkemBlob: blobs.mlkem, p256Blob: blobs.p256, expectedPublicKeys: expectedPublicKeys)
    }
}

struct SecureEnclaveDeviceSecret: HybridDeviceSecret {
    let mlkem: SecureEnclave.MLKEM1024.PrivateKey
    let p256: SecureEnclave.P256.KeyAgreement.PrivateKey

    init(mlkemBlob: Data, p256Blob: Data, context: LAContext?) throws {
        mlkem = try SecureEnclave.MLKEM1024.PrivateKey(dataRepresentation: mlkemBlob, authenticationContext: context)
        p256 = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: p256Blob, authenticationContext: context)
    }

    var publicKeys: DevicePublicKeys {
        DevicePublicKeys(mlkem: mlkem.publicKey, p256: p256.publicKey, provider: .secureEnclave)
    }

    func decapsulate(_ encapsulated: Data) throws -> SymmetricKey {
        try mlkem.decapsulate(encapsulated)
    }

    func sharedSecretFromKeyAgreement(with publicKeyShare: P256.KeyAgreement.PublicKey) throws -> SharedSecret {
        try p256.sharedSecretFromKeyAgreement(with: publicKeyShare)
    }
}

func describe(_ error: any Error) -> String {
    let nsError = error as NSError
    return "\(nsError.domain) \(nsError.code)"
}
