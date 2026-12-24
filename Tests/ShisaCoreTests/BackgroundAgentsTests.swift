import Darwin
import Foundation
import ShisaCore
import Testing

struct AgentError: Error {}

final class FakeAgent: BackgroundAgent {
    let label: String
    var state: AgentState
    let refusal: AgentState?
    var calls: [String] = []
    let registeredState: AgentState

    init(_ label: String, _ state: AgentState, refusal: AgentState? = nil, registeredState: AgentState = .enabled) {
        self.label = label
        self.state = state
        self.refusal = refusal
        self.registeredState = registeredState
    }

    func register() throws { try change("register", to: registeredState) }
    func unregister() throws { try change("unregister", to: .notRegistered) }

    private func change(_ call: String, to result: AgentState) throws {
        calls.append(call)
        if let refusal {
            state = refusal
            throw AgentError()
        }
        state = result
    }
}

@Suite struct BackgroundAgentsTests {
    @Test func registersBoth() {
        let daemon = FakeAgent("d", .notFound), app = FakeAgent("a", .notFound)
        let outcomes = BackgroundAgents(daemon: daemon, app: app).register()
        #expect(outcomes.succeeded)
        #expect(outcomes.all.map(\.state) == [.enabled, .enabled])
    }

    @Test func aSuccessfulCallThatStillNeedsApprovalReportsBothAgentResults() {
        let daemon = FakeAgent("d", .notFound)
        let app = FakeAgent("a", .notFound, registeredState: .requiresApproval)
        var reported: [BackgroundAgents.Outcome] = []
        let outcomes = BackgroundAgents(daemon: daemon, app: app).register { outcome in
            if outcome.label == "d" { #expect(app.calls.isEmpty) }
            reported.append(outcome)
        }
        #expect(reported == outcomes.all)
        #expect(outcomes.daemon.succeeded)
        #expect(outcomes.app.state == .requiresApproval)
        #expect(!outcomes.succeeded)
    }

    @Test(arguments: [AgentState.enabled, .requiresApproval])
    func startupRegistersOnlyTheMissingAgent(existingState: AgentState) {
        let daemon = FakeAgent("d", .notRegistered), app = FakeAgent("a", existingState)
        let outcomes = BackgroundAgents(daemon: daemon, app: app).registerMissing()
        #expect(outcomes.daemon.state == .enabled)
        #expect(outcomes.app.state == existingState)
        #expect(daemon.calls == ["register"])
        #expect(app.calls.isEmpty)
    }

    @Test func repairLeavesTheAppAgentRunning() {
        let daemon = FakeAgent("d", .enabled), app = FakeAgent("a", .enabled)
        let outcome = BackgroundAgents(daemon: daemon, app: app).restartDaemon()
        #expect(outcome.state == .enabled)
        #expect(daemon.calls == ["unregister", "register"])
        #expect(app.calls.isEmpty)
    }

    @Test(arguments: [AgentState.requiresApproval, .notRegistered])
    func aFailureOfOneAgentDoesNotStopTheOther(refusal: AgentState) {
        let daemon = FakeAgent("d", .notFound, refusal: refusal), app = FakeAgent("a", .notFound)
        let first = BackgroundAgents(daemon: daemon, app: app).register()
        #expect(!first.succeeded && !first.daemon.succeeded && first.app.succeeded)
        #expect(app.calls == ["register"])
        #expect(first.daemon.failure?.contains("Login Items") == (refusal == .requiresApproval))

        let second = BackgroundAgents(daemon: app, app: daemon).register()
        #expect(second.daemon.succeeded && !second.app.succeeded && !second.succeeded)
    }

    @Test func anAgentThatIsAlreadyEnabledCountsAsRegistered() {
        let outcomes = BackgroundAgents(daemon: FakeAgent("d", .enabled, refusal: .enabled), app: FakeAgent("a", .notFound)).register()
        #expect(outcomes.succeeded)
        #expect(outcomes.daemon.note != nil)
    }

    @Test func unregisterSucceedsForAnAgentThatWasNeverRegistered() {
        let daemon = FakeAgent("d", .enabled), app = FakeAgent("a", .notFound, refusal: .notFound)
        let outcomes = BackgroundAgents(daemon: daemon, app: app).unregister(startedByApp: false)
        #expect(outcomes.succeeded)
        #expect(daemon.state == .notRegistered)
    }

    @Test func unregisterReportsAnAgentThatStays() {
        let daemon = FakeAgent("d", .enabled, refusal: .enabled), app = FakeAgent("a", .enabled)
        let outcomes = BackgroundAgents(daemon: daemon, app: app).unregister(startedByApp: false)
        #expect(!outcomes.daemon.succeeded && outcomes.app.succeeded)
        let waiting = FakeAgent("a", .requiresApproval, refusal: .requiresApproval)
        #expect(!BackgroundAgents(daemon: FakeAgent("d", .enabled), app: waiting).unregister(startedByApp: false).succeeded)
    }

    @Test func anUninstallFromTheAppLeavesTheAppRunningUntilTheRootPart() {
        let daemon = FakeAgent("d", .enabled), app = FakeAgent("a", .enabled)
        let agents = BackgroundAgents(daemon: daemon, app: app)
        #expect(agents.unregister(startedByApp: true).succeeded)
        #expect(daemon.state == .notRegistered)
        #expect(app.calls.isEmpty)
        #expect(agents.unregisterApp().succeeded)
        #expect(app.state == .notRegistered)
    }

    @Test func theStateNamesAreThoseThatTheCLIReads() {
        #expect([AgentState.enabled, .requiresApproval, .notRegistered, .notFound, .unknown(9)].map(\.name)
            == ["enabled", "requiresApproval", "notRegistered", "notFound", "unknown(9)"])
    }

    @Test func ancestryFollowsTheParentsUpToLaunchd() {
        let parents: [pid_t: pid_t] = [30: 20, 20: 10, 10: 1]
        let paths: [pid_t: String] = [30: "/sudo", 10: "/App"]
        #expect(ProcessAncestry.executables(of: 30, parent: { parents[$0] }, path: { paths[$0] }) == ["/sudo", "/App"])
        #expect(ProcessAncestry.executables(of: 7, parent: { _ in 7 }, path: { _ in "/loop" }) == ["/loop"])
        #expect(ProcessAncestry.parent(getpid()) == getppid())
        #expect(ProcessAncestry.path(getppid()) == ProcessAncestry.executables().first)
    }
}

@Suite struct AppArgumentsTests {
    @Test func parsesEachArgument() {
        #expect(AppArguments([]) == .menuBar)
        #expect(AppArguments(["--window"]) == .window(part: nil))
        #expect(AppArguments(["--window", "activity"]) == .window(part: "activity"))
        #expect(AppArguments(["--setup"]) == .setup)
        #expect(AppArguments(["--unregister-agent"]) == .unregisterAgents)
        #expect(AppArguments(["--unregister-app"]) == .unregisterApp)
        #expect(AppArguments(["--window", "a", "b"]) == nil)
        #expect(AppArguments([AppArguments.removeInstall]) == .uninstallRoot)
        #expect(AppArguments(["--other"]) == nil)
    }
}
