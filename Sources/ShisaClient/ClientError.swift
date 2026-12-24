import Foundation
import ShisaCore

/// The kinds of errors that a client reports. The CLI gives each kind its own exit code.
public enum ErrorKind: String, CaseIterable, Sendable {
    case failure
    case usage
    case daemonUnavailable = "daemon_unavailable"
    case denied
    case notFound = "not_found"
    case conflict
    case needsTerminal = "needs_terminal"
}

/// What a client function throws. `message` is the text that the CLI prints after `shisa: `.
public enum ClientError: Error, Equatable, Sendable {
    case diagnostic(ErrorKind, String, CheckReference)
    case failure(String)
    case unsupportedVersion(String)
    case usage(String)
    case daemonNotRunning
    case denied(String)
    case notFound(String)
    case conflict(String)
    case needsTerminal(String)

    public var kind: ErrorKind {
        switch self {
        case .diagnostic(let kind, _, _): kind
        case .failure, .unsupportedVersion: .failure
        case .usage: .usage
        case .daemonNotRunning: .daemonUnavailable
        case .denied: .denied
        case .notFound: .notFound
        case .conflict: .conflict
        case .needsTerminal: .needsTerminal
        }
    }

    public var message: String {
        switch self {
        case .diagnostic(_, let message, _), .failure(let message), .unsupportedVersion(let message), .usage(let message), .denied(let message), .notFound(let message), .conflict(let message),
             .needsTerminal(let message):
            message
        case .daemonNotRunning:
            "daemon not running or not genuine: nothing was sent to it. Until a genuine daemon runs, protected paths read as "
                + "'No such file or directory'. Run `shisa doctor` to see what is missing"
        }
    }

    public var check: CheckReference? {
        if case .diagnostic(_, _, let check) = self { return check }
        return nil
    }

    public init(code: ControlErrorCode, message: String, check: CheckReference? = nil) {
        switch code {
        case .usage: self = .usage(message)
        case .denied: self = .denied(message)
        case .notFound: self = .notFound(message)
        case .exists: self = .conflict(message)
        case .failure: self = .failure(message)
        case .unsupportedVersion: self = .unsupportedVersion(message)
        }
        if let check { self = .diagnostic(kind, message, check) }
    }
}
