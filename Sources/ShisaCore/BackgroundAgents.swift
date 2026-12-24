import Darwin
import Foundation

/// The state of one launchd agent of the app, as `SMAppService.Status` gives it.
public enum AgentState: Equatable, Sendable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound
    case unknown(Int)

    /// The word that `Shisa --status` prints and the CLI reads.
    public var name: String {
        switch self {
        case .notRegistered: "notRegistered"
        case .enabled: "enabled"
        case .requiresApproval: "requiresApproval"
        case .notFound: "notFound"
        case .unknown(let value): "unknown(\(value))"
        }
    }

    var isRegistered: Bool { self != .notRegistered && self != .notFound }
}

/// One agent whose plist is in the app bundle. The app implements it with `SMAppService`.
public protocol BackgroundAgent {
    var label: String { get }
    var state: AgentState { get }
    func register() throws
    func unregister() throws
}

/// The two agents of the app: the daemon's and the app's own (Mac app spec 5.2).
public struct BackgroundAgents {
    public struct Outcome: Equatable, Sendable {
        public var label: String
        public var state: AgentState
        public var failure: String?
        public var note: String?

        public var succeeded: Bool { failure == nil }
    }

    public struct Outcomes: Equatable, Sendable {
        public var daemon: Outcome
        public var app: Outcome

        public var all: [Outcome] { [daemon, app] }
        public var succeeded: Bool { daemon.succeeded && app.succeeded }
    }

    public let daemon: any BackgroundAgent
    public let app: any BackgroundAgent

    public init(daemon: any BackgroundAgent, app: any BackgroundAgent) {
        self.daemon = daemon
        self.app = app
    }

    /// Registers both agents. A failure of one does not stop the other: the vault works without the app, and the app
    /// can show what is wrong with the daemon.
    public func register(report: (Outcome) -> Void = { _ in }) -> Outcomes {
        let daemonOutcome = register(daemon)
        report(daemonOutcome)
        let appOutcome = register(app)
        report(appOutcome)
        return Outcomes(daemon: daemonOutcome, app: appOutcome)
    }

    public func registerMissing() -> Outcomes {
        Outcomes(daemon: registerIfMissing(daemon), app: registerIfMissing(app))
    }

    public func restartDaemon() -> Outcome {
        guard daemon.state == .enabled else { return registerIfMissing(daemon) }
        let stopped = unregister(daemon)
        return stopped.succeeded ? register(daemon) : stopped
    }

    private func registerIfMissing(_ agent: any BackgroundAgent) -> Outcome {
        agent.state == .notRegistered || agent.state == .notFound ? register(agent) : outcome(agent)
    }

    private func register(_ agent: any BackgroundAgent) -> Outcome {
        let error: (any Error)?
        do {
            try agent.register()
            error = nil
        } catch let registerError {
            error = registerError
        }

        let state = agent.state
        let detail = error.map { " (\($0))" } ?? ""
        switch state {
        case .enabled:
            return Outcome(label: agent.label, state: state, note: error.map { "was registered before (\($0))" })
        case .requiresApproval:
            return Outcome(label: agent.label, state: state,
                           failure: "waits for approval: allow Shisa in System Settings > General > Login Items & Extensions\(detail)")
        default:
            return Outcome(label: agent.label, state: state, failure: "register failed\(detail)")
        }
    }

    /// Unregisters both agents. An agent that is not registered counts as done, so a second call, or a call after an
    /// update from a version with no app agent, succeeds.
    ///
    /// `startedByApp`: a running copy of the app started this uninstall. Its agent then stays, because launchd stops the
    /// app when its agent goes, and the app must still ask for the administrator password. `uninstall-root.sh`
    /// calls `unregisterApp` after the password.
    public func unregister(startedByApp: Bool) -> Outcomes {
        let daemon = unregister(daemon)
        guard !startedByApp else {
            return Outcomes(daemon: daemon, app: outcome(app, note: "stays until the root part of the uninstall, because the app started this"))
        }
        return Outcomes(daemon: daemon, app: unregister(app))
    }

    public func unregisterApp() -> Outcome { unregister(app) }

    private func unregister(_ agent: any BackgroundAgent) -> Outcome {
        do {
            try agent.unregister()
            return outcome(agent)
        } catch {
            guard agent.state.isRegistered else { return outcome(agent, note: "was not registered") }
            return outcome(agent, failure: "unregister failed: \(error)")
        }
    }

    private func outcome(_ agent: any BackgroundAgent, failure: String? = nil, note: String? = nil) -> Outcome {
        Outcome(label: agent.label, state: agent.state, failure: failure, note: note)
    }
}

/// The processes above this one, up to launchd.
public enum ProcessAncestry {
    public static func executables(of pid: pid_t = getppid(), parent: (pid_t) -> pid_t? = parent, path: (pid_t) -> String? = path) -> [String] {
        var paths: [String] = []
        var seen: Set<pid_t> = []
        var current: pid_t? = pid
        while let pid = current, pid > 1, seen.insert(pid).inserted {
            if let path = path(pid) { paths.append(path) }
            current = parent(pid)
        }
        return paths
    }

    public static func parent(_ pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, UInt32(name.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

    public static func path(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
