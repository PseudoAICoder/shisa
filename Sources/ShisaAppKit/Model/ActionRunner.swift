import Foundation
import Observation
import ShisaClient

/// What an action did: the lines that the CLI prints for it, or its error.
public struct ActionOutcome: Equatable, Identifiable, Sendable {
    public let id = UUID()
    public var action: AppAction
    public var title: String
    public var lines: [String]
    public var failed: Bool

    /// How long the window shows the result by itself: long enough to read it. A failure stays until the user closes it.
    public var showTime: Duration? {
        failed ? nil : .seconds(5 + 2 * max(0, lines.count - 1))
    }

    public static func == (a: ActionOutcome, b: ActionOutcome) -> Bool {
        (a.action, a.title, a.lines, a.failed) == (b.action, b.title, b.lines, b.failed)
    }
}

/// Runs the actions of the app, one at a time, and keeps the result of the last one for the window to show.
@MainActor
@Observable
public final class ActionRunner {
    public struct Running: Equatable, Sendable {
        public var action: AppAction
        public var title: String
    }

    public private(set) var running: Running?
    public var outcome: ActionOutcome? {
        didSet { closeOutcomeLater() }
    }
    /// The pointer is on the result, so it stays.
    @ObservationIgnored public var isOutcomePointedAt = false {
        didSet { if isOutcomePointedAt != oldValue { closeOutcomeLater() } }
    }
    @ObservationIgnored private let finished: () async -> Void
    @ObservationIgnored private let wait: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var closing: Task<Void, Never>?

    public init(finished: @escaping () async -> Void = {}, wait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.finished = finished
        self.wait = wait
    }

    private func closeOutcomeLater() {
        closing?.cancel()
        closing = nil
        guard let time = outcome?.showTime, !isOutcomePointedAt else { return }
        closing = Task { [weak self, wait] in
            guard (try? await wait(time)) != nil, !Task.isCancelled else { return }
            self?.outcome = nil
        }
    }

    public var isBusy: Bool { running != nil }

    /// Runs `work`, which blocks, away from the main actor. Returns false when it failed or when another action runs.
    @discardableResult
    public func run(_ action: AppAction, _ title: String, _ work: @escaping @Sendable () throws -> [String]) async -> Bool {
        guard running == nil else { return false }
        running = Running(action: action, title: title)
        outcome = nil
        let result: ActionOutcome
        do {
            let lines = try await OffMain.run(work)
            result = ActionOutcome(action: action, title: title, lines: lines, failed: false)
        } catch {
            result = ActionOutcome(action: action, title: title, lines: [Self.message(error)], failed: true)
        }
        outcome = result
        running = nil
        await finished()
        return !result.failed
    }

    public nonisolated static func message(_ error: any Error) -> String {
        (error as? ClientError)?.message ?? error.localizedDescription
    }
}

extension AppAction {
    /// The daemon asks for Touch ID before this action, when there is something to change.
    public var asksForTouchID: Bool {
        switch self {
        case .createVaultAgain, .uninstall, .protectFile, .protectFolder, .approveFile, .approveGroup, .replaceContent, .editGroups, .addToGroup, .removeFromGroup,
             .unprotectFile, .unprotectFolder, .deleteGroup, .deleteFile, .restoreFile, .purgeFile, .purgeOldVersions, .unlockGroupTogether, .unlockGroupSeparately:
            true
        case .showState, .showGrants, .lockNow, .openWindow, .finishSetup, .checkForUpdates, .quit, .runChecks, .openSettingsPane, .showActivity,
             .showAbout, .allowBackgroundItems, .turnOnFileSystem, .allowNotifications, .createVault, .checkAgain, .showFiles, .revealInFinder,
             .copyCLICommand, .showGroups, .chooseMenuBarIcon:
            false
        }
    }
}
