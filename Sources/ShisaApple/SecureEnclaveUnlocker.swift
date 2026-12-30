import CoreGraphics
import CryptoKit
import Foundation
import LocalAuthentication
import ShisaCore
import Synchronization

public enum ScreenSession {
    package static let lockedNotification = Notification.Name("com.apple.screenIsLocked")

    public static var isLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        return session["CGSSessionScreenIsLocked"] as? Bool == true || session[kCGSessionOnConsoleKey as String] as? Bool == false
    }
}

/// Each local approval loads both device keys with the authenticated context, so every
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
        let presentation = ApprovalPresentation(request: request)
        let context = AuthenticationContext(reason: PromptText.reason(for: request, accessSeconds: presentation.accessSeconds),
                                            allowsInteraction: allowsInteraction, request: request)
        let result = await context.authenticate(presentation, onStart: onStart)
        let selected = result == .approved ? await context.selectedSeconds : nil
        guard result == .approved, !Task.isCancelled else {
            context.invalidate()
            return .refused(Task.isCancelled ? .cancelled : result)
        }
        do {
            let seconds = selected == presentation.accessSeconds ? nil : selected
            return .approved(try SecureEnclaveSession(device: device, context: context, accessSeconds: seconds))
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
    @MainActor var selectedSeconds: Int?
    private let context: Mutex<LAContext>
    private let request: ApprovalRequest?
    let allowsInteraction: Bool

    init(reason: String, allowsInteraction: Bool, request: ApprovalRequest? = nil) {
        let context = LAContext()
        context.localizedReason = reason
        context.interactionNotAllowed = !allowsInteraction
        self.context = Mutex(context)
        self.request = request
        self.allowsInteraction = allowsInteraction
    }

    @MainActor
    func authenticate(_ presentation: ApprovalPresentation, onStart: @Sendable () -> Void = {}) async -> ApprovalResult {
        guard !Task.isCancelled else { return .cancelled }
        guard !ScreenSession.isLocked else { return .screenLocked }
        let dialog = ApprovalDialog(authentication: self, presentation: presentation)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                dialog.begin(continuation, onStart: onStart)
            }
        } onCancel: {
            Task { @MainActor in dialog.cancel() }
        }
    }

    @MainActor
    func embeddedContext() -> LAContext? {
        context.withLock { context in
            guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometricsOrCompanion, error: nil) else { return nil }
            return context
        }
    }

    @MainActor func useSystemDialog() {
        let selectedSeconds = self.selectedSeconds
        context.withLock {
            var reason = $0.localizedReason
            if let request { reason = PromptText.reason(for: request, accessSeconds: selectedSeconds) }
            $0.invalidate()
            $0 = LAContext()
            $0.localizedReason = reason
        }
    }

    func evaluate(reply: @escaping @Sendable (ApprovalResult) -> Void) {
        context.withLock { context in
            guard let accessControl = try? DeviceKey.accessControl() else {
                reply(.failed(message: "access control"))
                return
            }
            guard !ScreenSession.isLocked else {
                reply(.screenLocked)
                return
            }
            context.evaluateAccessControl(accessControl, operation: .useKeyKeyExchange, localizedReason: context.localizedReason) { success, error in
                reply(success ? .approved : SecureEnclaveUnlocker.result(of: error))
            }
        }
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

    let accessSeconds: Int?

    init(device: DeviceKey, context: AuthenticationContext, accessSeconds: Int? = nil) throws {
        self.accessSeconds = accessSeconds
        self.keys = try context.loadKeys(device)
        self.context = context
    }

    deinit {
        context.invalidate()
    }

    func unwrapFileKey(_ document: StoreDocument, expectedID: String) throws -> SecureBytes {
        try StoreCrypto.unwrapFileKey(document, expectedID: expectedID, device: keys)
    }
}
