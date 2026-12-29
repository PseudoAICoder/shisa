import Foundation
import ShisaCore
import Testing
@testable import ShisaAppKit

@Suite @MainActor struct BackupSettingsTests {
    @Test func cloudSetupRequiresAnAvailableFolderAndPrefersSyncedDocuments() throws {
        let platform = FakePlatform()
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let documents = root.appending(path: "Documents", directoryHint: .isDirectory)
        #expect(BackupCloudSuggestion(platform: platform, documents: documents) == nil)
        platform.iCloudDriveFolder = root
        let suggestion = try #require(BackupCloudSuggestion(platform: platform, documents: documents))
        #expect(suggestion.parent == documents)
        #expect(suggestion.displayPath == "Documents/Shisa Backups")
        let fallback = try #require(BackupCloudSuggestion(platform: platform, documents: .temporaryDirectory))
        #expect(fallback.parent == root)
        #expect(fallback.displayPath == "iCloud Drive/Shisa Backups")
    }

    @Test func cloudSetupCreatesTheFolderOnlyOnConfirmationAndChecksAgain() throws {
        let platform = FakePlatform()
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        platform.iCloudDriveFolder = root
        let suggestion = try #require(BackupCloudSuggestion(platform: platform, documents: .temporaryDirectory))
        platform.iCloudDriveFolder = nil
        #expect(throws: CocoaError.self) { try suggestion.prepare(using: platform) }
        #expect(!FileManager.default.fileExists(atPath: suggestion.folder.path))
        platform.iCloudDriveFolder = root
        try suggestion.prepare(using: platform)
        let file = suggestion.folder.appending(path: "existing")
        try Data("saved".utf8).write(to: file)
        try suggestion.prepare(using: platform)
        #expect(try Data(contentsOf: file) == Data("saved".utf8))
    }

    @Test func aFailedFirstSaveKeepsSetupAvailableForRetry() async {
        let destination = "/Volumes/Backup Disk/Shisa Backups"
        let folder = URL(filePath: destination, directoryHint: .isDirectory)
        let enable = ControlRequest.backup(.enable(destination: destination, verification: nil))
        let daemon = FakeDaemon { request in
            if request == enable { return .error(code: .failure, message: "Cannot write to the backup folder.") }
            return .backup(BackupReport())
        }
        let model = BackupSettingsModel(client: daemon.client())
        await model.refresh()
        #expect(model.status != nil)
        #expect(model.status?.folder == nil)

        let firstSave = await model.enable(folder: folder, recoveryKey: nil)
        #expect(!firstSave)
        #expect(model.status?.folder == nil)
        #expect(model.actionFailure == "Cannot write to the backup folder.")

        daemon.change { state in
            state.reply = { _ in .backup(BackupReport(destination: destination, encrypted: true)) }
        }
        let retry = await model.enable(folder: folder, recoveryKey: nil)
        #expect(retry)
        #expect(model.status?.folder == folder)
        #expect(model.actionFailure == nil)
        #expect(daemon.requests == [.backup(.status), enable, enable])
    }

    @Test func verificationSendsOnlyThePublicKeys() async throws {
        let folder = URL(filePath: "/Volumes/Backup Disk/Shisa Backups", directoryHint: .isDirectory)
        let key = try RecoveryKey.generate()
        let policy = BackupPolicy(intervalHours: 12, retentionCount: 7)
        let daemon = FakeDaemon { _ in .backup(BackupReport(destination: folder.path, encrypted: true, policy: policy)) }
        let model = BackupSettingsModel(client: daemon.client())

        #expect(await model.enable(folder: folder, recoveryKey: key.text, policy: policy))
        #expect(daemon.requests == [.backup(.enable(destination: folder.path, verification: key.publicKeys, policy: policy))])
        #expect(model.status?.report.policy == policy)
    }

    @Test func aFailedPolicyChangeKeepsTheSavedPolicy() async {
        let destination = "/Volumes/Backup Disk/Shisa Backups"
        let original = BackupPolicy()
        let selected = BackupPolicy(intervalHours: 48, retentionCount: 1)
        let configure = ControlRequest.backup(.configure(policy: selected))
        let daemon = FakeDaemon { request in
            if request == configure { return .error(code: .failure, message: "Could not save backup settings.") }
            return .backup(BackupReport(destination: destination, encrypted: true, policy: original))
        }
        let model = BackupSettingsModel(client: daemon.client())
        await model.refresh()

        #expect(!(await model.configure(selected)))
        #expect(model.status?.report.policy == original)
        #expect(model.actionFailure == "Could not save backup settings.")

        daemon.change { state in
            state.reply = { _ in .backup(BackupReport(destination: destination, encrypted: true, policy: selected)) }
        }
        #expect(await model.configure(selected))
        #expect(model.status?.report.policy == selected)
        #expect(model.actionFailure == nil)
        #expect(daemon.requests == [.backup(.status), configure, configure])
    }

    @Test func aStatusRefreshKeepsTheManualSkipFeedback() async {
        let destination = "/Volumes/Backup Disk/Shisa Backups"
        let daemon = FakeDaemon { request in
            .backup(BackupReport(destination: destination, encrypted: true, skipped: request == .backup(.now)))
        }
        let model = BackupSettingsModel(client: daemon.client())

        await model.saveNow()
        #expect(model.skippedManualBackup)
        await model.refresh()
        #expect(model.skippedManualBackup)
        model.clearActionFeedback()
        #expect(!model.skippedManualBackup)
    }

    @Test func anInvalidRecoveryKeyDoesNotEnableBackups() async {
        let folder = URL(filePath: "/Volumes/Backup Disk/Shisa Backups", directoryHint: .isDirectory)
        let daemon = FakeDaemon()
        let model = BackupSettingsModel(client: daemon.client())

        #expect(!(await model.enable(folder: folder, recoveryKey: "invalid")))
        #expect(model.actionFailure == RecoveryKeyError.badPrefix.description)
        #expect(daemon.requests.isEmpty)
    }
}
