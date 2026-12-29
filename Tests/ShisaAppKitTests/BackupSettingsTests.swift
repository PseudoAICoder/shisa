import Foundation
import ShisaCore
import Testing
@testable import ShisaAppKit

@Suite @MainActor struct BackupSettingsTests {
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
        let daemon = FakeDaemon { _ in .backup(BackupReport(destination: folder.path, encrypted: true)) }
        let model = BackupSettingsModel(client: daemon.client())

        #expect(await model.enable(folder: folder, recoveryKey: key.text))
        #expect(daemon.requests == [.backup(.enable(destination: folder.path, verification: key.publicKeys))])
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
