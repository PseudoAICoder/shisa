import Foundation
import Observation
import ShisaClient
import ShisaCore

/// Keeps `AppState` up to date from the daemon's report, its list and its events.
@MainActor
@Observable
public final class AppModel {
    public private(set) var state: AppState
    /// A preference of the user. It is off at first, and a change works at once.
    public var showsMenuBarIcon: Bool {
        didSet {
            preferences.showsMenuBarIcon = showsMenuBarIcon
            changed()
        }
    }

    @ObservationIgnored public let client: VaultClient
    @ObservationIgnored public let preferences: AppPreferences
    @ObservationIgnored private let clock: @Sendable () -> Date
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var refreshAgain = false
    @ObservationIgnored private(set) var protocolIncompatible = false
    @ObservationIgnored public var changed: () -> Void = {}

    private struct Answer: Sendable {
        var report: StatusReport?
        var list: ListSnapshot?
        var listFailure: String?
        var failure: String?
        var protocolIncompatible = false
    }

    public init(client: VaultClient, preferences: AppPreferences, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.client = client
        self.preferences = preferences
        self.clock = clock
        showsMenuBarIcon = preferences.showsMenuBarIcon
        state = AppState(setupFinished: preferences.setupFinished, now: clock())
    }

    /// What the menu bar shows, or nil when the user wants no icon there. A problem or an open setup does not change that.
    public var menuBarIcon: IconState? { showsMenuBarIcon ? state.icon : nil }

    /// Asks the daemon for its state. Calls that come while one runs make one more run, so the last answer is never older
    /// than the last call.
    public func refresh() async {
        if let refreshing {
            refreshAgain = true
            return await refreshing.value
        }
        let task = Task {
            repeat {
                refreshAgain = false
                apply(await Self.ask(client))
            } while refreshAgain
            refreshing = nil
        }
        refreshing = task
        await task.value
    }

    private static func ask(_ client: VaultClient) async -> Answer {
        await OffMain.value {
            do {
                let report = try client.daemonReport(timeout: 2)
                guard report.vault.state == .open else { return Answer(report: report) }
                do {
                    return Answer(report: report, list: try client.list(timeout: 2).value)
                } catch {
                    return Answer(report: report, listFailure: ActionRunner.message(error))
                }
            } catch ClientError.unsupportedVersion(let message) {
                return Answer(failure: message, protocolIncompatible: true)
            } catch {
                return Answer(failure: ActionRunner.message(error))
            }
        }
    }

    private func apply(_ answer: Answer) {
        protocolIncompatible = answer.protocolIncompatible
        var next = state
        next.now = clock()
        next.unreachable = answer.failure
        next.report = answer.report
        next.listFailure = answer.listFailure
        if answer.listFailure == nil {
            next.items = answer.list?.catalog.items ?? []
            next.folders = answer.list?.catalog.folders ?? []
            next.missingFolders = answer.list?.missingFolders ?? []
        }
        if let report = answer.report {
            next.fileSystemOff = report.fileSystemOff
            next.unmountedSince = report.vault.state == .open && !report.mounted ? next.unmountedSince ?? next.now : nil
            if report.vault.state == .none { forgetVault() }
        }
        next.setupFinished = preferences.setupFinished
        state = next
        changed()
    }

    private func forgetVault() {
        preferences.setupFinished = false
        preferences.completedBackupStep = false
        if preferences.recoveryKeyMark == .stored { preferences.recoveryKeyMark = .unknown }
    }

    public func finishSetup() {
        preferences.setupFinished = true
        state.setupFinished = true
        changed()
    }

    public func tick() {
        state.now = clock()
        changed()
    }
}
