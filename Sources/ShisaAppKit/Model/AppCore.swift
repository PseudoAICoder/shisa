import Foundation
import Observation
import ShisaClient
import ShisaCore

/// What the views need from AppKit and macOS.
@MainActor
public protocol AppPlatform: SetupPlatform {
    func openSettings(_ pane: SettingsPane)
    func copy(_ text: String)
    func openGuide()
    func open(_ url: URL)
    /// Shows a dialog for one file or one folder, also for hidden ones, and does not follow links.
    func chooseFile(title: String, button: String, folders: Bool) async -> URL?
    var iCloudDriveFolder: URL? { get }
    func isInICloudDrive(_ folder: URL) -> Bool
    func chooseBackupFolder(startingAt folder: URL?) async -> URL?
    func openICloudSettings()
    func reveal(_ url: URL)
    func openWindow(_ part: WindowPart)
    func openSetup()
    func closeSetup()
    func checkForUpdates()
    func quit()
}

/// The version of the running app, for the About part.
public struct AppVersion: Equatable, Sendable {
    public var version: String
    public var build: String
    public var epoch: String

    public init(version: String, build: String, epoch: String) {
        self.version = version
        self.build = build
        self.epoch = epoch
    }

    public init(info: [String: Any]) {
        func text(_ key: String) -> String { info[key] as? String ?? "-" }
        self.init(version: text("CFBundleShortVersionString"), build: text("CFBundleVersion"), epoch: text("ShisaSecurityEpoch"))
    }

    public static let signer = BuildIdentity.current.signerName
    public static let project = URL(string: "https://github.com/PseudoAICoder/shisa")!
}

/// The models of the app, and what the windows show now.
@MainActor
@Observable
public final class AppCore {
    public let model: AppModel
    public let actions: ActionRunner
    public let checks: ChecksModel
    public let updates: UpdateModel
    public let setup: SetupModel
    public let activity: ActivityModel
    public let files: FilesModel
    public let uninstall: UninstallModel
    let settings: SettingsModel
    let backups: BackupSettingsModel
    public let version: AppVersion
    public var part: WindowPart = .overview
    /// The check that the user came for, from a notification.
    public var highlightedCheck: CheckID?
    public var showsUninstall = false
    @ObservationIgnored public let platform: any AppPlatform

    public init(client: VaultClient, preferences: AppPreferences, poster: any NoticePoster, pasteboard: any KeyPasteboard, platform: any AppPlatform,
                version: AppVersion, readChecks: (@Sendable () -> DoctorReport)? = nil, uninstall: UninstallModel,
                makeUpdates: (AppPreferences, RecoveryKeyFlow) -> UpdateModel = { preferences, flow in
                    UpdateModel(preferences: preferences, holdsKey: { flow.holdsKey })
                }) {
        let model = AppModel(client: client, preferences: preferences)
        let keyFlow = RecoveryKeyFlow(client: client, preferences: preferences, pasteboard: pasteboard)
        let checks = ChecksModel(read: readChecks ?? { client.doctor() })
        self.model = model
        self.checks = checks
        self.uninstall = uninstall
        self.version = version
        self.platform = platform
        settings = SettingsModel(client: client, preferences: preferences)
        backups = BackupSettingsModel(client: client)
        let actions = ActionRunner(finished: { await model.refresh() })
        self.actions = actions
        files = FilesModel(model: model, actions: actions, platform: platform)
        updates = makeUpdates(preferences, keyFlow)
        setup = SetupModel(model: model, keyFlow: keyFlow, checks: checks, poster: poster, platform: platform)
        activity = ActivityModel(client: client, state: { model.state })
    }

    /// False while this copy of the app has the recovery key, runs an action or shows an uninstall that started. Another copy
    /// must not take its place then.
    public var canGiveItsPlace: Bool {
        !setup.keyFlow.holdsKey && !actions.isBusy && !settings.isBusy && !backups.isWorking && uninstall.phase == .explain
    }

    /// Reads the state again. The facts of the setup can need a test mount or the checks, so only an open assistant reads them.
    public func becameActive(setupIsOpen: Bool) async {
        if setupIsOpen { await setup.refresh() } else { await model.refresh() }
    }

    /// `shisa lock`. It does not wait for another action, because it takes rights away.
    public func lockNow() async {
        let client = model.client
        let runner = actions.isBusy ? ActionRunner(finished: { [model] in await model.refresh() }) : actions
        await runner.run(.lockNow, "Lock Now") { try client.lock().lines }
        if runner !== actions { actions.outcome = runner.outcome }
    }

    public func show(_ part: WindowPart, check: String? = nil) {
        self.part = part
        highlightedCheck = check.flatMap(CheckID.init(rawValue:))
    }
}
