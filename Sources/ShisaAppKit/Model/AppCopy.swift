import Foundation
import ShisaCore

/// How this copy of the app started. Only one copy shows the menu bar item (Mac app spec 5.2).
public enum LaunchOrigin: Equatable, Sendable {
    /// launchd started the app's agent.
    case agent
    /// Finder, the launcher, Sparkle or a click on a notification, through LaunchServices.
    case launchServices
    /// A shell or another program.
    case other

    /// `service` is `XPC_SERVICE_NAME`. A child of the agent's copy inherits it, so the parent must be launchd too.
    public init(service: String?, parent: pid_t, identity: BuildIdentity = .current) {
        let service = service ?? ""
        if parent != 1 {
            self = .other
        } else if service == identity.appAgent {
            self = .agent
        } else {
            self = service.hasPrefix("application.\(identity.app).") ? .launchServices : .other
        }
    }
}

/// What a copy of the app does with the target that it was started for.
public enum CopyPlan: Equatable, Sendable {
    /// This copy is the app: it opens the Mach service, takes the lock and waits for targets.
    case agentCopy
    /// The agent is on, so this copy sends the target to the agent's copy and ends.
    case handOver(OpenTarget)
    /// As `handOver`, but macOS may start a copy to deliver a click on a notification, so this copy waits for one first.
    case courier
    /// The agent is off, so this copy is the app until the agent is on.
    case directCopy(OpenTarget)

    public init(origin: LaunchOrigin, agentEnabled: Bool, target: OpenTarget) {
        if origin == .agent {
            self = .agentCopy
        } else if !agentEnabled {
            self = .directCopy(target)
        } else {
            self = target == .wake && origin == .launchServices ? .courier : .handOver(target)
        }
    }
}
