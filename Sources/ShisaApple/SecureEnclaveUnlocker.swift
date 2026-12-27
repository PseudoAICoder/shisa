import CoreGraphics
import CryptoKit
import Foundation
import LocalAuthentication
import ShisaCore
import Synchronization

public enum ScreenSession {
    public static var isLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        return session["CGSSessionScreenIsLocked"] as? Bool == true || session[kCGSessionOnConsoleKey as String] as? Bool == false
    }
}

/// Each local approval uses one `LAContext` whose evaluation shows
/// the system prompt with `PromptText.reason(for:)`. On approval both device keys are loaded with that context, so every
/// file of the request is decrypted without another prompt. Cancelling the calling task invalidates the
/// context, which removes the dialog from the screen.
public struct SecureEnclaveUnlocker: QueuingUnlocker {
    let device: DeviceKey
    let allowsInteraction: Bool

    public init(device: DeviceKey) {
        self.init(device: device, allowsInteraction: true)
    }

    init(device: DeviceKey, allowsInteraction: Bool) {
        self.device = device
        self.allowsInteraction = allowsInteraction
    }

    public func unlock(_ request: ApprovalRequest) async -> UnlockOutcome {
        await unlock(request) {}
    }

    public func unlock(_ request: ApprovalRequest, onStart: @Sendable () -> Void) async -> UnlockOutcome {
        let context = AuthenticationContext(reason: PromptText.reason(for: request), allowsInteraction: allowsInteraction)
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                context.evaluate(onStart: onStart) { continuation.resume(returning: $0) }
            }
        } onCancel: {
            context.invalidate()
        }
        guard result == .approved, !Task.isCancelled else {
            context.invalidate()
            return .refused(Task.isCancelled ? .cancelled : result)
        }
        do {
            return .approved(try SecureEnclaveSession(device: device, context: context))
        } catch {
            context.invalidate()
            return .refused(.failed(message: DeviceKey.isLocked(error) ? SecretItemError.lockedRetryAfterUnlock.description : "The device key could not be opened."))
        }
    }

    static func result(of error: (any Error)?) -> ApprovalResult {
        guard let error else { return .failed(message: "no result") }
        let nsError = error as NSError
        guard nsError.domain == LAErrorDomain, let code = LAError.Code(rawValue: nsError.code) else {
            return .failed(message: DeviceKey.isLocked(error) ? SecretItemError.lockedRetryAfterUnlock.description : "The device could not verify the approval.")
        }
        switch code {
        case .userCancel, .authenticationFailed, .userFallback:
            return .denied
        case .appCancel, .systemCancel, .invalidContext:
            return .cancelled
        default:
            return .failed(message: "The device could not verify the approval.")
        }
    }
}

final class AuthenticationContext: Sendable {
    private let context: Mutex<LAContext>
    let reason: String

    init(reason: String, allowsInteraction: Bool) {
        let context = LAContext()
        context.localizedReason = reason
        context.interactionNotAllowed = !allowsInteraction
        self.context = Mutex(context)
        self.reason = reason
    }

    func evaluate(onStart: @Sendable () -> Void = {}, reply: @escaping @Sendable (ApprovalResult) -> Void) {
        let reason = reason
        let started = context.withLock { context in
            guard let accessControl = try? DeviceKey.accessControl() else {
                reply(.failed(message: "access control"))
                return false
            }
            guard !ScreenSession.isLocked else {
                reply(.screenLocked)
                return false
            }
            context.evaluateAccessControl(accessControl, operation: .useKeyKeyExchange, localizedReason: reason) { success, error in
                reply(success ? .approved : SecureEnclaveUnlocker.result(of: error))
            }
            return true
        }
        if started { onStart() }
    }

    func invalidate() {
        context.withLock { $0.invalidate() }
    }

    func loadKeys(_ device: DeviceKey) throws -> SecureEnclaveDeviceSecret {
        try loadKeys(blobs: device.blobs)
    }

    func loadKeys(blobs: DeviceKeyBlobs) throws -> SecureEnclaveDeviceSecret {
        try context.withLock { try SecureEnclaveDeviceSecret(mlkemBlob: blobs.mlkem, p256Blob: blobs.p256, context: $0) }
    }
}

final class SecureEnclaveSession: UnlockSession {
    private let keys: SecureEnclaveDeviceSecret
    private let context: AuthenticationContext

    init(device: DeviceKey, context: AuthenticationContext) throws {
        self.keys = try context.loadKeys(device)
        self.context = context
    }

    deinit {
        context.invalidate()
    }

    func unwrapFileKey(_ document: StoreDocument, expectedID: String) throws -> SymmetricKey {
        try StoreCrypto.unwrapFileKey(document, expectedID: expectedID, device: keys)
    }
}
