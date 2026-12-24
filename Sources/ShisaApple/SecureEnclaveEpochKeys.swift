import Foundation
import ShisaCore

/// The Secure Enclave side of an epoch change (install spec 7.4): one `LAContext` is evaluated once, and both the
/// old and the new device key are loaded with it, so the user approves once for every unwrap and every check.
public struct SecureEnclaveEpochKeys: EpochKeyProvider {
    public init() {}

    public func publicKeys(of blobs: DeviceKeyBlobs) throws -> DevicePublicKeys {
        do {
            return try SecureEnclaveDeviceSecret(mlkemBlob: blobs.mlkem, p256Blob: blobs.p256, context: nil).publicKeys
        } catch {
            if DeviceKey.isLocked(error) { throw SecretItemError.lockedRetryAfterUnlock }
            throw DeviceKeyError.unreadableBlob(describe(error))
        }
    }

    public func makeDeviceKey() throws -> EpochDeviceKey {
        let key = try DeviceKey.create()
        return EpochDeviceKey(blobs: key.blobs, publicKeys: key.publicKeys)
    }

    public func unlock(old: DeviceKeyBlobs, new: DeviceKeyBlobs, reason: String) async -> EpochUnlockResult {
        let context = AuthenticationContext(reason: reason, allowsInteraction: true)
        let result = await withCheckedContinuation { continuation in
            context.evaluate { continuation.resume(returning: $0) }
        }
        guard result == .approved else {
            context.invalidate()
            return .refused("\(result)")
        }
        do {
            let oldKeys = try context.loadKeys(blobs: old)
            let newKeys = try context.loadKeys(blobs: new)
            return .approved(UnlockedEpochKeys(old: oldKeys, new: newKeys, end: { context.invalidate() }))
        } catch {
            context.invalidate()
            return .refused("device key: \(describe(error))")
        }
    }
}
