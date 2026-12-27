import Foundation
import Observation
import ShisaClient
import ShisaCore

enum SettingsDuration: CaseIterable {
    case window
    case hold
    case openQueue
    case denyCooloff
    case maxApprove
    case maxLease
    case linkCheck

    var field: WritableKeyPath<Config, Int> {
        switch self {
        case .window: \.windowSeconds
        case .hold: \.holdSeconds
        case .openQueue: \.openQueueSeconds
        case .denyCooloff: \.denyCooloffSeconds
        case .maxApprove: \.maxApproveSeconds
        case .maxLease: \.maxLeaseSeconds
        case .linkCheck: \.linkCheckSeconds
        }
    }

    var maximum: Int {
        switch self {
        case .window: Config.maxWindowSeconds
        case .hold: Config.maxHoldSeconds
        case .openQueue: Config.maxOpenQueueSeconds
        case .denyCooloff: Config.maxDenyCooloffSeconds
        case .maxApprove, .maxLease: Config.maxCapSeconds
        case .linkCheck: Config.maxLinkCheckSeconds
        }
    }

    func timeBreakdown(_ text: String) -> String? {
        guard self == .maxApprove || self == .maxLease, let value = seconds(text) else { return nil }
        return "\(value / 3600)h \(value / 60 % 60)m \(value % 60)s"
    }

    func seconds(_ text: String) -> Int? {
        guard let number = Int(text.trimmingCharacters(in: .whitespaces)),
              (1...maximum).contains(number) else { return nil }
        return number
    }
}

@MainActor
@Observable
final class SettingsModel {
    enum Issue: Equatable {
        case read
        case changedOnDisk
        case save
        case apply

        var message: String {
            switch self {
            case .read: "Shisa could not read its settings file."
            case .changedOnDisk: "The settings file changed. Load the current settings before you save again."
            case .save: "Shisa could not save its settings. Try again."
            case .apply: "Settings saved. The background service could not apply them. Try again when the service is available."
            }
        }
    }

    var gateMode = Config().gateMode
    var durations: [SettingsDuration: String] = [:]
    private(set) var animateDialRestore = false
    private(set) var dialRevision: UInt = 0
    private(set) var isBusy = false
    private(set) var issue: Issue?
    private(set) var didApply = false
    private(set) var needsApply: Bool {
        didSet { preferences?.vaultSettingsNeedApply = needsApply }
    }
    private var saved: Config.FileSnapshot?
    private let client: VaultClient
    private let preferences: AppPreferences?

    init(client: VaultClient, preferences: AppPreferences? = nil) {
        self.client = client
        self.preferences = preferences
        needsApply = preferences?.vaultSettingsNeedApply ?? false
    }

    func savedSeconds(for setting: SettingsDuration) -> Int {
        (saved?.config ?? Config())[keyPath: setting.field]
    }

    var hasSettings: Bool { saved != nil }

    var hasEdits: Bool {
        guard let saved else { return false }
        return gateMode != saved.config.gateMode || SettingsDuration.allCases.contains { duration in
            durations[duration] != String(saved.config[keyPath: duration.field])
        }
    }

    var canSave: Bool {
        hasEdits && !isBusy && issue != .changedOnDisk && editedConfig != nil
    }

    private var editedConfig: Config? {
        var config = Config(gateMode: gateMode)
        for duration in SettingsDuration.allCases {
            guard let text = durations[duration], let seconds = duration.seconds(text) else { return nil }
            config[keyPath: duration.field] = seconds
        }
        return config
    }

    func loadIfNeeded() async {
        if saved == nil && issue == nil { await load() }
    }

    func load() async {
        guard !isBusy else { return }
        stopDials()
        isBusy = true
        defer { isBusy = false }
        didApply = false
        let url = client.paths.configFile
        do {
            let snapshot = try await OffMain.run { try Config.FileSnapshot(url: url) }
            saved = snapshot
            restore(snapshot.config)
            issue = needsApply ? .apply : nil
        } catch {
            saved = nil
            issue = .read
        }
    }

    @discardableResult
    func stopDials() -> UInt {
        animateDialRestore = false
        dialRevision &+= 1
        return dialRevision
    }

    func restoreDefaults() {
        restore(Config(), animated: true)
    }

    func discardEdits() {
        guard let saved else { return }
        restore(saved.config, animated: true)
        if issue == .save { issue = needsApply ? .apply : nil }
    }

    private func restore(_ config: Config, animated: Bool = false) {
        stopDials()
        animateDialRestore = animated
        gateMode = config.gateMode
        durations = Dictionary(uniqueKeysWithValues: SettingsDuration.allCases.map { ($0, String(config[keyPath: $0.field])) })
    }

    func save() async {
        guard canSave, let saved, let config = editedConfig else { return }
        stopDials()
        isBusy = true
        defer { isBusy = false }
        didApply = false
        do {
            let updated = try await OffMain.run { try saved.save(config) }
            self.saved = updated
            restore(config)
            needsApply = true
        } catch Config.FileSnapshot.SaveError.changedOnDisk {
            issue = .changedOnDisk
            return
        } catch {
            issue = .save
            return
        }
        await apply()
    }

    func retryApply() async {
        guard !isBusy, needsApply, hasSettings, !hasEdits, issue != .changedOnDisk else { return }
        stopDials()
        isBusy = true
        defer { isBusy = false }
        await apply()
    }

    private func apply() async {
        let client = client
        do {
            _ = try await OffMain.run { try client.reload(timeout: 10) }
            needsApply = false
            didApply = true
            issue = nil
        } catch {
            issue = .apply
        }
    }
}
