import Foundation
import Observation
import ShisaClient

/// The state of the updates for the Overview part, and the rule when an update must wait (Mac app spec 5.13).
@MainActor
@Observable
public final class UpdateModel {
    public static let holdPause: Duration = .seconds(60)

    public private(set) var lastCheck: Date?
    public private(set) var result: String?
    /// Why the app does not look for updates, or nil when it does.
    public private(set) var offReason: String?
    /// Why an update waits now.
    public private(set) var waitsFor: [String] = []

    @ObservationIgnored private let preferences: AppPreferences
    @ObservationIgnored private let readLastCheck: () -> Date?
    @ObservationIgnored private let readHoldReasons: @Sendable () -> [String]
    @ObservationIgnored private let holdsKey: () -> Bool
    @ObservationIgnored private let wait: @Sendable (Duration) async -> Void

    public init(preferences: AppPreferences, holdsKey: @escaping () -> Bool = { false },
                readLastCheck: @escaping () -> Date? = { AutomaticUpdates.lastCheck() },
                readHoldReasons: @escaping @Sendable () -> [String] = { HoldReasons.current() },
                wait: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.preferences = preferences
        self.holdsKey = holdsKey
        self.readLastCheck = readLastCheck
        self.readHoldReasons = readHoldReasons
        self.wait = wait
        result = preferences.lastUpdateResult
        lastCheck = readLastCheck()
    }

    public func refresh() {
        lastCheck = readLastCheck()
    }

    public func checksAre(offBecause reason: String?) {
        offReason = reason
    }

    /// Keeps the result of a check, also for the next start of the app.
    public func finishedCheck(_ text: String) {
        result = text
        preferences.lastUpdateResult = text
        refresh()
    }

    /// The reasons why an update must not start, from the last report of the daemon.
    public func reasonsToWait(_ state: AppState) -> [String] {
        (state.report?.holdReasons ?? []) + keyReasons
    }

    private var keyReasons: [String] { holdsKey() ? ["the recovery key of the new vault is on the screen"] : [] }

    /// Returns when nothing stands against an update. It asks the daemon each time, because a reason can come at any time.
    public func waitUntilFree() async {
        while true {
            let read = readHoldReasons
            waitsFor = await OffMain.value { read() } + keyReasons
            guard !waitsFor.isEmpty else { return }
            await wait(Self.holdPause)
        }
    }
}
