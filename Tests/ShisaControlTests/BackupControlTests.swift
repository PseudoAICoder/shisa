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
        #expect(rig.auditEvents("backup_enabled").count == 1)
        #expect(rig.auditEvents("backup_saved").count == 1)
        #expect(rig.auditEvents("backup_saved").first?["source"] == .string("enable"))
        rig.unlocker.set(.refuse(.denied))
        guard case .backup(let duplicate) = await rig.call(.backup(.now)), duplicate.skipped,
              case .error(.denied, _, _) = await rig.call(.backup(.configure(policy: .init(retentionCount: 1)))),
              case .error(.denied, _, _) = await rig.call(.backup(.disable)),
              case .backup(let history) = await rig.call(.backup(.list)) else {
            Issue.record("Expected saved settings to remain active")
            return
        }
        #expect(history.files.count == 1)
        #expect(rig.auditEvents("backup_skipped").map { $0["source"] } == [.string("manual")])
        #expect(rig.auditEvents("backup_configured").isEmpty)
        #expect(rig.auditEvents("backup_disabled").isEmpty)
        #expect(rig.auditEvents("backup_failed").isEmpty)
    }
}
