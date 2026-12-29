import Foundation
import ShisaCore

/// What the app knows about the recovery key of the vault. It never has the key itself.
public enum RecoveryKeyMark: String, Sendable {
    /// The app did not make this vault, and the user did not say that the key is stored.
    case unknown
    /// The app asked for a new vault, and the user did not confirm the key yet.
    case shown
    case stored
}

/// What the app keeps between starts. Nothing here is a secret.
@MainActor
public final class AppPreferences {
    private enum Key: String {
        case recoveryKeyMark = "RecoveryKeyMark"
        case setupFinished = "SetupFinished"
        case completedBackupStep = "CompletedBackupStep"
        case showsMenuBarIcon = "ShowsMenuBarIcon"
        case eventCursor = "EventCursorV6"
        case lastUpdateResult = "LastUpdateResult"
        case vaultSettingsNeedApply = "VaultSettingsNeedApply"
    }

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var recoveryKeyMark: RecoveryKeyMark {
        get { defaults.string(forKey: Key.recoveryKeyMark.rawValue).flatMap(RecoveryKeyMark.init) ?? .unknown }
        set { defaults.set(newValue.rawValue, forKey: Key.recoveryKeyMark.rawValue) }
    }

    /// The setup was complete one time. A check that fails later is a problem, not an open setup step.
    public var setupFinished: Bool {
        get { defaults.bool(forKey: Key.setupFinished.rawValue) }
        set { defaults.set(newValue, forKey: Key.setupFinished.rawValue) }
    }

    var completedBackupStep: Bool {
        get { defaults.bool(forKey: Key.completedBackupStep.rawValue) }
        set { defaults.set(newValue, forKey: Key.completedBackupStep.rawValue) }
    }

    /// Off until the user turns it on.
    public var showsMenuBarIcon: Bool {
        get { defaults.bool(forKey: Key.showsMenuBarIcon.rawValue) }
        set { defaults.set(newValue, forKey: Key.showsMenuBarIcon.rawValue) }
    }

    public func lastEvent(for installation: UUID) -> Int {
        guard let cursor = defaults.dictionary(forKey: Key.eventCursor.rawValue),
              cursor["installation"] as? String == installation.uuidString,
              let id = cursor["id"] as? Int,
              (1...Event.maximumID).contains(id)
        else { return 0 }
        return id
    }

    public func saveLastEvent(_ id: Int, for installation: UUID) {
        defaults.set(["installation": installation.uuidString, "id": id], forKey: Key.eventCursor.rawValue)
    }

    var vaultSettingsNeedApply: Bool {
        get { defaults.bool(forKey: Key.vaultSettingsNeedApply.rawValue) }
        set { defaults.set(newValue, forKey: Key.vaultSettingsNeedApply.rawValue) }
    }

    public var lastUpdateResult: String? {
        get { defaults.string(forKey: Key.lastUpdateResult.rawValue) }
        set { defaults.set(newValue, forKey: Key.lastUpdateResult.rawValue) }
    }
}
