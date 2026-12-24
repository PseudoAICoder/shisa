import Foundation
import ServiceManagement
import ShisaCore

struct ServiceAgent: BackgroundAgent {
    let label: String
    let service: SMAppService

    init(label: String, plistName: String) {
        self.label = label
        service = SMAppService.agent(plistName: plistName)
    }

    var state: AgentState {
        switch service.status {
        case .notRegistered: .notRegistered
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notFound: .notFound
        @unknown default: .unknown(service.status.rawValue)
        }
    }

    func register() throws { try service.register() }
    func unregister() throws { try service.unregister() }
}

extension BackgroundAgents {
    static func bundled(_ identity: BuildIdentity = .current) -> BackgroundAgents {
        BackgroundAgents(
            daemon: ServiceAgent(label: identity.daemon, plistName: identity.agentPlistName),
            app: ServiceAgent(label: identity.appAgent, plistName: identity.appAgentPlistName))
    }
}

func report(_ outcomes: BackgroundAgents.Outcomes) {
    outcomes.all.forEach(report)
}

func report(_ outcome: BackgroundAgents.Outcome) {
    if let failure = outcome.failure {
        FileHandle.standardError.write(Data("shisa-app: \(outcome.label): \(failure) (status \(outcome.state.name))\n".utf8))
    } else {
        print("\(outcome.label): \(outcome.state.name)\(outcome.note.map { ", \($0)" } ?? "")")
    }
}

func startedByApp() -> Bool {
    guard let own = ProcessAncestry.path(getpid()) else { return false }
    return ProcessAncestry.executables().contains(own)
}
