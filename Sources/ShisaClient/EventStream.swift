import Foundation
import ShisaCore
import ShisaXPC

/// The open event stream of the daemon (`shisa events`). Errors are `ClientError`.
public protocol EventStream: Sendable {
    /// The next event. Blocks until one comes, so call it on its own thread. Returns nil when the stream ended: the daemon
    /// stopped, or `close` was called. Subscribe again then with the id of the last event that you handled.
    func next() throws -> Event?
    /// Reports visibility and waits for the reply. A negative answer selects the next presenter.
    func shown(_ id: Int, visible: Bool) throws
    func close()
}

struct DaemonEventStream: EventStream {
    let subscription: EventSubscription

    func next() throws -> Event? {
        do {
            return try subscription.next()
        } catch XPCControlClientError.closed {
            return nil
        } catch {
            throw Self.clientError(error)
        }
    }

    func shown(_ id: Int, visible: Bool) throws {
        do {
            try subscription.shown(id, visible: visible)
        } catch {
            throw Self.clientError(error)
        }
    }

    func close() {
        subscription.close()
    }

    static func clientError(_ error: any Error) -> ClientError {
        switch error {
        case let error as EventSubscriptionError: ClientError(code: error.code, message: error.message, check: error.check)
        case XPCControlClientError.closed: .failure("the daemon closed the connection")
        default: .failure(String(describing: error))
        }
    }
}

extension VaultClient {
    /// A nil cursor selects live events only. A cursor past the last retained ID selects all retained events.
    public func events(after: Int? = nil) throws -> any EventStream {
        try connect().subscribe(after: after)
    }

    /// The report of the daemon in each of its states. `report.vault` says whether the vault is open, and if not, why.
    /// Throws `ClientError.daemonNotRunning` when no genuine daemon answers.
    public func daemonReport(timeout: TimeInterval? = nil) throws -> StatusReport {
        try withConnection { try $0.report(timeout: timeout) }
    }
}
