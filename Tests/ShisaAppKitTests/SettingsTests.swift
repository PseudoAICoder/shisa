@testable import ShisaDial
import Foundation
import ShisaCore
import Testing
@testable import ShisaAppKit

@Suite @MainActor struct SettingsTests {
    @Test func savingPersistsAllValuesBeforeReloading() async throws {
        let home = try SettingsHome()
        let config = Config(gateMode: .retry, windowSeconds: 900, holdSeconds: 30, openQueueSeconds: 120,
                            denyCooloffSeconds: 900, maxApproveSeconds: 3_600, maxLeaseSeconds: 86_400, linkCheckSeconds: 90)
        let daemon = FakeDaemon { request in
            guard request == .reload, (try? Config.load(from: home.path)) == config else {
                return .error(code: .failure, message: "Settings were not saved before reload.")
            }
            return .ok
        }
        let model = SettingsModel(client: daemon.client(home: home.root))
        await model.loadIfNeeded()
        #expect(model.hasSettings && !model.hasEdits && !model.canSave)
        #expect(model.gateMode == .hold)
        #expect(model.durations[.window] == "60")

        let revision = model.dials.revision
        model.restoreDefaults()
        #expect(model.dials.revision != revision)
        #expect(!model.hasEdits)

        model.gateMode = .retry
        for duration in SettingsDuration.allCases {
            model.durations[duration] = String(config[keyPath: duration.field])
        }
        #expect(model.canSave)
        #expect(model.savedSeconds(for: .window) == 60)
        await model.save()
        #expect(model.savedSeconds(for: .window) == 900)
        #expect(!model.dials.animateRestore)

        #expect(try Config.load(from: home.path) == config)
        #expect(daemon.requests == [.reload])
        #expect(model.didApply && !model.hasEdits && !model.needsApply && model.issue == nil)
    }

    @Test func invalidDurationsPreventSave() async throws {
        let home = try SettingsHome()
        let daemon = FakeDaemon()
        let model = SettingsModel(client: daemon.client(home: home.root))
        await model.loadIfNeeded()

        model.durations[.maxApprove] = "59"
        #expect(model.approvalTimeTooShort && !model.canSave)
        await model.save()
        model.durations[.window] = "59"
        #expect(!model.approvalTimeTooShort && model.canSave)
        model.discardEdits()

        for duration in SettingsDuration.allCases {
            let tooLarge = String(duration.maximum + 1)
            for invalid in ["", "0", "-1", "1.5", "abc", tooLarge] {
                model.durations[duration] = invalid
                #expect(!model.canSave)
                await model.save()
            }
            model.discardEdits()
        }

        #expect(!FileManager.default.fileExists(atPath: home.path.path(percentEncoded: false)))
        #expect(daemon.requests.isEmpty)
    }

    @Test func defaultsStayInTheDraftUntilSave() async throws {
        let home = try SettingsHome()
        let existing = Config(gateMode: .retry, windowSeconds: 500, maxLeaseSeconds: 78)
        try existing.save(to: home.path)
        let daemon = FakeDaemon()
        let model = SettingsModel(client: daemon.client(home: home.root))
        await model.loadIfNeeded()

        #expect(!model.dials.animateRestore)
        model.restoreDefaults()
        #expect(model.dials.animateRestore)
        let revision = model.dials.revision
        #expect(model.canSave)
        #expect(try Config.load(from: home.path) == existing)
        #expect(daemon.requests.isEmpty)

        model.discardEdits()
        #expect(model.dials.animateRestore && model.dials.revision != revision)
        #expect(!model.hasEdits)
        #expect(model.gateMode == .retry)

        model.restoreDefaults()
        await model.save()
        #expect(try Config.load(from: home.path) == Config())
        #expect(daemon.requests == [.reload])
    }

    @Test func savingKeepsUnknownSettingsAndRefusesAnExternalEdit() async throws {
        let home = try SettingsHome()
        try Config().save(to: home.path)
        let daemon = FakeDaemon()
        let model = SettingsModel(client: daemon.client(home: home.root))
        await model.loadIfNeeded()

        let external = Data(#"{"gate_mode":"hold","future":{"values":["preserve",null,true,45]}}"#.utf8)
        try external.write(to: home.path)
        model.gateMode = .retry
        await model.save()

        #expect(model.issue == .changedOnDisk)
        #expect(model.hasEdits && !model.canSave)
        #expect(try Data(contentsOf: home.path) == external)
        #expect(daemon.requests.isEmpty)

        await model.load()
        model.gateMode = .retry
        await model.save()
        let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: home.path)) as? NSDictionary)
        let original = try #require(JSONSerialization.jsonObject(with: external) as? NSDictionary)
        #expect(object["future"] as? NSDictionary == original["future"] as? NSDictionary)
        #expect(object["window_seconds"] == nil)
        #expect(try Config.load(from: home.path).gateMode == .retry)
    }

    @Test func anUnavailableDaemonKeepsSavedSettingsAndCanRetry() async throws {
        let home = try SettingsHome()
        let daemon = FakeDaemon()
        daemon.change { $0.unreachable = true }
        let suite = "shisa-settings-tests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = daemon.client(home: home.root)
        let preferences = AppPreferences(defaults: defaults)
        let model = SettingsModel(client: client, preferences: preferences)
        await model.loadIfNeeded()
        model.durations[.window] = "150"
        await model.save()

        #expect(model.issue == .apply)
        #expect(model.needsApply && !model.hasEdits && !model.didApply)
        #expect(try Config.load(from: home.path).windowSeconds == 150)
        let saved = try Data(contentsOf: home.path)

        daemon.change { $0.unreachable = false }
        let reopened = SettingsModel(client: client, preferences: preferences)
        await reopened.loadIfNeeded()
        #expect(reopened.needsApply && reopened.issue == .apply)
        await reopened.retryApply()
        #expect(daemon.requests == [.reload])
        #expect(reopened.didApply && !reopened.needsApply && reopened.issue == nil)
        #expect(!preferences.vaultSettingsNeedApply)
        #expect(try Data(contentsOf: home.path) == saved)
    }

    @Test func aReadErrorKeepsTheExistingFile() async throws {
        let home = try SettingsHome()
        try Config().save(to: home.path)
        let malformed = Data(#"{"gate_mode":"invalid"}"#.utf8)
        try malformed.write(to: home.path)
        let daemon = FakeDaemon()
        let model = SettingsModel(client: daemon.client(home: home.root))
        await model.loadIfNeeded()
        await model.save()
        #expect(model.issue == .read)
        #expect(!model.hasSettings && !model.canSave)
        #expect(try Data(contentsOf: home.path) == malformed)
        #expect(daemon.requests.isEmpty)
    }
}

private final class SettingsHome: Sendable {
    let root = FileManager.default.temporaryDirectory.appending(path: "shisa-settings-tests-\(UUID())", directoryHint: .isDirectory)
    var path: URL { VaultPaths(home: root).configFile }

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: root) }
}
