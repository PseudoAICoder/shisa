import Darwin
import Foundation
import ShisaCore
import Testing
@testable import ShisaControl

enum EditOperation: String, CaseIterable, CustomTestStringConvertible {
    case update
    case reimport
    case delete
    case purge
    case purgeVersions

    var testDescription: String { rawValue }

    var reason: Reason {
        switch self {
        case .update: .update
        case .reimport: .reimport(revived: [])
        case .delete: .delete
        case .purge: .purge
        case .purgeVersions: .purgeVersions
        }
    }

    var auditEvent: String {
        switch self {
        case .reimport: "update"
        case .purgeVersions: "purge"
        default: rawValue
        }
    }
}

private struct EditFixture {
    let rig: ControlRig
    let entry: RigEntry
    let content: Data
    let replacement = sampleContent(23)
    let request: ControlRequest
    let promptsBefore: Int
    let auditBefore: Int

    init(_ operation: EditOperation) async throws {
        rig = try ControlRig()
        content = sampleContent(40)
        entry = try await rig.setUpProtected("credentials", content, groups: ["aws"])
        switch operation {
        case .update:
            request = .update(path: entry.path, content: sampleContent(9))
        case .reimport:
            let link = rig.linkPath(entry)
            try FileManager.default.removeItem(at: link)
            try replacement.write(to: link)
            request = .protect(path: link.path(percentEncoded: false), groups: [], content: replacement)
        case .delete:
            request = .delete(.path(entry.path))
        case .purge:
            #expect(entryOf(await rig.call(.delete(.id(entry.id))))?.file.state == .deleted)
            request = .purge(fileIDs: [entry.id], allDeleted: false)
        case .purgeVersions:
            #expect(entryOf(await rig.call(.update(path: entry.path, content: sampleContent(9)))) != nil)
            #expect(!rig.volume.catalog.versions(of: entry.id).isEmpty)
            request = .purgeVersions(fileIDs: [entry.id])
        }
        promptsBefore = rig.unlocker.callCount
        auditBefore = AuditLog.entries(at: rig.paths.auditLog).count
    }

    var newEvents: [String] {
        AuditLog.entries(at: rig.paths.auditLog).dropFirst(auditBefore).compactMap {
            if case .string(let event)? = $0["event"] { return event }
            return nil
        }
    }

    var newRequests: [ApprovalRequest] {
        Array(rig.unlocker.calls.withLock { $0 }.dropFirst(promptsBefore))
    }

    func unchanged(_ operation: EditOperation) throws -> Bool {
        let stored = rig.storedFile(entry)
        if operation == .purge { return stored?.state == .deleted && stored?.size == content.count }
        if operation == .purgeVersions {
            guard !rig.volume.catalog.versions(of: entry.id).isEmpty, stored?.state == .active else { return false }
            return stored?.size == 9
        }
        if operation == .reimport {
            guard !isSymlink(rig.linkPath(entry)), try Data(contentsOf: rig.linkPath(entry)) == replacement else { return false }
        } else {
            guard isSymlink(rig.linkPath(entry)) else { return false }
        }
        guard stored?.state == .active, rig.volume.catalog.link(id: entry.linkID) != nil else {
            return false
        }
        let session = SoftwareKeySession(key: rig.device)
        return try contentsOf(session.decrypt(rig.document(entry), expectedID: entry.id)) == content
    }
}

@Suite struct EditApprovalTests {
    @Test(arguments: EditOperation.allCases)
    func anApprovedEditPromptsOnceThenChangesTheVault(_ operation: EditOperation) async throws {
        let fixture = try await EditFixture(operation)
        let rig = fixture.rig
        let response = await rig.call(fixture.request)

        #expect(!isErrorCode(response, .denied) && !isErrorCode(response, .failure) && !isErrorCode(response, .usage), "\(response)")
        let requests = fixture.newRequests
        #expect(requests.count == 1)
        #expect(requests.first?.reason == operation.reason)
        #expect(requests.first?.files.map(\.id) == [fixture.entry.id])
        #expect(fixture.newEvents == ["prompt", operation.auditEvent])
        #expect(rig.grants.liveGrants().isEmpty, "an edit approval makes nothing readable")

        switch operation {
        case .update:
            #expect(rig.storedFile(fixture.entry)?.size == 9)
        case .reimport:
            #expect(rig.storedFile(fixture.entry)?.size == fixture.replacement.count)
            #expect(isSymlink(rig.linkPath(fixture.entry)), "the link is back in place of the plain file")
        case .delete:
            #expect(rig.storedFile(fixture.entry)?.state == .deleted)
        case .purge:
            #expect(rig.storedFile(fixture.entry) == nil)
        case .purgeVersions:
            #expect(rig.volume.catalog.versions(of: fixture.entry.id).isEmpty)
            #expect(rig.storedFile(fixture.entry)?.state == .active)
        }
    }

    @Test(arguments: EditOperation.allCases, [ApprovalResult.denied, .cancelled, .timedOut])
    func aRefusedEditChangesNothing(_ operation: EditOperation, _ result: ApprovalResult) async throws {
        let fixture = try await EditFixture(operation)
        let rig = fixture.rig
        rig.unlocker.set(.refuse(result))
        let response = await rig.call(fixture.request)

        #expect(isErrorCode(response, .denied), "\(response)")
        #expect(fixture.newRequests.count == 1)
        #expect(try fixture.unchanged(operation))
        let refusal = result == .timedOut ? "timeout" : "denied"
        #expect(fixture.newEvents == ["prompt", refusal])
    }

    @Test(arguments: EditOperation.allCases)
    func aFailedApprovalChangesNothing(_ operation: EditOperation) async throws {
        let fixture = try await EditFixture(operation)
        fixture.rig.unlocker.set(.refuse(.failed(message: "no touch")))
        #expect(isErrorCode(await fixture.rig.call(fixture.request), .failure))
        #expect(try fixture.unchanged(operation))
        #expect(fixture.newEvents == ["prompt", "denied"])
    }

    @Test func aClientThatLeavesDuringAnEditPromptCancelsItAndChangesNothing() async throws {
        let fixture = try await EditFixture(.update)
        let rig = fixture.rig
        rig.unlocker.set(.waitForCancel)
        let peer = FakePeer()
        let request = fixture.request
        let thread = Thread {
            rig.handler.handle(request, peer: peer)
        }
        thread.start()
        #expect(waitUntil { rig.unlocker.callCount > fixture.promptsBefore })
        peer.close()
        #expect(waitUntil { rig.unlocker.cancelled.withLock { $0 } })
        #expect(waitUntil { !peer.sent.isEmpty })
        #expect(isErrorCode(peer.sent.last ?? .ok, .denied))
        #expect(try fixture.unchanged(.update))
    }

    @Test func editsOfMissingItemsFailBeforeAnyPrompt() async throws {
        let rig = try ControlRig()
        let active = try await rig.setUpProtected("a", sampleContent(10))
        let gone = try await rig.setUpProtected("b", sampleContent(11))
        #expect(entryOf(await rig.call(.delete(.id(gone.id))))?.file.state == .deleted)
        let prompts = rig.unlocker.callCount

        #expect(isErrorCode(await rig.call(.update(path: "~/.creds/missing", content: Data())), .notFound))
        #expect(isErrorCode(await rig.call(.update(path: gone.path, content: Data())), .usage))
        #expect(isErrorCode(await rig.call(.update(path: active.path, content: sampleContent(VaultStore.maxFileSize + 1))), .usage))
        #expect(isErrorCode(await rig.call(.delete(.path("~/.creds/missing"))), .notFound))
        #expect(isErrorCode(await rig.call(.delete(.id("0123456789abcdef"))), .notFound))
        #expect(isErrorCode(await rig.call(.delete(.id(gone.id))), .notFound))
        #expect(isErrorCode(await rig.call(.delete(.path(gone.path))), .notFound))
        #expect(isErrorCode(await rig.call(.purge(fileIDs: ["0123456789abcdef"], allDeleted: false)), .notFound))
        #expect(isErrorCode(await rig.call(.purge(fileIDs: [gone.id, active.id], allDeleted: false)), .usage))
        #expect(rig.unlocker.callCount == prompts)
        #expect(rig.storedFile(gone)?.state == .deleted)
        #expect(rig.storedFile(active)?.state == .active)
    }

    @Test func aFirstProtectAsksForNothing() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("fresh", sampleContent(10))
        #expect(rig.unlocker.callCount == 0)
        #expect(isSymlink(rig.linkPath(entry)))
    }

    @Test func aFileAtThePathOfADeletedFileAsksOnceAndUndeletesIt() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("a", sampleContent(10))
        #expect(entryOf(await rig.call(.delete(.id(entry.id))))?.file.state == .deleted)
        let prompts = rig.unlocker.callCount
        let link = rig.linkPath(entry)
        try? FileManager.default.removeItem(at: link)
        let newContent = sampleContent(12)
        try newContent.write(to: link)
        let response = await rig.call(.protect(path: link.path(percentEncoded: false), groups: [], content: newContent))
        let created = try #require(entryOf(response))
        #expect(created.file.id == entry.id)
        #expect(rig.unlocker.callCount == prompts + 1)
        #expect(rig.unlocker.calls.withLock { $0.last?.reason } == .reimport(revived: [entry.id]))
        #expect(isSymlink(link))
        #expect(rig.storedFile(entry)?.state == .active)
    }

    @Test func purgingSeveralFilesAsksOnceForAll() async throws {
        let rig = try ControlRig()
        let a = try await rig.setUpProtected("a", sampleContent(10))
        let b = try await rig.setUpProtected("b", sampleContent(11))
        _ = await rig.call(.delete(.id(a.id)))
        _ = await rig.call(.delete(.id(b.id)))
        rig.unlocker.calls.withLock { $0 = [] }

        guard case .purged(let purged) = await rig.call(.purge(fileIDs: [], allDeleted: true)) else {
            Issue.record("expected purged files")
            return
        }
        #expect(Set(purged.map(\.file.id)) == [a.id, b.id])
        let requests = rig.unlocker.calls.withLock { $0 }
        #expect(requests.count == 1)
        #expect(requests.first?.reason == .purge)
        #expect(Set(requests.first?.files.map(\.id) ?? []) == [a.id, b.id])
    }
}
