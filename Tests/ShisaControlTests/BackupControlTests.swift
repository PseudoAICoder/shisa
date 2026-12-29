import Foundation
import ShisaCore
import Testing
@testable import ShisaControl

@Suite struct BackupControlTests {
    @Test func changesRequireApprovalAndSavesDoNot() async throws {
        let rig = try ControlRig()
        let folder = try rig.folder("Backups")
        let enable = ControlRequest.backup(.enable(destination: folder.path, verification: nil))
        rig.unlocker.set(.refuse(.denied))
        guard case .error(.denied, _, _) = await rig.call(enable) else {
            Issue.record("Expected setup to require approval")
            return
        }
        #expect(await rig.call(.backup(.status)) == .backup(BackupReport()))
        rig.unlocker.set(.approve)
        guard case .backup(let report) = await rig.call(enable) else {
            Issue.record("Expected a successful first backup")
            return
        }
        #expect(report.files.count == 1)
        rig.unlocker.set(.refuse(.denied))
        guard case .backup = await rig.call(.backup(.now)),
              case .error(.denied, _, _) = await rig.call(.backup(.disable)),
              case .backup(let history) = await rig.call(.backup(.list)) else {
            Issue.record("Expected saved settings to remain active")
            return
        }
        #expect(history.files.count == 2)
    }
}
