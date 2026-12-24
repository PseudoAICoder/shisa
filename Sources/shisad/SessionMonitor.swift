import AppKit
import Dispatch
import Synchronization
import Foundation
import ShisaCore

/// Gives each session event to a handler on `queue`, from `start` to `cancel`. Both run on the main thread.
final class SessionMonitor {
    static let screenLockedNotification = Notification.Name("com.apple.screenIsLocked")

    private var distributed: (any NSObjectProtocol)?
    private var workspace: [any NSObjectProtocol] = []
    private var sources: [any DispatchSourceProtocol] = []

    init(queue: DispatchQueue, _ handle: @escaping @Sendable (SessionEvent) -> Void) {
        distributed = DistributedNotificationCenter.default().addObserver(forName: Self.screenLockedNotification, object: nil, queue: nil) { _ in
            queue.async { handle(.screenLock) }
        }
        let observed: [(Notification.Name, SessionEvent)] = [
            (NSWorkspace.willSleepNotification, .sleep), (NSWorkspace.sessionDidResignActiveNotification, .userSwitch),
        ]
        workspace = observed.map { name, event in
            MainActor.assumeIsolated { NSWorkspace.shared.notificationCenter }.addObserver(forName: name, object: nil, queue: nil) { _ in
                queue.async { handle(event) }
            }
        }
        #if DEBUG
        signal(SIGUSR2, SIG_IGN)
        let simulated = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: queue)
        simulated.setEventHandler { handle(.screenLock) }
        simulated.resume()
        sources.append(simulated)
        #endif
    }

    func cancel() {
        if let distributed { DistributedNotificationCenter.default().removeObserver(distributed) }
        let center = MainActor.assumeIsolated { NSWorkspace.shared.notificationCenter }
        workspace.forEach { center.removeObserver($0) }
        sources.forEach { $0.cancel() }
        (distributed, workspace, sources) = (nil, [], [])
    }
}

/// Tells whether the screen is locked, from now until the process ends.
enum ScreenLockWatch {
    static func start(_ changed: @escaping @Sendable (Bool) -> Void) {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        changed(session?["CGSSessionScreenIsLocked"] as? Bool ?? false)
        for (name, locked) in [(SessionMonitor.screenLockedNotification, true), (ScreenUnlock.unlockedNotification, false)] {
            _ = DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: nil) { _ in changed(locked) }
        }
    }
}

enum MainRunLoop {
    final class Completion<Value: Sendable>: Sendable {
        let result = Mutex<Value?>(nil)
    }

    /// Runs `body` on its own thread while the main run loop delivers notifications.
    static func run<Value: Sendable>(whileServing body: @escaping @Sendable () -> Value) -> Value {
        let completion = Completion<Value>()
        let worker = Thread {
            let value = body()
            completion.result.withLock { $0 = value }
            CFRunLoopStop(CFRunLoopGetMain())
        }
        worker.name = "shisad.serve"
        worker.stackSize = 8 << 20
        let poll = Timer(timeInterval: 0.25, repeats: true) { _ in
            if completion.result.withLock({ $0 }) != nil { CFRunLoopStop(CFRunLoopGetMain()) }
        }
        RunLoop.main.add(poll, forMode: .common)
        worker.start()
        while true {
            if let value = completion.result.withLock({ $0 }) {
                poll.invalidate()
                return value
            }
            CFRunLoopRun()
        }
    }
}

/// Install spec 7.3: while the screen is locked the keychain items cannot be read, so the daemon waits for the
/// unlock, or for `timeout`, and tries again.
enum ScreenUnlock {
    static let unlockedNotification = Notification.Name("com.apple.screenIsUnlocked")

    static func wait(timeout: TimeInterval) {
        let unlocked = Mutex(false)
        let center = DistributedNotificationCenter.default()
        let observer = center.addObserver(forName: unlockedNotification, object: nil, queue: nil) { _ in
            unlocked.withLock { $0 = true }
        }
        defer { center.removeObserver(observer) }
        let deadline = Date().addingTimeInterval(timeout)
        while !unlocked.withLock({ $0 }), Date() < deadline {
            RunLoop.main.run(until: min(deadline, Date().addingTimeInterval(1)))
        }
    }
}
