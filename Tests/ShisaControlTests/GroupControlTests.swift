import Foundation
import ShisaCore
import Synchronization
import Testing
@testable import ShisaControl

extension ControlRig {
    func groupReport(_ request: ControlRequest) async -> GroupReport? {
        guard case .group(let report) = await call(request) else { return nil }
        return report
    }

    func mark(_ group: String) async -> GroupReport? {
        await groupReport(.groupSet(group: group, unlockTogether: true))
    }

    func groups(of entry: RigEntry) -> [String] {
        volume.catalog.file(id: entry.id)?.groups ?? []
    }

    var lastRequest: ApprovalRequest? { unlocker.calls.withLock { $0.last } }

    /// Changes the vault behind the handler's back while a prompt is on screen.
    func duringThePrompt(_ change: @escaping @Sendable (VaultDatabase) throws -> Void) {
        unlocker.set(.approveAfter { [self] in
            try? change(store.database)
            try? handler.refreshCatalog()
        })
    }

    func failsAsChanged(_ request: ControlRequest) async -> Bool {
        guard case .error(.failure, let message, _) = await call(request) else { return false }
        return message.contains("changed during the prompt; nothing was changed")
    }
}

@Suite(.serialized) struct GroupControlTests {
    @Test func deletingAGroupRequiresApprovalAndKeepsFilesProtected() async throws {
        let rig = try ControlRig()
        let file = try await rig.setUpProtected("a", sampleContent(5), groups: ["aws", "other"])
        let deleted = try await rig.setUpProtected("b", sampleContent(5), groups: ["aws"])
        guard case .entry = await rig.call(.delete(.id(deleted.id))) else {
            Issue.record("File deletion failed")
            return
        }
        _ = try rig.folder("watched")
        _ = try #require(await rig.watch("watched", groups: ["aws"]))
        _ = await rig.mark("aws")
        let request = ControlRequest.groupDelete(group: "aws")
        rig.unlocker.set(.refuse(.denied))
        #expect(isErrorCode(await rig.call(request), .denied))
        #expect(rig.volume.catalog.isMarked("aws"))
        #expect(rig.groups(of: file) == ["aws", "other"])
        #expect(rig.lastRequest?.reason == .deleteGroup(group: "aws", deletedFiles: [deleted.path], folders: ["~/watched"]))
        #expect(rig.lastRequest?.files.map(\.id) == [file.id])
        rig.unlocker.set(.approve)
        guard case .ok = await rig.call(request) else { Issue.record("Group deletion failed"); return }
        #expect(rig.groups(of: file) == ["other"])
        #expect(rig.groups(of: deleted).isEmpty)
        #expect(rig.volume.catalog.folder(path: "~/watched")?.groups == [])
        #expect(rig.volume.catalog.groupNames == ["other"])
        #expect(rig.auditEvents("group_delete").count == 1)
    }

    @Test func aGroupThatChangesDuringApprovalIsNotDeleted() async throws {
        let rig = try ControlRig()
        try await rig.setUpProtected("a", sampleContent(5), groups: ["aws"])
        let b = try await rig.setUpProtected("b", sampleContent(5))
        rig.duringThePrompt { _ = try $0.addFiles([b.id], toGroup: "aws") }
        #expect(await rig.failsAsChanged(.groupDelete(group: "aws")))
        #expect(rig.volume.catalog.members(of: "aws").count == 2)
    }

    @Test func markingAGroupNeedsTouchID() async throws {
        let rig = try ControlRig()
        let a = try await rig.setUpProtected("a", sampleContent(5), groups: ["aws"])
        try await rig.setUpProtected("b", sampleContent(5), groups: ["aws"])
        try await rig.setUpProtected("c", sampleContent(5), groups: ["aws"])
        let calls = rig.unlocker.callCount
        rig.unlocker.set(.refuse(.denied))
        #expect(isErrorCode(await rig.call(.groupSet(group: "aws", unlockTogether: true)), .denied))
        #expect(!rig.volume.catalog.isMarked("aws"))
        #expect(rig.unlocker.callCount == calls + 1)
        let refused = try #require(rig.lastRequest)
        #expect(refused.reason == .markGroup(group: "aws") && refused.files.count == 3)
        #expect(PromptText.reason(for: refused) == "unlock the 3 files of the group aws together")
        #expect(rig.auditEvents("group_set").isEmpty)

        rig.unlocker.set(.approve)
        let report = try #require(await rig.mark("aws"))
        #expect(report.group == GroupInfo(name: "aws", unlockTogether: true, files: 3))
        #expect(rig.unlocker.callCount == calls + 2)
        #expect(rig.grants.liveGrant(a.id) == nil, "marking unlocks nothing")
        let set = try #require(rig.auditEvents("group_set").first)
        #expect(set["group"] == .string("aws") && set["unlock_together"] == .bool(true))

        _ = try #require(await rig.mark("aws"))
        #expect(rig.unlocker.callCount == calls + 2, "a group that is already marked needs no prompt")
        #expect(rig.auditEvents("group_set").count == 1)
    }

    @Test func markingAGroupOfOneOrNoFileNeedsTouchIDToo() async throws {
        let rig = try ControlRig()
        let a = try await rig.setUpProtected("a", sampleContent(5), groups: ["one"])
        rig.unlocker.set(.refuse(.denied))
        #expect(isErrorCode(await rig.call(.groupSet(group: "one", unlockTogether: true)), .denied))
        #expect(isErrorCode(await rig.call(.groupSet(group: "empty", unlockTogether: true)), .denied))
        #expect(!rig.volume.catalog.isMarked("one") && rig.volume.catalog.group(named: "empty") == nil)
        let requests = rig.unlocker.calls.withLock { $0 }
        #expect(requests.map(\.files.count) == [1, 0])
        #expect(requests.map(PromptText.reason(for:)) == ["unlock the files of the group one together (it has 1 file now)",
                                                          "unlock the files of the group empty together (it has no files now)"])
        let prompts = rig.auditEvents("prompt").filter { $0["source"] != .string("protect") }
        #expect(prompts.count == 2 && prompts[0]["file"] == .string(a.path) && prompts[1]["file"] == nil)
        #expect(prompts.allSatisfy { $0["source"] == .string("group") } && prompts[1]["group"] == .string("empty"))
        #expect(rig.auditEvents("denied").last?["group"] == .string("empty"))

        rig.unlocker.set(.approve)
        #expect(await rig.mark("one")?.group.unlockTogether == true)
        #expect(await rig.mark("empty")?.group == GroupInfo(name: "empty", unlockTogether: true, files: 0))
        #expect(rig.unlocker.callCount == 4)
        guard case .groups(let groups) = await rig.call(.groupList) else {
            Issue.record("expected groups")
            return
        }
        #expect(groups == [GroupInfo(name: "empty", unlockTogether: true, files: 0), GroupInfo(name: "one", unlockTogether: true, files: 1)])
    }

    @Test func removingAMarkNeedsTouchID() async throws {
        let rig = try ControlRig()
        try await rig.setUpProtected("a", sampleContent(5), groups: ["aws"])
        try await rig.setUpProtected("b", sampleContent(5), groups: ["aws"])
        _ = try #require(await rig.mark("aws"))
        let calls = rig.unlocker.callCount
        rig.unlocker.set(.refuse(.timedOut))
        #expect(isErrorCode(await rig.call(.groupSet(group: "aws", unlockTogether: false)), .denied))
        #expect(rig.volume.catalog.isMarked("aws"))
        let refused = try #require(rig.lastRequest)
        #expect(refused.reason == .unmarkGroup(group: "aws") && refused.files.count == 2)
        #expect(PromptText.reason(for: refused) == "stop unlocking the group aws together")

        rig.unlocker.set(.approve)
        #expect(await rig.groupReport(.groupSet(group: "aws", unlockTogether: false))?.group.unlockTogether == false)
        #expect(await rig.groupReport(.groupSet(group: "aws", unlockTogether: false))?.group.unlockTogether == false)
        #expect(await rig.groupReport(.groupSet(group: "new", unlockTogether: false))?.group.unlockTogether == false)
        #expect(rig.unlocker.callCount == calls + 2, "a request that changes no mark needs no prompt")
        #expect(rig.auditEvents("group_set").count == 2)
    }

    @Test func aGroupThatGrowsDuringTheMarkPromptIsNotMarked() async throws {
        let rig = try ControlRig()
        try await rig.setUpProtected("a", sampleContent(5), groups: ["aws"])
        let b = try await rig.setUpProtected("b", sampleContent(5))
        rig.duringThePrompt { _ = try $0.addFiles([b.id], toGroup: "aws") }
        #expect(await rig.failsAsChanged(.groupSet(group: "aws", unlockTogether: true)))
        #expect(!rig.volume.catalog.isMarked("aws"))
        #expect(rig.auditEvents("group_set").isEmpty)
    }

    @Test func deletedFilesAreNotInTheMarkPrompt() async throws {
        let rig = try ControlRig()
        try await rig.setUpProtected("a", sampleContent(5), groups: ["aws"])
        let b = try await rig.setUpProtected("b", sampleContent(5), groups: ["aws"])
        guard case .entry = await rig.call(.delete(.id(b.id))) else {
            Issue.record("delete failed")
            return
        }
        #expect(await rig.mark("aws")?.group.files == 1)
        #expect(rig.lastRequest?.files.count == 1)
    }

    @Test func addingFilesToAGroupNeedsTouchID() async throws {
        for marked in [false, true] {
            let rig = try ControlRig()
            try await rig.setUpProtected("a", sampleContent(5), groups: ["aws"])
            let b = try await rig.setUpProtected("b", sampleContent(5))
            let c = try await rig.setUpProtected("c", sampleContent(5))
            if marked { _ = try #require(await rig.mark("aws")) }
            rig.unlocker.set(.refuse(.denied))
            #expect(isErrorCode(await rig.call(.groupAdd(group: "aws", paths: [b.path, c.path])), .denied))
            #expect(rig.groups(of: b).isEmpty && rig.groups(of: c).isEmpty)
            #expect(rig.auditEvents("group_add").isEmpty)
            let refused = try #require(rig.lastRequest)
            #expect(refused.reason == .addToGroup(group: "aws") && Set(refused.files.map(\.id)) == [b.id, c.id])
            #expect(PromptText.reason(for: refused) == "add 2 files to the group aws")

            rig.unlocker.set(.approve)
            let report = try #require(await rig.groupReport(.groupAdd(group: "aws", paths: [b.path])))
            #expect(report.changed == [b.path] && report.group.files == 2)
            #expect(PromptText.reason(for: try #require(rig.lastRequest)) == "add \(b.path) to the group aws")
            #expect(rig.groups(of: b) == ["aws"])
            #expect(rig.grants.liveGrant(b.id) == nil)
            let added = try #require(rig.auditEvents("group_add").first)
            #expect(added["file"] == .string(b.path) && added["group"] == .string("aws"))

            let calls = rig.unlocker.callCount
            #expect(await rig.groupReport(.groupAdd(group: "aws", paths: [b.path]))?.changed == [])
            #expect(rig.unlocker.callCount == calls, "a file that is already in the group needs no prompt")
            _ = try #require(await rig.groupReport(.groupAdd(group: "aws", paths: [b.path, c.path])))
            #expect(rig.lastRequest?.files.map(\.id) == [c.id], "the prompt names only the files that change")
        }
    }

    @Test func aFileThatLeavesTheGroupDuringTheAddPromptStopsTheAdd() async throws {
        let rig = try ControlRig()
        let a = try await rig.setUpProtected("a", sampleContent(5), groups: ["aws"])
        let b = try await rig.setUpProtected("b", sampleContent(5))
        rig.duringThePrompt { _ = try $0.removeFiles([a.id], fromGroup: "aws") }
        #expect(await rig.failsAsChanged(.groupAdd(group: "aws", paths: [a.path, b.path])))
        #expect(rig.groups(of: a).isEmpty && rig.groups(of: b).isEmpty)
    }

    @Test func removingFilesFromAGroupNeedsTouchID() async throws {
        let rig = try ControlRig()
        let a = try await rig.setUpProtected("a", sampleContent(5), groups: ["aws", "dev"])
        let b = try await rig.setUpProtected("b", sampleContent(5), groups: ["dev"])
        let c = try await rig.setUpProtected("c", sampleContent(5))
        rig.unlocker.set(.refuse(.denied))
        #expect(isErrorCode(await rig.call(.groupRemove(group: "dev", paths: [a.path, b.path, c.path])), .denied))
        #expect(rig.groups(of: a) == ["aws", "dev"] && rig.groups(of: b) == ["dev"])
        let refused = try #require(rig.lastRequest)
        #expect(refused.reason == .removeFromGroup(group: "dev") && Set(refused.files.map(\.id)) == [a.id, b.id])
        #expect(PromptText.reason(for: refused) == "remove 2 files from the group dev")
        #expect(rig.auditEvents("group_remove").isEmpty)

        rig.unlocker.set(.approve)
        let removed = try #require(await rig.groupReport(.groupRemove(group: "dev", paths: [a.path])))
        #expect(removed.changed == [a.path] && removed.group.files == 1)
        #expect(PromptText.reason(for: try #require(rig.lastRequest)) == "remove \(a.path) from the group dev")
        #expect(rig.groups(of: a) == ["aws"])
        let calls = rig.unlocker.callCount
        #expect(await rig.groupReport(.groupRemove(group: "dev", paths: [a.path, c.path]))?.changed == [])
        #expect(rig.unlocker.callCount == calls, "files that are not in the group need no prompt")
        #expect(rig.auditEvents("group_remove").count == 1)
        #expect(isErrorCode(await rig.call(.groupAdd(group: "dev", paths: ["~/nope"])), .notFound))
        #expect(isErrorCode(await rig.call(.groupAdd(group: "dev", paths: [])), .usage))
    }

    @Test func protectingANewFileIntoAGroupWithOtherFilesNeedsTouchID() async throws {
        for marked in [false, true] {
            let rig = try ControlRig()
            try await rig.setUpProtected("a", sampleContent(5), groups: ["aws"])
            if marked { _ = try #require(await rig.mark("aws")) }
            let calls = rig.unlocker.callCount
            let content = sampleContent(6)
            let url = try rig.plainFile("key", content)
            let tilde = rig.paths.tildePath(url)
            rig.unlocker.set(.refuse(.denied))
            #expect(isErrorCode(await rig.call(.protect(path: url.path(percentEncoded: false), groups: ["gcp", "aws"], content: content)), .denied))
            #expect(rig.volume.catalog.activeLink(path: tilde) == nil && rig.volume.catalog.group(named: "gcp") == nil)
            #expect(try Data(contentsOf: url) == content, "the file stays plain")
            let refused = try #require(rig.lastRequest)
            #expect(refused.reason == .protectFile(path: tilde, groups: ["aws", "gcp"]) && refused.files.isEmpty)
            #expect(PromptText.reason(for: refused) == "protect \(tilde) and add it to the groups aws, gcp")
            #expect(rig.auditEvents("prompt").last?["file"] == .string(tilde))

            rig.unlocker.set(.approve)
            let response = await rig.call(.protect(path: url.path(percentEncoded: false), groups: ["gcp", "aws"], content: content))
            #expect(entryOf(response)?.file.groups == ["aws", "gcp"])
            #expect(rig.unlocker.callCount == calls + 2)
        }
    }

    @Test func everyProtectOfANewFileNeedsTouchID() async throws {
        let rig = try ControlRig()
        let content = sampleContent(5)
        let url = try rig.plainFile("netrc", content)
        let tilde = rig.paths.tildePath(url)
        rig.unlocker.set(.refuse(.denied))
        #expect(isErrorCode(await rig.call(.protect(path: url.path(percentEncoded: false), groups: [], content: content)), .denied))
        #expect(try rig.volume.catalog.activeLink(path: tilde) == nil && Data(contentsOf: url) == content)
        let refused = try #require(rig.lastRequest)
        #expect(refused.reason == .protectFile(path: tilde, groups: []))
        #expect(PromptText.reason(for: refused) == "protect \(tilde)")
        rig.unlocker.set(.approve)
        let other = try rig.plainFile("other", content)
        #expect(entryOf(await rig.call(.protect(path: other.path(percentEncoded: false), groups: ["new"], content: content))) != nil)
        #expect(rig.unlocker.callCount == 2, "a new or empty group asks too")
    }

    @Test func aGroupThatGrowsDuringTheProtectPromptStopsTheProtect() async throws {
        let rig = try ControlRig()
        try await rig.setUpProtected("a", sampleContent(5), groups: ["aws"])
        let b = try await rig.setUpProtected("b", sampleContent(5))
        let content = sampleContent(6)
        let url = try rig.plainFile("key", content)
        rig.duringThePrompt { _ = try $0.addFiles([b.id], toGroup: "aws") }
        #expect(await rig.failsAsChanged(.protect(path: url.path(percentEncoded: false), groups: ["aws"], content: content)))
        #expect(rig.volume.catalog.activeLink(path: rig.paths.tildePath(url)) == nil)
    }

    @Test func undeletingAFileInAGroupNeedsTouchID() async throws {
        let rig = try ControlRig()
        try await rig.setUpProtected("a", sampleContent(5), groups: ["aws"])
        let b = try await rig.setUpProtected("b", sampleContent(5), groups: ["aws"])
        let plain = try await rig.setUpProtected("plain", sampleContent(5))
        for entry in [b, plain] {
            guard case .entry = await rig.call(.delete(.id(entry.id))) else {
                Issue.record("delete failed")
                return
            }
        }
        let calls = rig.unlocker.callCount
        rig.unlocker.set(.refuse(.denied))
        #expect(isErrorCode(await rig.call(.undelete(.id(b.id))), .denied))
        #expect(rig.storedFile(b)?.state == .deleted)
        let refused = try #require(rig.lastRequest)
        #expect(refused.reason == .undelete(groups: ["aws"]) && refused.files.map(\.id) == [b.id])
        #expect(PromptText.reason(for: refused) == "undelete \(b.path) and put it back in the group aws")
        #expect(rig.auditEvents("undelete").isEmpty)

        rig.unlocker.set(.approve)
        #expect(entryOf(await rig.call(.undelete(.path(b.path))))?.file.state == .active)
        #expect(rig.unlocker.callCount == calls + 2)
        #expect(entryOf(await rig.call(.undelete(.id(plain.id))))?.file.state == .active)
        #expect(rig.unlocker.callCount == calls + 3, "a file in no group asks too")
        #expect(PromptText.reason(for: try #require(rig.lastRequest)) == "undelete \(plain.path)")
    }

    @Test func aGroupAddedDuringTheUndeletePromptStopsTheUndelete() async throws {
        let rig = try ControlRig()
        let a = try await rig.setUpProtected("a", sampleContent(5), groups: ["aws"])
        guard case .entry = await rig.call(.delete(.id(a.id))) else {
            Issue.record("delete failed")
            return
        }
        rig.duringThePrompt { _ = try $0.addFiles([a.id], toGroup: "gcp") }
        #expect(await rig.failsAsChanged(.undelete(.id(a.id))))
        #expect(rig.storedFile(a)?.state == .deleted)
    }

    @Test(arguments: ["", "a,b", "tab\there", String(repeating: "x", count: 65)])
    func badGroupNamesAreUsageErrors(_ name: String) async throws {
        let rig = try ControlRig()
        let a = try await rig.setUpProtected("a", sampleContent(5))
        let url = try rig.plainFile("b", sampleContent(5))
        #expect(isErrorCode(await rig.call(.protect(path: url.path(percentEncoded: false), groups: ["ok", name], content: sampleContent(5))), .usage))
        #expect(isErrorCode(await rig.call(.groupAdd(group: name, paths: [a.path])), .usage))
        #expect(isErrorCode(await rig.call(.groupRemove(group: name, paths: [a.path])), .usage))
        #expect(isErrorCode(await rig.call(.groupSet(group: name, unlockTogether: true)), .usage))
        _ = try rig.folder("watched")
        #expect(isErrorCode(await rig.call(.protectFolder(path: "~/watched", groups: [name])), .usage))
        #expect(rig.volume.catalog.folders.isEmpty && rig.volume.catalog.groups.isEmpty)
    }

    @Test func protectOnAProtectedPathPointsToGroupAdd() async throws {
        let rig = try ControlRig()
        let a = try await rig.setUpProtected("a", sampleContent(5))
        let response = await rig.call(.protect(path: a.path, groups: ["aws"], content: Data()))
        guard case .error(.exists, let message, _) = response else {
            Issue.record("expected exists, got \(response)")
            return
        }
        #expect(message.contains("shisa groups add GROUP"))
        #expect(rig.groups(of: a).isEmpty)
    }

    @Test func listAndStatusCarryTheGroups() async throws {
        let rig = try ControlRig()
        try await rig.setUpProtected("a", sampleContent(5), groups: ["aws", "dev"])
        _ = try #require(await rig.mark("aws"))
        let expected = [GroupInfo(name: "aws", unlockTogether: true, files: 1), GroupInfo(name: "dev", unlockTogether: false, files: 1)]
        guard case .list(_, _, let groups) = await rig.call(.list) else {
            Issue.record("expected a list")
            return
        }
        #expect(groups == expected)
        #expect(await rig.status().groups == expected)
    }
}

@Suite(.serialized) struct GroupExpansionTests {
    func rig() async throws -> (ControlRig, [RigEntry]) {
        let rig = try ControlRig()
        let a = try await rig.setUpProtected("a", sampleContent(10), groups: ["aws"])
        let b = try await rig.setUpProtected("b", sampleContent(11), groups: ["aws", "gcp"])
        let c = try await rig.setUpProtected("c", sampleContent(12), groups: ["gcp"])
        let d = try await rig.setUpProtected("d", sampleContent(13))
        _ = try #require(await rig.mark("aws"))
        _ = try #require(await rig.mark("gcp"))
        return (rig, [a, b, c, d])
    }

    @Test func approveAddsTheCompanionsOfEachSelectedFileOnce() async throws {
        let (rig, entries) = try await rig()
        let (a, b, c, d) = (entries[0], entries[1], entries[2], entries[3])
        let calls = rig.unlocker.callCount
        guard case .granted(let infos) = await rig.call(.approve(selection: FileSelection(paths: [a.path]), seconds: 600)) else {
            Issue.record("expected grants")
            return
        }
        #expect(rig.unlocker.callCount == calls + 1)
        #expect(Set(infos.map(\.fileID)) == [a.id, b.id], "not transitive: c is in gcp with b, not with a")
        #expect(infos.allSatisfy { $0.source == .approve })
        let request = try #require(rig.lastRequest)
        #expect(request.files.map(\.id) == [a.id] && request.companions.files.map(\.id) == [b.id])
        #expect(PromptText.reason(for: request) == "unlock \(a.path) and \(b.path) (aws) for 10 minutes")
        let approved = rig.auditEvents("approved").first { $0["file"] == .string(b.path) }
        #expect(approved?["with"] == .string(a.path))
        #expect(rig.grants.liveGrant(c.id) == nil && rig.grants.liveGrant(d.id) == nil)

        guard case .granted(let more) = await rig.call(.approve(selection: FileSelection(paths: [a.path, b.path, d.path]), seconds: 60)) else {
            Issue.record("expected grants")
            return
        }
        #expect(Set(more.map(\.fileID)) == [a.id, b.id, c.id, d.id])
        let second = try #require(rig.lastRequest)
        #expect(second.files.count == 3 && second.companions.files.map(\.id) == [c.id] && second.companions.groups == ["gcp"])
    }

    @Test func runAddsTheCompanionsToTheLease() async throws {
        let (rig, entries) = try await rig()
        let (b, c) = (entries[1], entries[2])
        let peer = FakePeer()
        let thread = Thread {
            rig.handler.handle(.lease(selection: FileSelection(paths: [c.path]), seconds: nil, endOnLock: false, command: ["x"]), peer: peer)
        }
        thread.start()
        #expect(peer.waitForResponses(1))
        guard case .granted(let infos)? = peer.sent.first else {
            Issue.record("expected grants, got \(peer.sent)")
            return
        }
        #expect(Set(infos.map(\.fileID)) == [b.id, c.id])
        #expect(infos.allSatisfy { $0.source == .run && $0.leaseID != nil })
        #expect(PromptText.reason(for: try #require(rig.lastRequest)) == "unlock 2 files (gcp) for x")
        let start = rig.auditEvents("lease_start").first
        #expect(start?["files"] == .number(2))
        peer.close()
        #expect(waitUntil { rig.grants.liveGrant(b.id) == nil })
    }

    @Test func aRefusedApproveGrantsNoCompanion() async throws {
        let (rig, entries) = try await rig()
        rig.unlocker.set(.refuse(.denied))
        #expect(isErrorCode(await rig.call(.approve(selection: FileSelection(paths: [entries[0].path]), seconds: 60)), .denied))
        #expect(rig.grants.liveGrants().isEmpty)
        let denied = rig.auditEvents("denied")
        #expect(denied.count == 2 && denied.contains { $0["with"] == .string(entries[0].path) })
    }
}

@Suite(.serialized) struct GroupFolderWatchTests {
    @Test func watchingWithGroupsGivesThemToFilesAlreadyProtectedInTheFolder() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("token", sampleContent(5), groups: ["old"])
        let folder = String(entry.path.split(separator: "/").dropLast().joined(separator: "/").dropFirst(2))
        let report = try #require(await rig.watch(folder, groups: ["dev", "ops"]))
        #expect(report.folder.groups == ["dev", "ops"])
        #expect(rig.groups(of: entry) == ["dev", "old", "ops"])
        let request = try #require(rig.lastRequest)
        #expect(rig.unlocker.callCount == 1 && request.reason == .watch(folder: "~/\(folder)", groups: ["dev", "ops"], plainFiles: 0, plainPaths: []))
        #expect(PromptText.reason(for: request) == "watch ~/\(folder) and put its 1 protected file in the groups dev, ops")
        #expect(rig.auditEvents("group_add").count == 2)
        #expect(rig.auditEvents("folder_watch").first?["groups"] == .array([.string("dev"), .string("ops")]))
    }

    @Test func watchingAFolderAlwaysNeedsTouchID() async throws {
        let rig = try ControlRig()
        _ = try rig.folder("deploy")
        rig.unlocker.set(.refuse(.denied))
        #expect(isErrorCode(await rig.call(.protectFolder(path: "~/deploy", groups: ["aws"])), .denied))
        #expect(rig.volume.catalog.folders.isEmpty)
        let refused = try #require(rig.lastRequest)
        #expect(refused.files.isEmpty)
        #expect(PromptText.reason(for: refused) == "watch ~/deploy with the group aws")
        #expect(rig.auditEvents("prompt").last?["file"] == .string("~/deploy"))

        rig.unlocker.set(.approve)
        #expect(await rig.watch("deploy", groups: ["aws"])?.folder.groups == ["aws"])
        #expect(rig.unlocker.callCount == 2)
        _ = try rig.folder("plain")
        try rig.write(sampleContent(4), "plain/token")
        #expect(await rig.watch("plain")?.protected.count == 1)
        #expect(rig.unlocker.callCount == 3)
        #expect(PromptText.reason(for: try #require(rig.lastRequest)) == "watch ~/plain and protect its 1 file")
    }

    @Test func aRefusedWatchChangesNothing() async throws {
        let rig = try ControlRig()
        try await rig.setUpProtected("other", sampleContent(5), groups: ["aws"])
        _ = try #require(await rig.mark("aws"))
        _ = try rig.folder(".aws")
        let existing = try rig.write(sampleContent(8), ".aws/credentials")
        let response = await rig.call(.protect(path: existing.path(percentEncoded: false), groups: [], content: try Data(contentsOf: existing)))
        let protected = try #require(entryOf(response).flatMap(RigEntry.init))
        try rig.write(sampleContent(9), ".aws/config")

        rig.unlocker.set(.refuse(.denied))
        #expect(isErrorCode(await rig.call(.protectFolder(path: "~/.aws", groups: ["aws"])), .denied))
        #expect(rig.volume.catalog.folders.isEmpty, "a refused prompt creates no watch")
        #expect(rig.groups(of: protected).isEmpty)
        #expect(rig.volume.catalog.activeLink(path: "~/.aws/config") == nil, "nothing was taken in")
        let refused = try #require(rig.lastRequest)
        #expect(refused.reason == .watch(folder: "~/.aws", groups: ["aws"], plainFiles: 1, plainPaths: ["~/.aws/config"]))
        #expect(refused.files.map(\.id) == [protected.id])

        rig.unlocker.set(.approve)
        let calls = rig.unlocker.callCount
        let report = try #require(await rig.watch(".aws", groups: ["aws"]))
        #expect(rig.unlocker.callCount == calls + 1, "one prompt for the folder")
        #expect(rig.groups(of: protected) == ["aws"])
        #expect(report.protected.map(\.file.groups) == [["aws"]], "the watch prompt covers the plain file")
    }

    @Test func aFileThatLeavesTheGroupDuringTheWatchPromptStopsTheWatch() async throws {
        let rig = try ControlRig()
        _ = try rig.folder(".aws")
        let existing = try rig.write(sampleContent(8), ".aws/credentials")
        let response = await rig.call(.protect(path: existing.path(percentEncoded: false), groups: ["aws"], content: try Data(contentsOf: existing)))
        let protected = try #require(entryOf(response).flatMap(RigEntry.init))
        rig.duringThePrompt { _ = try $0.removeFiles([protected.id], fromGroup: "aws") }
        #expect(await rig.failsAsChanged(.protectFolder(path: "~/.aws", groups: ["aws"])))
        #expect(rig.volume.catalog.folders.isEmpty)
    }
}
