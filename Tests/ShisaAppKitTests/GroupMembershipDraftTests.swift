import ShisaClient
import ShisaCore
import Testing
@testable import ShisaAppKit

@MainActor
@Suite struct GroupMembershipDraftTests {
    private let items = [
        Sample.item("~/a", id: "a", groups: ["partial", "shared", "keep"]),
        Sample.item("~/b", id: "b", groups: ["shared"]),
    ]

    @Test func onlyExplicitEditsChangeMembership() {
        let rows = FileList.rows(AppState(items: items))
        var draft = GroupMembershipDraft(rows: rows)
        #expect(draft.groups == ["keep", "partial", "shared"])
        #expect(!draft.containsAllFiles("partial"))
        #expect(draft.containsAllFiles("shared"))
        #expect(!draft.hasChanges)

        draft.add("partial")
        draft.add(" new ")
        draft.add(" new ")
        draft.add("a\0b")
        draft.remove("shared")
        #expect(draft.groups == [" new ", "keep", "partial"])
        #expect(draft.hasChanges)
        #expect(draft.changes == [
            .init(kind: .add, group: " new ", paths: ["~/a", "~/b"]),
            .init(kind: .add, group: "partial", paths: ["~/b"]),
            .init(kind: .remove, group: "shared", paths: ["~/a", "~/b"]),
        ])
        draft.remove("partial")
        #expect(draft.changes.contains(.init(kind: .remove, group: "partial", paths: ["~/a"])))
    }

    @Test func onlySaveSendsGroupChanges() async {
        let fixture = Fixture(FakeDaemon(catalog: Catalog(items: items)) { request in
            switch request {
            case .groupAdd(let group, let paths), .groupRemove(let group, let paths):
                .group(GroupReport(group: GroupInfo(name: group, unlockTogether: false, files: 2), changed: paths))
            default: .ok
            }
        })
        await fixture.core.model.refresh()
        let files = fixture.core.files
        let rows = files.rows
        files.editGroups(rows)
        #expect(files.dialog == .editGroups(rows))
        var draft = GroupMembershipDraft(rows: rows)
        draft.add("partial")
        draft.remove("keep")
        #expect(fixture.daemon.changes.isEmpty)

        await files.saveGroups(draft)
        let client = fixture.core.model.client
        let a = VaultClient.selection([client.url("~/a")]).paths
        let b = VaultClient.selection([client.url("~/b")]).paths
        #expect(fixture.daemon.changes == [.groupAdd(group: "partial", paths: b), .groupRemove(group: "keep", paths: a)])
        #expect(files.dialog == nil)
        #expect(fixture.core.actions.outcome?.failed == false)
    }
}
