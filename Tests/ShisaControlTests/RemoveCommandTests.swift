import Darwin
import Foundation
import ShisaCore
import Testing
@testable import ShisaControl

private func entry(_ response: ControlResponse) -> FileEntry? {
    if case .entry(let entry) = response { return entry }
    return nil
}

private func events(_ rig: ControlRig) -> [String] {
    AuditLog.entries(at: rig.paths.auditLog).compactMap {
        if case .string(let event)? = $0["event"] { return event }
        return nil
    }
}

@Suite struct RemoveCommandTests {
    @Test func deleteEndsGrantsAndUndeleteBringsTheFileBack() async throws {
        let rig = try ControlRig()
        let content = sampleContent(12)
        let added = try await rig.setUpProtected("a", content)
        #expect(isGranted(await rig.call(.approve(selection: FileSelection(paths: [added.path]), seconds: 60))))
        #expect(rig.liveContent(added) == content)

        let deleted = try #require(entry(await rig.call(.delete(.path(rig.linkPath(added).path(percentEncoded: false))))))
        #expect(deleted.file.state == .deleted)
        #expect(rig.grants.liveGrant(added.id) == nil)
        #expect(rig.entries.isEmpty)
        #expect(isErrorCode(await rig.call(.approve(selection: FileSelection(paths: [added.path]), seconds: 60)), .notFound))
        #expect(isErrorCode(await rig.call(.delete(.id(added.id))), .notFound), "a second delete finds nothing to delete")

        let back = try #require(entry(await rig.call(.undelete(.id(added.id)))))
        #expect(back.file.state == .active)
        #expect(rig.entries.map(\.id) == [added.id])
        #expect(entry(await rig.call(.undelete(.id(added.id))))?.file.state == .active, "a second undelete changes nothing")
        #expect(isGranted(await rig.call(.approve(selection: FileSelection(paths: [added.path]), seconds: 60))))
        #expect(rig.liveContent(added) == content)
        #expect(entry(await rig.call(.delete(.id(added.linkID))))?.file.state == .deleted)
    }

    @Test func purgeRefusesActiveFilesAndChangesNothing() async throws {
        let rig = try ControlRig()
        let active = try await rig.setUpProtected("a", sampleContent(12))
        let gone = try await rig.setUpProtected("b", sampleContent(13))
        _ = await rig.call(.delete(.id(gone.id)))

        #expect(isErrorCode(await rig.call(.purge(fileIDs: [gone.id, active.id], allDeleted: false)), .usage))
        #expect(rig.storedFile(gone)?.state == .deleted)
        #expect(rig.storedFile(active)?.state == .active)
        #expect(isErrorCode(await rig.call(.purge(fileIDs: ["0123456789abcdef"], allDeleted: false)), .notFound))

        guard case .purged(let purged) = await rig.call(.purge(fileIDs: [], allDeleted: true)) else {
            Issue.record("expected purged files")
            return
        }
        #expect(purged.map(\.file.id) == [gone.id])
        #expect(rig.storedFile(gone) == nil)
        #expect(rig.storedFile(active)?.state == .active)
        #expect(!isSymlink(rig.linkPath(gone)))
        #expect(isErrorCode(await rig.call(.purge(fileIDs: [], allDeleted: true)), .notFound))
        #expect(events(rig).filter { $0 == "purge" }.count == 1)
    }

    @Test func listShowsDeletedFiles() async throws {
        let rig = try ControlRig()
        let a = try await rig.setUpProtected("a", sampleContent(3))
        let b = try await rig.setUpProtected("b", sampleContent(4))
        _ = await rig.call(.delete(.id(b.id)))
        guard case .list(let items, _, _) = await rig.call(.list) else {
            Issue.record("expected a list")
            return
        }
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.entry.file.id, $0.entry) })
        #expect(byID[a.id]?.links.count == 1)
        #expect(byID[a.id]?.file.state == .active)
        #expect(byID[b.id]?.file.state == .deleted)
    }
}
