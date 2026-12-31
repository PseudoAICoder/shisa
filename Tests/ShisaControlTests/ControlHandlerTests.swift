import Darwin
import Foundation
import ShisaCore
import ShisaXPC
import Synchronization
import Testing
@testable import ShisaControl

@Suite struct ControlHandlerTests {
    @Test func addProtectsTheFileAndAudits() async throws {
        let rig = try ControlRig()
        let content = sampleContent(116)
        let entry = try await rig.setUpProtected("credentials", content, groups: ["aws"])
        #expect(entry.path == "~/.creds/credentials")
        #expect(entry.groups == ["aws"])
        #expect(entry.size == 116)
        #expect(isSymlink(rig.linkPath(entry)))
        #expect(rig.entries == [entry])
        #expect(rig.storedFile(entry)?.state == .active)
        #expect(entry.linkID != entry.id)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: rig.linkPath(entry).path(percentEncoded: false))
            == rig.paths.mountedFile(linkID: entry.linkID, name: "credentials").path(percentEncoded: false))
        let events = AuditLog.entries(at: rig.paths.auditLog).compactMap { $0["event"] }
        #expect(events == [.string("prompt"), .string("protect")], "protect asks first")
    }

    @Test func aMissingSourceHasAPortableError() async throws {
        let rig = try ControlRig()
        let requests: [ControlRequest] = [.protect(path: "~/missing", groups: [], content: Data()),
                                          .protectFolder(path: "~/missing", groups: [])]
        for request in requests {
            #expect(await rig.call(request) == .error(code: .notFound, message: "No file or folder exists at ~/missing."))
        }
    }

    @Test func addRefusesContentThatDiffersFromTheFile() async throws {
        let rig = try ControlRig()
        let url = try rig.plainFile("a", sampleContent(10))
        let response = await rig.call(.protect(path: url.path(percentEncoded: false), groups: [], content: sampleContent(10)))
        #expect(isErrorCode(response, .failure))
        #expect(!isSymlink(url))
        #expect(rig.entries.isEmpty)
    }

    @Test func addRefusesAnAlreadyProtectedLink() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("a", sampleContent(10))
        let response = await rig.call(.protect(path: rig.linkPath(entry).path(percentEncoded: false), groups: [], content: Data()))
        #expect(isErrorCode(response, .exists))
    }

    @Test func addRefusesFilesOverTwoMegabytes() async throws {
        let rig = try ControlRig()
        let content = sampleContent(2_000_001)
        let url = try rig.plainFile("big", content)
        let response = await rig.call(.protect(path: url.path(percentEncoded: false), groups: [], content: content))
        #expect(response == .error(code: .usage, message: "~/.creds/big is larger than 2 MB"))
        #expect(rig.unlocker.callCount == 0)
        #expect(rig.entries.isEmpty)
        #expect(try Data(contentsOf: url) == content)
    }

    @Test func addOnAReplacedLinkReimportsAsAnUpdate() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("a", sampleContent(20))
        let link = rig.linkPath(entry)
        try FileManager.default.removeItem(at: link)
        let newContent = sampleContent(33)
        try newContent.write(to: link)
        let response = await rig.call(.protect(path: link.path(percentEncoded: false), groups: [], content: newContent))
        guard case .entry(let updated) = response else {
            Issue.record("expected an entry, got \(response)")
            return
        }
        #expect(updated.file.id == entry.id)
        #expect(updated.file.size == 33)
        #expect(isSymlink(link))
        #expect(rig.entries.count == 1)
        #expect(rig.entries.first?.size == 33)
        let document = try rig.document(entry)
        let plaintext = try StoreCrypto.decrypt(document, expectedID: entry.id, recovery: rig.recovery)
        #expect(try contentsOf(plaintext) == newContent)
    }

    @Test func updateReplacesContentAndEndsTheGrant() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("a", sampleContent(20))
        let selection = FileSelection(paths: [rig.linkPath(entry).path(percentEncoded: false)])
        #expect(isGranted(await rig.call(.approve(selection: selection, seconds: 60))))
        #expect(rig.liveContent(entry) != nil)

        let path = rig.linkPath(entry).path(percentEncoded: false)
        let calls = rig.unlocker.callCount
        let oversized = await rig.call(.update(path: path, content: sampleContent(2_000_001)))
        #expect(oversized == .error(code: .usage, message: "~/.creds/a is larger than 2 MB"))
        #expect(rig.unlocker.callCount == calls)
        #expect(rig.grants.liveGrant(entry.id) != nil)
        #expect(rig.volume.catalog.versions(of: entry.id).isEmpty)

        let newContent = sampleContent(2_000_000)
        let response = await rig.call(.update(path: path, content: newContent))
        guard case .entry(let updated) = response else {
            Issue.record("expected an entry, got \(response)")
            return
        }
        #expect(updated.file.size == newContent.count)
        #expect(rig.grants.liveGrant(entry.id) == nil)
        #expect(isErrorCode(await rig.call(.update(path: "~/.creds/missing", content: Data())), .notFound))
    }

    @Test func statusAndListReportTheState() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("a", sampleContent(5))
        guard case .status(let report) = await rig.call(.status) else {
            Issue.record("expected a status")
            return
        }
        #expect(report.mounted)
        #expect(report.gateMode == .hold)
        #expect(report.grants.isEmpty)
        #expect(report.problems.isEmpty)
        rig.mounted.set(false)
        guard case .status(let down) = await rig.call(.status) else { return }
        #expect(!down.mounted)
        guard case .list(let items, _, _) = await rig.call(.list) else {
            Issue.record("expected a list")
            return
        }
        #expect(items.map(\.entry.file.id) == [entry.id])
        #expect(items.map(\.entry.links.count) == [1])
        #expect(items.allSatisfy { $0.readableUntil == nil })
    }

    @Test func statusReportsAReplacedLink() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("a", sampleContent(5))
        let link = rig.linkPath(entry)
        try FileManager.default.removeItem(at: link)
        try Data("plain".utf8).write(to: link)
        guard case .status(let report) = await rig.call(.status) else { return }
        #expect(report.problems == [LinkProblem(linkID: entry.linkID, fileID: entry.id, path: entry.path, kind: .replaced)])
    }

    @Test func lockedScreenRejectsApprovalWithoutCallingUnlocker() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("a", sampleContent(5))
        let before = rig.unlocker.callCount
        rig.unlocker.locked.withLock { $0 = true }
        let response = await rig.call(.approve(selection: FileSelection(paths: [entry.path]), seconds: 60, endOnLock: false))
        #expect(isErrorCode(response, .denied))
        #expect(rig.unlocker.callCount == before)
        #expect(rig.liveContent(entry) == nil)
    }

    @Test(arguments: [true, false])
    func approveAppliesTheRequestedLockPolicy(_ endOnLock: Bool) async throws {
        let rig = try ControlRig()
        let first = sampleContent(40)
        let second = sampleContent(41)
        let a = try await rig.setUpProtected("a", first, groups: ["g"])
        let b = try await rig.setUpProtected("b", second, groups: ["g"])
        rig.unlocker.calls.withLock { $0.removeAll() }
        let response = await rig.call(.approve(selection: FileSelection(groups: ["g"]), seconds: 600, endOnLock: endOnLock))
        guard case .granted(let infos) = response else {
            Issue.record("expected grants, got \(response)")
            return
        }
        #expect(infos.count == 2)
        #expect(infos.allSatisfy { $0.source == .approve && $0.endOnLock == endOnLock })
        #expect(rig.lastRequest?.reason == .approve(endOnLock: endOnLock))
        #expect(rig.unlocker.callCount == 1)
        #expect(rig.unlocker.calls.withLock { $0[0].files.count } == 2)
        #expect(rig.liveContent(a) == first)
        #expect(rig.liveContent(b) == second)
        let ended = rig.grants.endForScreenLock()
        #expect(ended.count == (endOnLock ? 2 : 0))
        #expect(rig.liveContent(a) == (endOnLock ? nil : first))
        #expect(rig.liveContent(b) == (endOnLock ? nil : second))
    }

    @Test(arguments: [false, true])
    func explicitLockRevokesPendingApprovalsAndLeases(_ lease: Bool) async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("a", sampleContent(5))
        let selection = FileSelection(paths: [entry.path])
        let handler = rig.handler
        rig.unlocker.set(.approveAfter {
            handler.handle(.lock, peer: FakePeer())
        })
        let request: ControlRequest = lease
            ? .lease(selection: selection, seconds: 1, endOnLock: false, command: ["cat"])
            : .approve(selection: selection, seconds: 60, endOnLock: false)
        #expect(isErrorCode(await rig.call(request), .denied))
        #expect(rig.unlocker.unwrappedIDs.withLock { $0.isEmpty })
        #expect(rig.grants.liveGrants().isEmpty)
        rig.unlocker.set(.approve)
        #expect(isGranted(await rig.call(.approve(selection: selection, seconds: 60))))
    }

    @Test(arguments: [false, true])
    func pendingApprovalRespectsSessionPolicy(_ endOnLock: Bool) async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("a", sampleContent(5))
        let events = SessionEventHandler(grants: rig.grants, audit: nil) { _ in nil }
        rig.unlocker.set(.approveAfter { events.handle(.sleep) })
        let response = await rig.call(.approve(selection: FileSelection(paths: [entry.path]), seconds: 60, endOnLock: endOnLock))
        #expect(isGranted(response) == !endOnLock)
        #expect(rig.unlocker.unwrappedIDs.withLock { $0 } == (endOnLock ? [] : [entry.id]))
        #expect(rig.grants.liveGrants().isEmpty == endOnLock)
    }

    @Test func shutdownRevokesAPendingApproval() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("a", sampleContent(5))
        let gate = rig.gate
        rig.unlocker.set(.approveAfter { gate.shutdown() })
        let response = await rig.call(.approve(selection: FileSelection(paths: [entry.path]), seconds: 60, endOnLock: false))
        rig.unlocker.set(.approve)
        #expect(isErrorCode(response, .denied))
        #expect(rig.unlocker.unwrappedIDs.withLock { $0.isEmpty })
        #expect(rig.grants.liveGrants().isEmpty)
    }

    @Test func unprotectCanCrossTheFileChangeLimit() async throws {
        let rig = try ControlRig()
        let first = try await rig.setUpProtected("a", sampleContent(5))
        let second = try await rig.setUpProtected("b", sampleContent(5))
        for index in 0..<255 { rig.grants.end("other-\(index)", reason: .updated) }
        let response = await rig.call(.unprotect(selection: FileSelection(paths: [first.path, second.path])))
        guard case .unprotected(let entries) = response else {
            Issue.record("expected both files to be exported, got \(response)")
            return
        }
        #expect(entries.map(\.file.id) == [first.id, second.id])
    }

    @Test func lockDuringUnprotectPromptPreventsKeyUse() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("a", sampleContent(5))
        let grants = rig.grants
        rig.unlocker.set(.approveAfter { grants.endForScreenLock() })
        let response = await rig.call(.unprotect(selection: FileSelection(all: true)))
        #expect(isErrorCode(response, .denied))
        #expect(rig.unlocker.unwrappedIDs.withLock { $0.isEmpty })
        #expect(isSymlink(rig.linkPath(entry)))
        #expect(rig.storedFile(entry)?.state == .active)
    }

    @Test(arguments: [false, true])
    func revocationDuringUnwrapWipesKeyAndStopsBatch(_ unprotect: Bool) async throws {
        let rig = try ControlRig()
        let first = try await rig.setUpProtected("a", sampleContent(5))
        let second = try await rig.setUpProtected("b", sampleContent(5))
        let selection = FileSelection(paths: [first.path, second.path])
        let grants = rig.grants
        let observed = Mutex<SecureBytes?>(nil)
        rig.unlocker.afterUnwrap.withLock {
            $0 = { key in
                observed.withLock { $0 = key }
                grants.endAll(reason: .lock)
            }
        }
        let request: ControlRequest = unprotect ? .unprotect(selection: selection) : .approve(selection: selection, seconds: 60)
        #expect(isErrorCode(await rig.call(request), .denied))
        #expect(rig.unlocker.unwrappedIDs.withLock { $0 } == [first.id])
        let key = try #require(observed.withLock { $0 })
        #expect(throws: SecureBytesError.wiped) { try key.withUnsafeBytes { _ in } }
        #expect(grants.liveGrants().isEmpty)
        for entry in [first, second] {
            #expect(isSymlink(rig.linkPath(entry)))
            #expect(rig.storedFile(entry)?.state == .active)
        }
    }

    @Test func disconnectBeforeRenameRemovesStagedPlaintext() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("a", sampleContent(5))
        let directory = rig.linkPath(entry).deletingLastPathComponent()
        @Sendable func staged() -> Bool {
            let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))
            return names?.contains { $0.hasPrefix(".a.shisa-unprotect-") } == true
        }
        let peer = FakePeer(disconnected: staged)
        let handler = rig.handler
        Thread { handler.handle(.unprotect(selection: FileSelection(all: true)), peer: peer) }.start()
        #expect(await peer.waitForResponses(1))
        #expect(isErrorCode(peer.sent.last ?? .ok, .denied))
        #expect(rig.unlocker.unwrappedIDs.withLock { $0 } == [entry.id])
        #expect(!staged())
        #expect(isSymlink(rig.linkPath(entry)))
        #expect(rig.storedFile(entry)?.state == .active)
    }

    @Test func disconnectDuringUnwrapPreventsExport() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("a", sampleContent(5))
        let peer = FakePeer()
        rig.unlocker.afterUnwrap.withLock { $0 = { _ in peer.close() } }
        let handler = rig.handler
        Thread { handler.handle(.unprotect(selection: FileSelection(all: true)), peer: peer) }.start()
        #expect(await peer.waitForResponses(1))
        #expect(isErrorCode(peer.sent.last ?? .ok, .denied))
        #expect(isSymlink(rig.linkPath(entry)))
        #expect(rig.storedFile(entry)?.state == .active)
    }

    @Test func selectedTimeAppliesToOneApproval() async throws {
        let rig = try ControlRig(config: Config(windowSeconds: 60))
        let entry = try await rig.setUpProtected("a", sampleContent(5))
        let selection = FileSelection(paths: [entry.path])
        rig.unlocker.set(.approveFor(1800))
        let before = Date()
        guard case .granted(let infos) = await rig.call(.approve(selection: selection, seconds: nil)) else {
            Issue.record("expected grants")
            return
        }
        #expect(infos[0].until >= before.addingTimeInterval(1800))
        #expect(infos[0].until <= Date().addingTimeInterval(1800))
        rig.unlocker.set(.approve)
        #expect(isGranted(await rig.call(.approve(selection: selection, seconds: nil))))
        #expect(rig.unlocker.calls.withLock { $0.map(\.requestedSeconds) } == [60, 60])
    }

    @Test func approveIsCappedByTheConfiguredMaximum() async throws {
        let rig = try ControlRig(config: Config(maxApproveSeconds: 30))
        let entry = try await rig.setUpProtected("a", sampleContent(5))
        let before = Date()
        guard case .granted(let infos) = await rig.call(.approve(selection: FileSelection(paths: [entry.path]), seconds: 100_000)) else {
            Issue.record("expected grants")
            return
        }
        #expect(infos[0].until.timeIntervalSince(before) <= 40)
        #expect(rig.unlocker.calls.withLock { $0[0].requestedSeconds } == 30)
    }

    @Test(arguments: [
        ApprovalResult.denied, .cancelled, .timedOut, .failed(message: "no touch"),
    ])
    func noApprovalMeansNoGrantAndNoPlaintext(_ result: ApprovalResult) async throws {
        let rig = try ControlRig()
        let content = sampleContent(30)
        let entry = try await rig.setUpProtected("a", content)
        rig.unlocker.set(.refuse(result))
        let selection = FileSelection(paths: [entry.path])
        let approve = await rig.call(.approve(selection: selection, seconds: 60))
        let lease = FakePeer()
        rig.handler.handle(.lease(selection: selection, seconds: 60, endOnLock: false, command: ["x"]), peer: lease)
        let unprotect = await rig.call(.unprotect(selection: selection))

        for response in [approve, lease.sent.last ?? .ok, unprotect] {
            switch result {
            case .failed: #expect(isErrorCode(response, .failure))
            default: #expect(isErrorCode(response, .denied))
            }
        }
        #expect(rig.grants.liveGrants().isEmpty)
        #expect(rig.unlocker.callCount == 3)
        #expect(isSymlink(rig.linkPath(entry)))
        #expect(rig.entries.count == 1)
        #expect(rig.storedFile(entry)?.state == .active)
    }

    @Test func unknownSelectionsAreNotFoundAndDoNotPrompt() async throws {
        let rig = try ControlRig()
        try await rig.setUpProtected("a", sampleContent(5), groups: ["g"])
        #expect(isErrorCode(await rig.call(.approve(selection: FileSelection(paths: ["~/nope"]), seconds: 5)), .notFound))
        #expect(isErrorCode(await rig.call(.approve(selection: FileSelection(groups: ["other"]), seconds: 5)), .notFound))
        #expect(isErrorCode(await rig.call(.approve(selection: FileSelection(), seconds: 5)), .notFound))
        #expect(isErrorCode(await rig.call(.approve(selection: FileSelection(all: true), seconds: 0)), .usage))
        #expect(rig.unlocker.callCount == 0)
    }

    @Test func lockEndsEveryGrantAndAudits() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("a", sampleContent(5))
        #expect(isGranted(await rig.call(.approve(selection: FileSelection(all: true), seconds: 60))))
        #expect(await rig.call(.lock) == .ok)
        #expect(rig.grants.liveGrant(entry.id) == nil)
        let events = AuditLog.entries(at: rig.paths.auditLog).compactMap { $0["event"] }
        #expect(events.contains(.string("lock")))
        #expect(events.contains(.string("grant_end")))
    }

    @Test func unprotectWritesAPlainFileAndMarksTheFileDeleted() async throws {
        let rig = try ControlRig()
        let first = sampleContent(70)
        let second = sampleContent(71)
        let a = try await rig.setUpProtected("a", first)
        let b = try await rig.setUpProtected("b", second)
        let response = await rig.call(.unprotect(selection: FileSelection(all: true)))
        guard case .unprotected(let unprotected) = response else {
            Issue.record("expected unprotected entries, got \(response)")
            return
        }
        #expect(Set(unprotected.map(\.file.id)) == Set([a.id, b.id]))
        #expect(unprotected.allSatisfy { $0.file.state == .deleted })
        #expect(rig.unlocker.callCount == 1)
        for (entry, content) in [(a, first), (b, second)] {
            let link = rig.linkPath(entry)
            #expect(!isSymlink(link))
            #expect(try Data(contentsOf: link) == content)
            #expect(try posixMode(link) == 0o600)
            #expect(rig.storedFile(entry)?.state == .deleted, "the ciphertext stays until purge")
        }
        #expect(rig.entries.isEmpty)
        #expect(try rig.store.database.catalog().links.isEmpty)
    }

    @Test func unprotectRefusesAPlainFileInPlaceOfTheLinkWithoutPrompting() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("a", sampleContent(5))
        let link = rig.linkPath(entry)
        try FileManager.default.removeItem(at: link)
        try Data("newer".utf8).write(to: link)
        #expect(isErrorCode(await rig.call(.unprotect(selection: FileSelection(paths: [entry.path]))), .failure))
        #expect(rig.unlocker.callCount == 0)
        #expect(try Data(contentsOf: link) == Data("newer".utf8))
        #expect(rig.entries.count == 1)
    }

    @Test func leaseGrantsThenEndsWhenTheClientCloses() async throws {
        let rig = try ControlRig()
        let content = sampleContent(25)
        let entry = try await rig.setUpProtected("a", content)
        rig.unlocker.set(.approveFor(5))
        let peer = FakePeer()
        let finished = Mutex(false)
        let thread = Thread {
            rig.handler.handle(
                .lease(selection: FileSelection(paths: [entry.path]), seconds: nil, endOnLock: false, command: ["sh", "-c", "cat"]),
                peer: peer
            )
            finished.withLock { $0 = true }
        }
        thread.start()
        #expect(await peer.waitForResponses(1))
        guard case .granted(let infos)? = peer.sent.first else {
            Issue.record("expected grants, got \(peer.sent)")
            return
        }
        #expect(infos.count == 1)
        #expect(infos[0].source == .run)
        #expect(infos[0].leaseID != nil)
        #expect(infos[0].until > Date().addingTimeInterval(900))
        #expect(rig.lastRequest?.reason == .run(commandLine: ["sh", "-c", "cat"], endOnLock: false))
        #expect(rig.liveContent(entry) == content)
        #expect(!finished.withLock { $0 })

        peer.close()
        #expect(waitUntil { finished.withLock { $0 } })
        #expect(rig.grants.liveGrant(entry.id) == nil)
        let events = AuditLog.entries(at: rig.paths.auditLog)
        let start = events.first { $0["event"] == .string("lease_start") }
        #expect(start?["command"] == .array([.string("sh"), .string("-c"), .string("cat")]))
        #expect(events.contains { $0["event"] == .string("lease_end") })
    }

    @Test func leaseEndsAtItsCap() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("a", sampleContent(5))
        let peer = FakePeer()
        rig.handler.handle(
            .lease(selection: FileSelection(paths: [entry.path]), seconds: 1, endOnLock: false, command: ["x"]), peer: peer
        )
        #expect(peer.sent.count == 2)
        #expect(peer.sent.last == .leaseEnded(reason: .expired))
        #expect(rig.grants.liveGrant(entry.id) == nil)
    }

    @Test func lockEndsALeaseAndTellsTheClient() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("a", sampleContent(5))
        let peer = FakePeer()
        let thread = Thread {
            rig.handler.handle(
                .lease(selection: FileSelection(paths: [entry.path]), seconds: nil, endOnLock: false, command: ["x"]), peer: peer
            )
        }
        thread.start()
        #expect(await peer.waitForResponses(1))
        #expect(await rig.call(.lock) == .ok)
        #expect(await peer.waitForResponses(2))
        #expect(peer.sent.last == .leaseEnded(reason: .lock))
    }

    @Test(arguments: SessionEvent.allCases)
    func aSessionEventEndsAnEndOnLockLeaseWithItsOwnReason(_ event: SessionEvent) async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("a", sampleContent(5))
        let peer = FakePeer()
        let thread = Thread {
            rig.handler.handle(
                .lease(selection: FileSelection(paths: [entry.path]), seconds: nil, endOnLock: true, command: ["x"]), peer: peer
            )
        }
        thread.start()
        #expect(await peer.waitForResponses(1))
        #expect(rig.lastRequest?.reason == .run(commandLine: ["x"], endOnLock: true))
        SessionEventHandler(grants: rig.grants, audit: nil) { _ in nil }.handle(event)
        #expect(await peer.waitForResponses(2))
        #expect(peer.sent.last == .leaseEnded(reason: try #require(GrantEndReason(rawValue: event.rawValue))))
        #expect(waitUntil {
            AuditLog.entries(at: rig.paths.auditLog).contains { $0["event"] == .string("lease_end") && $0["reason"] == .string(event.rawValue) }
        })
    }

    @Test func leaseRequiresACommandAndApproval() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("a", sampleContent(5))
        let peer = FakePeer()
        rig.handler.handle(.lease(selection: FileSelection(paths: [entry.path]), seconds: nil, endOnLock: false, command: []), peer: peer)
        #expect(isErrorCode(peer.sent.last ?? .ok, .usage))
        #expect(rig.unlocker.callCount == 0)
    }

    @Test func aClientThatLeavesDuringThePromptCancelsIt() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("a", sampleContent(5))
        rig.unlocker.set(.waitForCancel)
        let peer = FakePeer()
        let thread = Thread {
            rig.handler.handle(.approve(selection: FileSelection(paths: [entry.path]), seconds: 60), peer: peer)
        }
        thread.start()
        #expect(waitUntil { rig.unlocker.callCount == 1 })
        peer.close()
        #expect(waitUntil { rig.unlocker.cancelled.withLock { $0 } })
        #expect(waitUntil { !peer.sent.isEmpty })
        #expect(rig.grants.liveGrants().isEmpty)
    }

    @Test func reloadAppliesSettingsBeforeReplyAndKeepsThemAfterAnInvalidEdit() async throws {
        let rig = try ControlRig()
        let config = Config(gateMode: .retry, windowSeconds: 120, holdSeconds: 5, openQueueSeconds: 40,
                            denyCooloffSeconds: 8, maxApproveSeconds: 55, maxLeaseSeconds: 70, linkCheckSeconds: 12)
        try config.save(to: rig.paths.configFile)

        #expect(await rig.call(.reload) == .ok)
        #expect(rig.gate.settings == GateSettings(config: config))
        #expect(rig.handler.linkCheckSeconds == 12)

        try FileIO.atomicWrite(Data(#"{"window_seconds":"invalid"}"#.utf8), to: rig.paths.configFile)
        #expect(await rig.call(.reload) == .error(code: .failure, message: "Shisa could not reload its settings."))
        #expect(rig.gate.settings == GateSettings(config: config))
        #expect(rig.handler.linkCheckSeconds == 12)
    }

    @Test func noGrantOrPlaintextExistsWithoutAnApproval() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("a", sampleContent(64))
        _ = await rig.call(.status)
        _ = await rig.call(.list)
        _ = await rig.call(.lock)
        #expect(rig.grants.liveGrants().isEmpty)
        #expect(rig.unlocker.callCount == 0)

        #expect(entryOf(await rig.call(.update(path: entry.path, content: sampleContent(10)))) != nil)
        #expect(rig.unlocker.callCount == 1)
        #expect(rig.grants.liveGrants().isEmpty, "an approved update makes nothing readable")
    }
}

func isGranted(_ response: ControlResponse) -> Bool {
    if case .granted = response { return true }
    return false
}

func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        usleep(5_000)
    }
    return condition()
}

func contentsOf(_ secure: SecureBytes) throws -> Data {
    try secure.withUnsafeBytes { Data($0) }
}

func isSymlink(_ url: URL) -> Bool {
    (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path(percentEncoded: false))) != nil
}

func posixMode(_ url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
    return (attributes[.posixPermissions] as? Int ?? 0) & 0o777
}
