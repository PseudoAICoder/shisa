import Foundation
import ShisaCore
import ShisaXPC
import XPC

/// A notification from `/usr/bin/osascript`, for the events that must be seen when the app cannot show them.
struct SystemNotification: Sendable {
    static let exitLimit: TimeInterval = 5

    static let script = [
        "on run argv",
        "display notification (item 1 of argv) with title \"shisa\" subtitle (item 2 of argv)",
        "end run",
    ]

    let message: String
    let subtitle: String
    var executable = "/usr/bin/osascript"

    @Sendable static func submit(_ event: Event) async -> Bool {
        await SystemNotification(message: event.detail, subtitle: event.title).submit()
    }

    func submit() async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: showAndWait())
            }
        }
    }

    /// `--` ends the options, so a text that starts with `-` stays a text.
    var arguments: [String] {
        Self.script.flatMap { ["-e", $0] } + ["--", message, subtitle]
    }

    /// Returns when the command ended, at the latest after `limit`. launchd can stop the command when the daemon exits.
    @discardableResult
    func showAndWait(limit: TimeInterval = exitLimit) -> Bool {
        let result = LimitedCommand(executable: executable, arguments: arguments, limit: limit).run()
        if result.status != 0 { daemonLog("cannot post the notification: \(result.output)") }
        return result.status == 0
    }
}

/// Starts the app (Mac app spec 4): launchd starts the app's agent when a message comes to its Mach service; a connection
/// alone starts nothing. The message is empty, so whoever answers the name learns only that an event exists. The app then
/// subscribes to the daemon.
enum AppWake {
    private final class Connection: @unchecked Sendable {
        let value: xpc_connection_t
        init(_ value: xpc_connection_t) { self.value = value }
    }

    static func send() {
        let connection = Connection(xpc_connection_create_mach_service(BuildIdentity.current.appMachService, nil, 0))
        xpc_connection_set_event_handler(connection.value) { _ in }
        let checked = PeerCheck.requirement(ControlIdentity.requirement(for: [ControlIdentity.app])).apply(to: connection.value)
        xpc_connection_activate(connection.value)
        guard checked else {
            daemonLog("cannot wake the app: its code requirement was not accepted")
            xpc_connection_cancel(connection.value)
            return
        }
        xpc_connection_send_message(connection.value, xpc_dictionary_create(nil, nil, 0))
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + AppPresenter.answerTimeout) {
            xpc_connection_cancel(connection.value)
        }
    }
}

#if DEBUG
/// Writes each event to the daemon's log in place of a notification, for tests.
struct LogPresenter: EventPresenter {
    static func show(_ event: Event) {
        daemonLog("notification: \(event.detail) \(event.title)")
    }

    func present(_ event: Event) async -> EventPresentation {
        Self.show(event)
        return .submitted
    }
}
#endif

/// The presenters of the Mac, in order (Mac app spec 4).
enum Presenters {
    static func current(app: AppAudience, environment: [String: String]) -> [any EventPresenter] {
        #if DEBUG
        if TestMode.secretItemsDirectory(environment) != nil { return [LogPresenter()] }
        #endif
        return [AppPresenter(app: app, wake: { AppWake.send() }), SecurityProblemPresenter(submit: SystemNotification.submit)]
    }

    /// For a daemon that stops at once and so cannot serve the app.
    static func showBeforeExit(_ draft: EventDraft, environment: [String: String]) {
        #if DEBUG
        if TestMode.secretItemsDirectory(environment) != nil {
            LogPresenter.show(Event(id: 0, time: Date(), draft))
            return
        }
        #endif
        SystemNotification(message: draft.detail, subtitle: draft.title).showAndWait()
    }
}
