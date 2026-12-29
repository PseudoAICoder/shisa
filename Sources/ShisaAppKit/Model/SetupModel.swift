import Foundation
import Observation
import ShisaClient
import ShisaCore

/// The steps of the setup assistant (Mac app spec 5.6).
public enum SetupStep: Int, CaseIterable, Identifiable, Sendable {
    case background = 1
    case fileSystem
    case vault
    case backups
    case notifications
    case ready

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .background: "Allow Shisa in the background"
        case .fileSystem: "Turn on \(BuildIdentity.current.fileSystemDisplayName)"
        case .vault: "Create the vault"
        case .backups: "Vault backups (optional)"
        case .notifications: "Notifications"
        case .ready: "Ready to protect"
        }
    }
}

/// What the assistant knows about the Mac and the vault.
public struct SetupFacts: Equatable, Sendable {
    public var daemonAgent: AgentState
    public var appAgent: AgentState
    public var state: AppState
    public var fileSystemProbe: FileSystemProbe.Result?
    public var keyMark: RecoveryKeyMark
    public var holdsKey: Bool
    public var doctor: DoctorReport?
    public var completedBackupStep: Bool

    public init(daemonAgent: AgentState = .notRegistered, appAgent: AgentState = .notRegistered, state: AppState = AppState(),
                fileSystemProbe: FileSystemProbe.Result? = nil,
                keyMark: RecoveryKeyMark = .unknown, holdsKey: Bool = false, doctor: DoctorReport? = nil,
                completedBackupStep: Bool = false) {
        self.daemonAgent = daemonAgent
        self.appAgent = appAgent
        self.state = state
        self.fileSystemProbe = fileSystemProbe
        self.keyMark = keyMark
        self.holdsKey = holdsKey
        self.doctor = doctor
        self.completedBackupStep = completedBackupStep
    }

    public func isDone(_ step: SetupStep) -> Bool {
        switch step {
        case .background: state.report != nil && appAgent == .enabled
        case .fileSystem: !state.fileSystemOff && (state.isMounted || fileSystemProbe == .on)
        case .vault: state.hasVault && keyMark == .stored && !holdsKey && state.isMounted && doctor?.failures == 0
        case .backups: completedBackupStep || state.setupFinished
        case .notifications: state.setupFinished
        case .ready: false
        }
    }

    /// The first step that is not done. A key on the screen comes before each other step.
    public var current: SetupStep {
        holdsKey ? .vault : SetupStep.allCases.first { !isDone($0) } ?? .ready
    }

    public var isComplete: Bool { current == .ready }

    public var backgroundNeedsApproval: Bool {
        daemonAgent == .requiresApproval || appAgent == .requiresApproval
    }

    public var backgroundNeedsRegistration: Bool {
        !backgroundNeedsApproval && (daemonAgent != .enabled || appAgent != .enabled)
    }

    public var vaultStep: VaultStep {
        if holdsKey { return .working }
        guard state.unreachable == nil, let vault = state.report?.vault else { return .waiting("Shisa waits for its daemon.") }
        switch vault.state {
        case .none: return .create
        case .starting: return .waiting("The daemon starts.")
        case .locked: return .waiting("The vault opens when you unlock the screen.")
        case .closed: return .blocked(state.problem ?? Problem(title: "the vault is closed", detail: vault.message ?? ""))
        case .open:
            if keyMark == .stored { return .checking }
            return .unconfirmedKey(madeHere: keyMark == .shown, canMakeNew: state.listFailure == nil && state.items.isEmpty && state.folders.isEmpty)
        }
    }
}

/// What the step "Create the vault" shows.
public enum VaultStep: Equatable, Sendable {
    case waiting(String)
    case blocked(Problem)
    case create
    case checking
    /// The app makes the vault, or shows its key.
    case working
    /// A vault exists, and nobody said that its recovery key is stored. `canMakeNew`: the vault has no entry, so a new
    /// vault loses nothing.
    case unconfirmedKey(madeHere: Bool, canMakeNew: Bool)

    /// Contract: `shisa init --replace-keys` for a vault with entries deletes its keys, so the app never sends it.
    public static let hasFilesText = "This vault has files. A new recovery key needs the CLI."
}

/// The parts of macOS that the assistant reads and changes.
@MainActor
public protocol SetupPlatform: AnyObject {
    var daemonAgent: AgentState { get }
    var appAgent: AgentState { get }
    func registerMissingAgents() -> [String]
    func restartDaemonAgent() -> String
    /// Tries if macOS mounts with the module, which it does only after the user turned it on (`FileSystemProbe`).
    func probeFileSystem() async -> FileSystemProbe.Result
}

@MainActor
@Observable
public final class SetupModel {
    public private(set) var facts: SetupFacts
    public private(set) var backgroundProblem: String?
    public private(set) var notificationPermission: NotificationPermission?
    public private(set) var isPreparingVault = false
    /// macOS shows its question for the notifications now.
    public private(set) var isAskingForNotifications = false
    public private(set) var registrationLines: [String] = []
    public let keyFlow: RecoveryKeyFlow
    public let checks: ChecksModel

    @ObservationIgnored private var backgroundDeadline: TimeInterval?
    @ObservationIgnored private var repairedDaemon = false
    @ObservationIgnored private let uptime: () -> TimeInterval
    @ObservationIgnored private var isCheckingModule = false
    @ObservationIgnored private var run = 0
    @ObservationIgnored private var setupDoctor: DoctorReport?
    @ObservationIgnored private let model: AppModel
    @ObservationIgnored private let poster: any NoticePoster
    @ObservationIgnored private let platform: any SetupPlatform

    public init(model: AppModel, keyFlow: RecoveryKeyFlow, checks: ChecksModel, poster: any NoticePoster, platform: any SetupPlatform,
                uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.model = model
        self.uptime = uptime
        self.keyFlow = keyFlow
        self.checks = checks
        self.poster = poster
        self.platform = platform
        facts = SetupFacts()
    }

    /// Reads each fact again, and runs the checks when only they are left. The assistant calls it when the app becomes
    /// active and while its window is open.
    public func refresh() async {
        let refreshRun = run
        if backgroundDeadline == nil && platform.daemonAgent == .enabled && platform.appAgent == .enabled {
            backgroundDeadline = uptime() + 20
        }
        await model.refresh()
        guard refreshRun == run, !Task.isCancelled else { return }
        readFacts()
        checkBackground()
        if facts.current == .fileSystem { _ = await checkFileSystem() }
        if facts.current == .vault && facts.vaultStep == .checking && facts.state.isMounted && setupDoctor == nil {
            await check()
        }
    }

    public func endRun() {
        run += 1
        facts.fileSystemProbe = nil
        setupDoctor = nil
        readFacts()
    }

    private func checkFileSystem() async -> Bool {
        guard !isCheckingModule else { return false }
        let probeRun = run
        isCheckingModule = true
        defer { isCheckingModule = false }
        let result = await platform.probeFileSystem()
        guard probeRun == run, !Task.isCancelled else { return false }
        facts.fileSystemProbe = result
        readFacts()
        return result == .on
    }

    private func readFacts() {
        let state = model.state
        let probe = state.fileSystemOff ? .off : facts.fileSystemProbe
        if !state.isMounted { setupDoctor = nil }
        facts = SetupFacts(
            daemonAgent: platform.daemonAgent, appAgent: platform.appAgent, state: state, fileSystemProbe: probe,
            keyMark: model.preferences.recoveryKeyMark, holdsKey: keyFlow.holdsKey, doctor: setupDoctor,
            completedBackupStep: model.preferences.completedBackupStep)
    }

    /// `shisa doctor`
    public func check() async {
        let checkRun = run
        await checks.run()
        await model.refresh()
        guard checkRun == run, !Task.isCancelled else { return }
        setupDoctor = checks.report
        readFacts()
    }

    private func checkBackground() {
        guard facts.current == .background, !facts.backgroundNeedsApproval, !facts.backgroundNeedsRegistration else {
            backgroundDeadline = nil
            backgroundProblem = nil
            return
        }
        guard let deadline = backgroundDeadline, uptime() >= deadline else { return }
        if repairedDaemon {
            backgroundProblem = facts.state.unreachable ?? "The Shisa daemon does not answer."
        } else {
            restartDaemon()
            readFacts()
        }
    }

    private func restartDaemon() {
        repairedDaemon = true
        backgroundDeadline = uptime() + 20
        registrationLines = [platform.restartDaemonAgent()]
    }

    public func retryBackground() async {
        backgroundProblem = nil
        if facts.backgroundNeedsRegistration {
            backgroundDeadline = nil
            registrationLines = platform.registerMissingAgents()
        } else if !facts.backgroundNeedsApproval {
            restartDaemon()
        }
        await refresh()
    }

    public func refreshNotificationPermission() async {
        guard !isAskingForNotifications else { return }
        let permission = await poster.permission()
        if !Task.isCancelled && !isAskingForNotifications { notificationPermission = permission }
    }

    public func allowNotifications() async {
        guard !isAskingForNotifications else { return }
        isAskingForNotifications = true
        notificationPermission = await poster.ask()
        isAskingForNotifications = false
    }

    func continueFromBackups() {
        guard facts.current == .backups else { return }
        model.preferences.completedBackupStep = true
        readFacts()
    }

    public func continueFromNotifications() {
        guard facts.current == .notifications, !isAskingForNotifications else { return }
        model.finishSetup()
        readFacts()
    }

    /// `shisa init`. With `again`, the vault has no entry and gets new keys; the daemon asks for Touch ID first.
    public func createVault(again: Bool = false) async {
        if again {
            guard facts.vaultStep == .unconfirmedKey(madeHere: facts.keyMark == .shown, canMakeNew: true) else { return }
        } else {
            guard facts.current == .vault, facts.vaultStep == .create, !isPreparingVault else { return }
            isPreparingVault = true
            let available = await checkFileSystem()
            isPreparingVault = false
            guard available, facts.current == .vault, facts.vaultStep == .create else { return }
        }
        facts.holdsKey = true
        await keyFlow.create(again: again)
        await refresh()
    }

    public func confirmKey(lastGroup: String) async {
        if keyFlow.confirm(lastGroup: lastGroup) { await refresh() }
    }

    public func keyIsStored() async {
        keyFlow.markStored()
        await refresh()
    }

    public func abandonKey() async {
        keyFlow.abandon()
        await model.refresh()
        readFacts()
    }
}
