import Foundation
import ShisaAppKit
import ShisaCore
import XPC

extension LaunchOrigin {
    static let current = LaunchOrigin(service: ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"], parent: getppid())
}

/// The lock that only the running copy of the app holds. The system releases it when the process ends.
final class CopyLock: Sendable {
    private static let path = InstallLayout().userFolder(home: NSHomeDirectory()) + "/app.lock"

    private static func openFile() -> Int32 {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        return open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    }

    /// False only when another copy has the lock. With no lock file, this copy runs, as in `acquire`.
    func tryAcquire() -> Bool {
        let descriptor = Self.openFile()
        guard descriptor >= 0 else { return true }
        return flock(descriptor, LOCK_EX | LOCK_NB) == 0
    }

    func acquire(_ body: @escaping @MainActor () -> Void) {
        Thread.detachNewThread {
            let descriptor = Self.openFile()
            while flock(descriptor, LOCK_EX) != 0 && errno == EINTR {}
            DispatchQueue.main.async { body() }
        }
    }
}

/// The Mach service of the app's agent. The daemon's empty message makes launchd start the app; another copy of the app
/// sends the target that it was started for. Both sides check the code of the other.
enum AppService {
    private static let identity = BuildIdentity.current
    private static let acceptedKey = "accepted"

    private final class Connection: @unchecked Sendable {
        let value: xpc_connection_t
        init(_ value: xpc_connection_t) { self.value = value }
    }

    static func listen(_ handler: @escaping @MainActor ([String: String]) -> Void) -> xpc_connection_t {
        let listener = xpc_connection_create_mach_service(identity.appMachService, .main, UInt64(XPC_CONNECTION_MACH_SERVICE_LISTENER))
        xpc_connection_set_event_handler(listener) { event in
            guard xpc_get_type(event) == XPC_TYPE_CONNECTION else { return }
            let peer = Connection(event as xpc_connection_t)
            guard xpc_connection_set_peer_code_signing_requirement(peer.value, identity.requirement(for: [identity.app, identity.daemon])) == 0 else {
                xpc_connection_cancel(peer.value)
                return
            }
            xpc_connection_set_target_queue(peer.value, .main)
            xpc_connection_set_event_handler(peer.value) { message in
                guard xpc_get_type(message) == XPC_TYPE_DICTIONARY else { return }
                let fields = strings(message)
                MainActor.assumeIsolated { handler(fields) }
                guard let reply = xpc_dictionary_create_reply(message) else { return }
                xpc_dictionary_set_bool(reply, acceptedKey, true)
                xpc_connection_send_message(peer.value, reply)
            }
            xpc_connection_activate(peer.value)
        }
        xpc_connection_activate(listener)
        return listener
    }

    /// Sends `target` to the agent's copy; launchd starts it when it does not run. False when no genuine copy answered.
    static func send(_ target: OpenTarget, timeout: TimeInterval = 20) async -> Bool {
        let connection = Connection(xpc_connection_create_mach_service(identity.appMachService, nil, 0))
        guard xpc_connection_set_peer_code_signing_requirement(connection.value, identity.requirement(for: [identity.app])) == 0 else { return false }
        xpc_connection_set_event_handler(connection.value) { _ in }
        xpc_connection_activate(connection.value)
        let message = xpc_dictionary_create_empty()
        for (key, value) in target.fields { xpc_dictionary_set_string(message, key, value) }
        let limit = DispatchWorkItem { xpc_connection_cancel(connection.value) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: limit)
        let accepted = await withCheckedContinuation { continuation in
            xpc_connection_send_message_with_reply(connection.value, message, .global()) { reply in
                continuation.resume(returning: xpc_get_type(reply) == XPC_TYPE_DICTIONARY && xpc_dictionary_get_bool(reply, acceptedKey))
            }
        }
        limit.cancel()
        xpc_connection_cancel(connection.value)
        return accepted
    }

    private static func strings(_ dictionary: xpc_object_t) -> [String: String] {
        var result: [String: String] = [:]
        _ = xpc_dictionary_apply(dictionary) { key, value in
            if let text = xpc_string_get_string_ptr(value) { result[String(cString: key)] = String(cString: text) }
            return true
        }
        return result
    }
}

/// How a second copy reaches the running one while the app's agent is off and there is no Mach service. Any program can
/// post such a notification, so it carries only an `OpenTarget`, which opens a window.
@MainActor
enum CopyNotification {
    private static let name = Notification.Name("\(BuildIdentity.current.app).open")
    private nonisolated static let answer = Notification.Name("\(BuildIdentity.current.app).opened")
    private static let answerTime: Duration = .seconds(3)

    /// Returns false when no other copy answers.
    @MainActor
    static func send(_ target: OpenTarget) async -> Bool {
        let (answers, continuation) = AsyncStream.makeStream(of: Bool.self)
        let observer = DistributedNotificationCenter.default().addObserver(forName: answer, object: nil, queue: .main) { _ in continuation.yield(true) }
        defer { DistributedNotificationCenter.default().removeObserver(observer) }
        DistributedNotificationCenter.default().postNotificationName(name, object: nil, userInfo: target.fields, deliverImmediately: true)
        let timeout = Task {
            try? await Task.sleep(for: answerTime)
            continuation.yield(false)
        }
        defer { timeout.cancel() }
        for await isAnswered in answers { return isAnswered }
        return false
    }

    static func observe(_ handler: @escaping @MainActor ([String: String]) -> Void) {
        DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: .main) { notification in
            let fields = notification.userInfo as? [String: String] ?? [:]
            MainActor.assumeIsolated { handler(fields) }
            DistributedNotificationCenter.default().postNotificationName(answer, object: nil, userInfo: nil, deliverImmediately: true)
        }
    }
}
