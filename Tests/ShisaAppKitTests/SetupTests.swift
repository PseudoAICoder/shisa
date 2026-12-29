import AppKit
import Foundation
import ShisaClient
import ShisaCore
import Testing
@testable import ShisaAppKit

@Suite struct SetupFactsTests {
    let open = AppState(report: .sample(), now: Sample.now)
    let noVault = AppState(report: .sample(.none, mounted: false), now: Sample.now)
    let passed = DoctorReport(checks: [DoctorCheck(.mount, status: .pass, detail: "")])
    let failed = DoctorReport(checks: [DoctorCheck(.mount, status: .fail, detail: "")])

    func facts(_ state: AppState, agents: AgentState = .enabled, confirmed: Bool = true,
               mark: RecoveryKeyMark = .unknown, holdsKey: Bool = false, doctor: DoctorReport? = nil,
               completedBackupStep: Bool = false) -> SetupFacts {
        SetupFacts(daemonAgent: agents, appAgent: agents, state: state, fileSystemProbe: confirmed ? .on : nil,
                   keyMark: mark, holdsKey: holdsKey, doctor: doctor, completedBackupStep: completedBackupStep)
    }

    @Test func theStepsComeInOrder() {
        #expect(facts(noVault, agents: .requiresApproval).current == .background)
        #expect(facts(noVault, confirmed: false).current == .fileSystem)
        #expect(facts(noVault).current == .vault)
        #expect(facts(open, mark: .stored).vaultStep == .checking)
        #expect(facts(open, mark: .stored, doctor: failed).current == .vault)
        #expect(facts(open, mark: .stored, doctor: passed).current == .backups)
        #expect(facts(open, mark: .stored, doctor: passed, completedBackupStep: true).current == .notifications)
        var finished = open
        finished.setupFinished = true
        #expect(facts(finished, mark: .stored, doctor: passed).current == .ready)
    }

    @Test func aMountedVaultProvesTheFileSystem() {
        #expect(facts(open, confirmed: false).isDone(.fileSystem))
        var off = noVault
        off.fileSystemOff = true
        #expect(!facts(off).isDone(.fileSystem), "the daemon said that macOS turned it off")
        var mounted = open
        mounted.fileSystemOff = true
        #expect(!facts(mounted).isDone(.fileSystem), "a mounted vault does not prove it when the daemon says that it is off")
    }

    @Test func theKeyOnTheScreenComesFirst() {
        #expect(facts(open, agents: .requiresApproval, holdsKey: true).current == .vault)
    }

    @Test func anUnconfirmedKeyGivesANewVaultOnlyForAnEmptyOne() {
        #expect(facts(noVault).vaultStep == .create)
        #expect(facts(open, mark: .shown).vaultStep == .unconfirmedKey(madeHere: true, canMakeNew: true))
        var full = open
        full.items = [Sample.item("~/a", id: "a", state: .deleted)]
        #expect(facts(full).vaultStep == .unconfirmedKey(madeHere: false, canMakeNew: false))
    }

    @Test func anAgentThatIsNotThereMustBeRegistered() {
        #expect(facts(noVault, agents: .notRegistered).backgroundNeedsRegistration)
        #expect(!facts(noVault, agents: .requiresApproval).backgroundNeedsRegistration)
    }
}

@MainActor
@Suite struct SetupModelTests {
    func newVault() -> FakeDaemon {
        FakeDaemon(.sample(.none, mounted: false)) { _ in .initialized(recoveryKey: Sample.key) }
    }

    @Test func aListThatFailsIsNoEmptyVault() async {
        let fixture = Fixture(FakeDaemon(catalog: Catalog(items: [Sample.item("~/a", id: "a")])))
        fixture.preferences.setupFinished = true
        let model = fixture.core.model
        await model.refresh()
        fixture.daemon.change { $0.listFails = true }
        await model.refresh()
        #expect(model.state.items.count == 1, "the last good list stays")
        #expect(model.state.icon == .problem)
        fixture.daemon.change { $0.listFails = false }
        await model.refresh()
        #expect(model.state.problem == nil)
        let first = Fixture(FakeDaemon())
        first.daemon.change { $0.listFails = true }
        await first.core.model.refresh()
        #expect(SetupFacts(state: first.core.model.state, keyMark: .shown).vaultStep == .unconfirmedKey(madeHere: true, canMakeNew: false))
    }

    @Test func aClosedWindowEndsTheTasksOfItsView() async {
        _ = NSApplication.shared
        let fixture = Fixture(newVault())
        let window = HostedWindow.make(SetupView(core: fixture.core), title: "Set Up Shisa", resizable: false)
        window.orderFront(nil)
        await wait { fixture.platform.mountTests > 0 }
        #expect(fixture.platform.mountTests > 0)
        window.performClose(nil)
        #expect(!window.isVisible && window.contentViewController == nil)
        try? await Task.sleep(for: .milliseconds(300))
        let tests = fixture.platform.mountTests
        try? await Task.sleep(for: .seconds(5))
        #expect(fixture.platform.mountTests == tests)
    }

    @Test func anActiveAppWithNoAssistantReadsOnlyTheState() async {
        let fixture = Fixture(newVault())
        await fixture.core.becameActive(setupIsOpen: false)
        #expect(fixture.core.model.state.report != nil)
        #expect(fixture.platform.mountTests == 0)
        await fixture.core.becameActive(setupIsOpen: true)
        #expect(fixture.platform.mountTests == 1)
        let finished = Fixture()
        finished.preferences.setupFinished = true
        finished.preferences.recoveryKeyMark = .stored
        await finished.core.becameActive(setupIsOpen: false)
        #expect(finished.core.checks.report == nil, "the checks do not run")
    }

    @Test func anEnabledDaemonMustRespondAndIsRepairedOnlyOnce() async {
        let fixture = Fixture(newVault())
        let core = fixture.core
        var now: TimeInterval = 0
        let setup = SetupModel(model: core.model, keyFlow: core.setup.keyFlow, checks: core.checks, poster: fixture.poster,
                               platform: fixture.platform, uptime: { now })
        fixture.daemon.change { $0.unreachable = true }
        await setup.refresh()
        #expect(setup.facts.current == .background)
        now = 19
        await setup.refresh()
        #expect(fixture.platform.daemonRestarts == 0)
        now = 20
        await setup.refresh()
        #expect(fixture.platform.daemonRestarts == 1)
        #expect(setup.backgroundProblem == nil)
        now = 40
        await setup.refresh()
        #expect(fixture.platform.daemonRestarts == 1)
        #expect(setup.backgroundProblem != nil)
        await setup.retryBackground()
        #expect(fixture.platform.daemonRestarts == 2)
        fixture.daemon.change { $0.unreachable = false }
        await setup.refresh()
        #expect(setup.facts.current == .fileSystem)
        #expect(setup.backgroundProblem == nil)
    }

    @Test func approvalDoesNotRestartEitherAgent() async {
        let fixture = Fixture(newVault())
        fixture.platform.appAgent = .requiresApproval
        fixture.daemon.change { $0.unreachable = true }
        let setup = fixture.setup
        await setup.refresh()
        await setup.retryBackground()
        #expect(setup.facts.current == .background)
        #expect(setup.facts.backgroundNeedsApproval)
        #expect(fixture.platform.registrations == 0)
        #expect(fixture.platform.daemonRestarts == 0)
    }

    @Test func theWholeSetup() async {
        let fixture = Fixture(newVault(), permission: .notAsked)
        let setup = fixture.setup
        await setup.refresh()
        #expect(setup.facts.current == .fileSystem)
        fixture.platform.fileSystemProbe = .on
        await setup.refresh()
        #expect(setup.facts.current == .vault, "no click is necessary")
        await setup.refresh()
        #expect(fixture.platform.mountTests == 2, "no test mount after the step is done")
        await setup.createVault()
        #expect(setup.keyFlow.key?.text == Sample.key)
        #expect(fixture.preferences.recoveryKeyMark == .shown)
        fixture.daemon.change { $0.report = .sample() }
        await setup.refresh()
        #expect(setup.facts.current == .vault, "the key is still on the screen")
        await setup.confirmKey(lastGroup: "AAAA")
        #expect(setup.keyFlow.confirmationFailed)
        #expect(!setup.facts.isComplete)
        await setup.confirmKey(lastGroup: " np ")
        #expect(setup.keyFlow.key == nil)
        #expect(setup.facts.current == .backups, "the checks ran by themselves")
        setup.continueFromNotifications()
        #expect(setup.facts.current == .backups)
        setup.continueFromBackups()
        #expect(setup.facts.current == .notifications)
        setup.endRun()
        await setup.refresh()
        #expect(setup.facts.current == .notifications, "the backup choice persists when the assistant reopens")
        #expect(!fixture.preferences.setupFinished)
        await setup.refreshNotificationPermission()
        #expect(setup.notificationPermission == .notAsked)
        setup.continueFromNotifications()
        #expect(setup.facts.current == .ready)
        #expect(fixture.preferences.setupFinished)
        setup.endRun()
        await setup.refresh()
        #expect(setup.facts.current == .ready)
        #expect(!fixture.core.model.showsMenuBarIcon, "off is selected at first")
        fixture.core.model.showsMenuBarIcon = true
        #expect(fixture.preferences.showsMenuBarIcon)
        #expect(fixture.daemon.changes == [.initialize(replaceKeys: false)])
    }

    @Test func reopeningTheAssistantNeedsFreshProof() async {
        let fixture = Fixture(newVault())
        fixture.defaults.set(true, forKey: "FileSystemSeenOn")
        fixture.platform.fileSystemProbe = .on
        await fixture.setup.refresh()
        #expect(fixture.setup.facts.current == .vault)

        fixture.setup.endRun()
        fixture.platform.fileSystemProbe = .unknown("mount: unexpected error")
        await fixture.setup.refresh()
        #expect(fixture.setup.facts.current == .fileSystem)
        #expect(fixture.setup.facts.fileSystemProbe == .unknown("mount: unexpected error"))
    }

    @Test func theSwitchCanGoOffBeforeTheVaultIsCreated() async {
        let fixture = Fixture(newVault())
        fixture.platform.fileSystemProbe = .on
        await fixture.setup.refresh()
        #expect(fixture.setup.facts.current == .vault)

        fixture.platform.fileSystemProbe = .off
        await fixture.setup.createVault()
        #expect(fixture.setup.facts.current == .fileSystem)
        #expect(fixture.daemon.changes.isEmpty)
    }

    @Test func aCheckFromBeforeTheVaultDoesNotCount() async {
        let fixture = Fixture(newVault())
        let setup = fixture.setup
        fixture.platform.fileSystemProbe = .on
        let good = fixture.doctor.report.withLock { $0 }
        fixture.doctor.report.withLock { $0 = DoctorReport(checks: [DoctorCheck(.mount, status: .fail, detail: "no vault")]) }
        await fixture.core.checks.run()
        fixture.doctor.report.withLock { $0 = good }
        await setup.refresh()
        await setup.createVault()
        fixture.daemon.change { $0.report = .sample() }
        await setup.confirmKey(lastGroup: "NP")
        #expect(setup.facts.doctor == good)
        #expect(setup.facts.current == .backups)
    }

    @Test func aClosedWindowWithTheKeyOffersANewVault() async {
        let fixture = Fixture(newVault())
        let setup = fixture.setup
        fixture.platform.fileSystemProbe = .on
        await setup.refresh()
        await setup.createVault()
        fixture.daemon.change { $0.report = .sample() }
        await setup.abandonKey()
        #expect(setup.keyFlow.key == nil)
        #expect(setup.facts.vaultStep == .unconfirmedKey(madeHere: true, canMakeNew: true))
        await setup.createVault(again: true)
        #expect(fixture.daemon.changes == [.initialize(replaceKeys: false), .initialize(replaceKeys: true)])
    }

    @Test func aVaultWithEntriesNeverGetsNewKeys() async {
        let fixture = Fixture(FakeDaemon(catalog: Catalog(items: [Sample.item("~/a", id: "a")])))
        fixture.preferences.recoveryKeyMark = .shown
        await fixture.setup.refresh()
        await fixture.setup.createVault(again: true)
        #expect(fixture.daemon.changes.isEmpty)
    }

    @Test func aVaultThatIsGoneOpensTheSetupAgain() async {
        let fixture = Fixture(newVault())
        fixture.preferences.setupFinished = true
        fixture.preferences.completedBackupStep = true
        fixture.preferences.recoveryKeyMark = .stored
        await fixture.core.model.refresh()
        #expect(!fixture.core.model.state.setupFinished)
        #expect(!fixture.preferences.completedBackupStep)
        #expect(fixture.preferences.recoveryKeyMark == .unknown)
    }
}

@MainActor
@Suite struct RecoveryKeyFlowTests {
    func flow(_ fixture: Fixture, gate: Gate = Gate()) async -> RecoveryKeyFlow {
        let flow = RecoveryKeyFlow(client: fixture.daemon.client(), preferences: fixture.preferences, pasteboard: fixture.pasteboard, wait: { _ in await gate.pass() })
        await flow.create(again: false)
        return flow
    }

    func fixture() -> Fixture { Fixture(FakeDaemon { _ in .initialized(recoveryKey: Sample.key) }) }

    @Test func theKeyIsShownInGroups() {
        #expect(RecoveryKeyText(Sample.key).groups == ["SHRK-2-", "ABCD", "EFGH", "JKLM", "NP"])
        #expect(RecoveryKeyText(Sample.key).groups.joined() == Sample.key)
    }

    @Test func thePasteboardIsClearedAfterAMinute() async {
        let fixture = fixture(), gate = Gate()
        let flow = await flow(fixture, gate: gate)
        flow.copy()
        #expect(fixture.pasteboard.text == Sample.key)
        await gate.open()
        await wait { !flow.isOnPasteboard }
        #expect(fixture.pasteboard.text == nil)
    }

    @Test func aLaterCopyOfTheUserStays() async {
        let fixture = fixture()
        let flow = await flow(fixture)
        flow.copy()
        _ = fixture.pasteboard.copyConcealed("the user's text")
        flow.clearPasteboard()
        #expect(fixture.pasteboard.text == "the user's text")
    }

    @Test func thePreferencesNeverHoldTheKey() async {
        let fixture = fixture()
        let flow = await flow(fixture)
        #expect(flow.holdsKey)
        flow.confirm(lastGroup: "NP")
        #expect(!flow.holdsKey)
        let stored = fixture.defaults.dictionaryRepresentation().values.map { "\($0)" }
        #expect(!stored.contains { $0.contains("ABCDEFGH") })
    }

    @Test func aFailedVaultKeepsTheMarkAndShowsTheError() async {
        let fixture = Fixture(FakeDaemon { _ in .error(code: .failure, message: "no Secure Enclave") })
        let flow = await flow(fixture)
        #expect(!flow.holdsKey)
        #expect(flow.failure == "no Secure Enclave")
        #expect(fixture.preferences.recoveryKeyMark == .unknown)
    }
}
