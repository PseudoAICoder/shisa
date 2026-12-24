import CoreGraphics
import CryptoKit
import Foundation
import LocalAuthentication
import ShisaCore
import Testing
@testable import ShisaApple

func screenIsUnlocked() -> Bool {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
    return (session["CGSSessionScreenIsLocked"] as? Bool) != true
}

let secureEnclaveKeyTestsRequested = ProcessInfo.processInfo.environment["SHISA_SECURE_ENCLAVE_TESTS"] == "1"
let secureEnclaveUsable = secureEnclaveKeyTestsRequested && SecureEnclave.isAvailable && screenIsUnlocked()

func softwarePublicKeys() throws -> DevicePublicKeys {
    DevicePublicKeys(mlkem: try MLKEM1024.PrivateKey().publicKey, p256: P256.KeyAgreement.PrivateKey().publicKey)
}

func request(_ reason: Reason = .open) -> ApprovalRequest {
    ApprovalRequest(files: [FileRef(id: "9f2c41d07ab3e655", path: "~/.fake/credentials")], reason: reason,
                    requestedSeconds: 60, created: Date())
}

func softwareStandIn() throws -> DeviceKey {
    let blob = Data("not a secure enclave blob".utf8)
    return DeviceKey(mlkemBlob: blob, p256Blob: blob, publicKeys: try softwarePublicKeys())
}

@Suite struct OutcomeMappingTests {
    func laError(_ code: LAError.Code) -> NSError {
        NSError(domain: LAErrorDomain, code: code.rawValue)
    }

    @Test func aLockedDeviceIsIdentifiedByErrorCode() {
        let locked = NSError(domain: NSOSStatusErrorDomain, code: -25308)
        let wrapped = NSError(domain: "wrapper", code: 1, userInfo: [NSUnderlyingErrorKey: locked])
        let unrelated = NSError(domain: "other", code: -25308, userInfo: [NSLocalizedDescriptionKey: "OSStatus -25308"])
        #expect(DeviceKey.isLocked(locked))
        #expect(DeviceKey.isLocked(wrapped))
        #expect(DeviceKey.isLocked(CryptoKitError.underlyingCoreCryptoError(error: -25308)))
        #expect(!DeviceKey.isLocked(unrelated))
        #expect(SecureEnclaveUnlocker.result(of: locked) == .failed(message: SecretItemError.lockedRetryAfterUnlock.description))
        #expect(SecureEnclaveUnlocker.result(of: unrelated) == .failed(message: "The device could not verify the approval."))
    }

    @Test func userAnswersAreDenials() {
        #expect(SecureEnclaveUnlocker.result(of: laError(.userCancel)) == .denied)
        #expect(SecureEnclaveUnlocker.result(of: laError(.authenticationFailed)) == .denied)
        #expect(SecureEnclaveUnlocker.result(of: laError(.userFallback)) == .denied)
    }

    @Test func interruptionsAreCancellations() {
        #expect(SecureEnclaveUnlocker.result(of: laError(.appCancel)) == .cancelled)
        #expect(SecureEnclaveUnlocker.result(of: laError(.systemCancel)) == .cancelled)
        #expect(SecureEnclaveUnlocker.result(of: laError(.invalidContext)) == .cancelled)
    }

    @Test func everythingElseFails() {
        for code in [LAError.Code.notInteractive, .passcodeNotSet, .biometryLockout] {
            guard case .failed = SecureEnclaveUnlocker.result(of: laError(code)) else {
                Issue.record("\(code) should fail")
                continue
            }
        }
        guard case .failed = SecureEnclaveUnlocker.result(of: NSError(domain: NSOSStatusErrorDomain, code: -25308)) else {
            Issue.record("a foreign error should fail")
            return
        }
        guard case .failed = SecureEnclaveUnlocker.result(of: nil) else {
            Issue.record("a missing error should fail")
            return
        }
    }
}

@Suite struct UnlockerTests {
    @Test func cancelledBeforeThePromptShowsNothing() async throws {
        let unlocker = SecureEnclaveUnlocker(device: try softwareStandIn(), allowsInteraction: false)
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return await unlocker.unlock(request())
        }
        task.cancel()
        guard case .refused(.cancelled) = await task.value else {
            Issue.record("expected a cancellation")
            return
        }
    }

    @Test func withoutInteractionNothingIsApproved() async throws {
        let unlocker = SecureEnclaveUnlocker(device: try softwareStandIn(), allowsInteraction: false)
        guard case .refused(let result) = await unlocker.unlock(request()) else {
            Issue.record("approved without a user")
            return
        }
        #expect(result != .approved)
    }
}

@Suite(.enabled(if: secureEnclaveUsable, "needs SHISA_SECURE_ENCLAVE_TESTS=1, a Secure Enclave and an unlocked screen"))
struct DeviceKeyTests {
    @Test func createdKeysLoadAndMatch() throws {
        let key = try DeviceKey.create()
        #expect(!key.mlkemBlob.isEmpty)
        #expect(!key.p256Blob.isEmpty)
        let loaded = try DeviceKey(mlkemBlob: key.mlkemBlob, p256Blob: key.p256Blob, expectedPublicKeys: key.publicKeys)
        #expect(loaded.publicKeys == key.publicKeys)
    }

    @Test func mismatchedPublicKeysAreRefused() throws {
        let key = try DeviceKey.create()
        let other = try softwarePublicKeys()
        for expected in [other, DevicePublicKeys(mlkem: key.publicKeys.mlkem, p256: other.p256),
                         DevicePublicKeys(mlkem: other.mlkem, p256: key.publicKeys.p256)] {
            #expect(throws: DeviceKeyError.publicKeyMismatch) {
                try DeviceKey(mlkemBlob: key.mlkemBlob, p256Blob: key.p256Blob, expectedPublicKeys: expected)
            }
        }
    }

    @Test func secretItemsCarryTheDeviceKey() throws {
        let key = try DeviceKey.create()
        let secrets = VaultSecrets(store: InMemorySecretStore(), names: KeychainConfiguration.debug().names)
        _ = try secrets.create(deviceKey: key.blobs)
        let blobs = try secrets.deviceKeyBlobs()
        #expect(blobs == DeviceKeyBlobs(mlkem: key.mlkemBlob, p256: key.p256Blob))
        #expect(try DeviceKey(blobs: blobs, expectedPublicKeys: key.publicKeys).publicKeys == key.publicKeys)
    }

    @Test func realKeyWithoutInteractionIsNotApproved() async throws {
        let unlocker = SecureEnclaveUnlocker(device: try DeviceKey.create(), allowsInteraction: false)
        guard case .refused = await unlocker.unlock(request()) else {
            Issue.record("approved without a user")
            return
        }
    }
}

@Suite(.enabled(if: SecureEnclave.isAvailable, "needs a Secure Enclave"))
struct BlobTests {
    @Test func junkBlobsAreRefused() throws {
        let expected = try softwarePublicKeys()
        #expect(throws: DeviceKeyError.self) {
            try DeviceKey(mlkemBlob: Data("junk".utf8), p256Blob: Data("junk".utf8), expectedPublicKeys: expected)
        }
    }
}
