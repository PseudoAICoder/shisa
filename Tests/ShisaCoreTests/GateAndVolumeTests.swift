import CryptoKit
import Darwin
import Dispatch
import Foundation
import Synchronization
import System
import Testing
@testable import ShisaCore

final class ScriptedApprover: Approver {
    enum Step: Sendable {
        case approve
        case deny
        case after(Double, ApprovalResult, started: DispatchSemaphore? = nil)
    }

    let step: Mutex<Step>
    let calls = Mutex(0)
    let requests = Mutex<[ApprovalRequest]>([])

    init(_ step: Step) {
        self.step = Mutex(step)
    }

    func set(_ new: Step) {
        step.withLock { $0 = new }
    }

    var callCount: Int { calls.withLock { $0 } }

    func approve(_ request: ApprovalRequest) async -> ApprovalResult {
        calls.withLock { $0 += 1 }
        requests.withLock { $0.append(request) }
        switch step.withLock({ $0 }) {
        case .approve: return .approved
        case .deny: return .denied
        case .after(let seconds, let result, let started):
            started?.signal()
            do {
                try await Task.sleep(for: .seconds(seconds))
            } catch {
                return .cancelled
            }
            return result
        }
    }
}

final class GateFixture {
    let home: TempHome
    let keys: TestKeys
    let approver: ScriptedApprover
    let unlocker: any Unlocker
    let grants: GrantTable
    let gate: Gate
    let volume: VaultVolume
    let audit: AuditLog
    let vault: TestVault
    var entries: [Entry] = []
    var contents: [String: Data] = [:]

    struct Entry {
        let id: String
        let linkID: String
        let path: String
        let name: String
        let size: Int
        let added: Date
    }

    init(step: ScriptedApprover.Step = .approve, settings: GateSettings, coolOff: Int = 30, sizes: [Int] = [116, 3389],
         events: (any EventReporter)? = nil, accessSeconds: Int? = nil, sharedPromptQueue: Bool = false,
         isScreenLocked: @escaping @Sendable () -> Bool = { false }) throws {
        home = try TempHome()
        let vault = try TestVault(paths: home.paths)
        self.vault = vault
        keys = vault.keys
        approver = ScriptedApprover(step)
        grants = GrantTable(coolOffSeconds: coolOff)
        audit = AuditLog(url: home.paths.auditLog)
        for size in sizes {
            let url = home.url.appending(path: "f\(size)")
            let content = randomContent(size)
            try writeFile(content, at: url)
            let added = try vault.store.protect(url)
            let link = added.links[0]
            entries.append(Entry(id: added.file.id, linkID: link.id, path: link.path, name: added.file.name, size: added.file.size,
                                 added: added.file.added))
            contents[added.file.id] = content
        }
        let database = vault.database
        let direct = ApproverUnlocker(approver: approver, deviceKey: keys.device, accessSeconds: accessSeconds)
        let unlocker: any Unlocker = sharedPromptQueue ? SerialUnlocker(direct, isScreenLocked: isScreenLocked) : direct
        self.unlocker = unlocker
        gate = Gate(grants: grants, unlocker: unlocker, audit: audit,
                    ownerUID: getuid(), settings: settings, events: events) { id in
            try database.document(fileID: id)
        }
        volume = VaultVolume(paths: home.paths, catalog: try database.catalog(), grants: grants, gate: gate)
    }

    func ref(_ entry: Entry) -> FileRef { FileRef(id: entry.id, path: entry.path) }

    func path(_ entry: Entry) -> String { "/\(entry.linkID)/\(entry.name)" }

    func events(_ event: AuditEvent) -> Int {
        AuditLog.entries(at: audit.url).filter { $0["event"] == .string(event.rawValue) }.count
    }

    func readAll(handle: UInt64, size: Int) -> Result<Data, Errno> {
        var buffer = [UInt8](repeating: 0, count: size + 10)
        let result = buffer.withUnsafeMutableBytes { volume.read(handle: handle, offset: 0, into: $0) }
        return result.map { Data(buffer[0..<$0]) }
    }
}

func runBlocking<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        Thread.detachNewThread { continuation.resume(returning: body()) }
    }
}

extension Gate {
    func openOnWorker(_ file: FileRef, callerUID: uid_t,
                      companions: @escaping @Sendable () -> Companions = { .none }) async -> GateDecision {
        await runBlocking { self.open(file, callerUID: callerUID, companions: companions) }
    }
}

private extension VaultVolume {
    func openOnWorker(path: String, flags: Int32, callerUID: uid_t) async -> Result<UInt64, Errno> {
        await runBlocking { self.open(path: path, flags: flags, callerUID: callerUID) }
    }
}

func concurrently<T: Sendable>(_ bodies: [@Sendable () -> T]) async -> [T] {
    await withTaskGroup(of: (Int, T).self) { group in
        for (position, body) in bodies.enumerated() {
            group.addTask { (position, await runBlocking(body)) }
        }
        var results: [(Int, T)] = []
        for await result in group { results.append(result) }
        return results.sorted { $0.0 < $1.0 }.map(\.1)
    }
}

@Suite struct GateTests {
    let hold = GateSettings(mode: .hold, hold: 1.5, window: 5)

    @Test(arguments: SessionEvent.allCases)
    func sessionChangeDuringDecryptionRevokesTheOpen(_ event: SessionEvent) async throws {
        let fixture = try GateFixture(settings: hold)
        let file = fixture.ref(fixture.entries[0])
        let database = fixture.vault.database
        let handler = SessionEventHandler(grants: fixture.grants, audit: nil) { _ in nil }
        let gate = Gate(grants: fixture.grants, unlocker: fixture.unlocker, audit: nil, ownerUID: getuid(), settings: hold) { id in
            let document = try database.document(fileID: id)
            handler.handle(event)
            return document
        }
        #expect(await gate.openOnWorker(file, callerUID: getuid()) == .refused(.denied))
        #expect(fixture.grants.liveGrants().isEmpty)
        #expect(!fixture.grants.inCoolOff(file.id))
    }

    @Test(arguments: [true, false])
    func approvalChecksRemainingWaitersAfterDocumentLoad(joined: Bool) async throws {
        let fixture = try GateFixture(settings: hold)
        let file = fixture.ref(fixture.entries[0])
        let database = fixture.vault.database
        let grants = fixture.grants
        let loading = DispatchSemaphore(value: 0)
        let joining = DispatchSemaphore(value: 0)
        let active = Mutex(true)
        let current = Mutex<Gate?>(nil)
        let gate = Gate(grants: grants, unlocker: fixture.unlocker, audit: nil, ownerUID: getuid(), settings: hold) { id in
            let document = try database.document(fileID: id)
            loading.signal()
            if joined { #expect(joining.wait(timeout: .now() + 2) == .success) }
            current.withLock { $0?.cancelAbandonedOpens() }
            active.withLock { $0 = false }
            return document
        }
        current.withLock { $0 = gate }
        defer { current.withLock { $0 = nil } }
        let results = await concurrently([
            { @Sendable in
                let decision = gate.authorize(file, callerUID: getuid(), epoch: grants.approvalEpoch,
                                              canPrompt: { active.withLock { $0 } }, companions: { .none })
                if case .granted = decision { return true }
                return false
            },
            { @Sendable in
                guard joined, loading.wait(timeout: .now() + 2) == .success else { return false }
                let decision = gate.authorize(file, callerUID: getuid(), epoch: grants.approvalEpoch, canPrompt: {
                    joining.signal()
                    return true
                }, companions: { .none })
                if case .granted = decision { return true }
                return false
            },
        ])
        #expect(results[1] == joined)
        #expect((grants.liveGrant(file.id) != nil) == joined)
        #expect(!grants.inCoolOff(file.id))
        #expect(fixture.approver.callCount == 1)
    }

    @Test func approvalCreatesAGrantForTheWindow() async throws {
        let fixture = try GateFixture(settings: hold)
        let entry = fixture.entries[0]
        #expect(await fixture.gate.openOnWorker(fixture.ref(entry), callerUID: getuid()) == .granted)
        #expect(fixture.grants.liveGrant(entry.id) != nil)
        #expect(fixture.gate.open(fixture.ref(entry), callerUID: getuid()) == .granted)
        #expect(fixture.approver.callCount == 1)
        #expect(fixture.events(.prompt) == 1)
        #expect(fixture.events(.openServed) == 2)
    }

    @Test func foreignUIDIsRefusedWithoutAPrompt() throws {
        let fixture = try GateFixture(settings: hold)
        let entry = fixture.entries[0]
        #expect(fixture.gate.open(fixture.ref(entry), callerUID: getuid() + 1) == .refused(.foreignUID))
        #expect(fixture.gate.open(fixture.ref(entry), callerUID: 0) == .refused(.foreignUID))
        #expect(fixture.approver.callCount == 0)
        #expect(fixture.events(.foreignUIDReject) == 2)
    }

    @Test(arguments: [GateMode.hold, .retry])
    func lockedScreenDeniesWithoutQueuingOrStartingCoolOff(_ mode: GateMode) async throws {
        let locked = Mutex(true)
        let fixture = try GateFixture(settings: GateSettings(mode: mode, hold: 1, window: 5), sharedPromptQueue: true,
                                      isScreenLocked: { locked.withLock { $0 } })
        let file = fixture.ref(fixture.entries[0])
        #expect(fixture.gate.open(file, callerUID: getuid()) == .refused(.denied))
        #expect(fixture.events(.denied) == 1)
        #expect(fixture.events(.prompt) == 0)
        #expect(fixture.approver.callCount == 0)
        locked.withLock { $0 = false }
        fixture.gate.updateSettings(hold)
        #expect(await fixture.gate.openOnWorker(file, callerUID: getuid()) == .granted)
        #expect(fixture.approver.callCount == 1)
    }

    @Test func lockedScreenRejectsAWindowGrantBeforeTheLockNotificationArrives() async throws {
        let locked = Mutex(false)
        let fixture = try GateFixture(settings: hold, sharedPromptQueue: true, isScreenLocked: { locked.withLock { $0 } })
        let file = fixture.ref(fixture.entries[0])
        #expect(await fixture.gate.openOnWorker(file, callerUID: getuid()) == .granted)
        locked.withLock { $0 = true }
        #expect(fixture.gate.open(file, callerUID: getuid()) == .refused(.denied))
        #expect(fixture.approver.callCount == 1)
    }

    @Test(arguments: [GrantSource.approve, .run], [true, false])
    func grantKeepsItsLockPolicy(_ source: GrantSource, _ endOnLock: Bool) throws {
        let fixture = try GateFixture(settings: hold, sharedPromptQueue: true, isScreenLocked: { true })
        let file = fixture.ref(fixture.entries[0])
        let until = Date().addingTimeInterval(60)
        let expiry: GrantExpiry = source == .run ? .lease(id: UUID(), cap: until) : .at(until)
        fixture.grants.add(fileID: file.id, plaintext: try SecureBytes(count: 8), source: source,
                           expiry: expiry, endOnLock: endOnLock)
        #expect(fixture.gate.open(file, callerUID: getuid()) == (endOnLock ? .refused(.denied) : .granted))
        #expect(fixture.approver.callCount == 0)
    }

    @Test func lateScreenLockDoesNotStartCoolOff() async throws {
        let fixture = try GateFixture(step: .after(0, .screenLocked), settings: hold)
        let file = fixture.ref(fixture.entries[0])
        #expect(await fixture.gate.openOnWorker(file, callerUID: getuid()) == .refused(.denied))
        fixture.approver.set(.approve)
        #expect(await fixture.gate.openOnWorker(file, callerUID: getuid()) == .granted)
    }

    @Test func lockBeforePromptDeniesInsteadOfTimingOut() async throws {
        let locked = Mutex(false)
        let fixture = try GateFixture(settings: hold, sharedPromptQueue: true, isScreenLocked: { locked.withLock { $0 } })
        let file = fixture.ref(fixture.entries[0])
        let decision = await fixture.gate.openOnWorker(file, callerUID: getuid()) {
            locked.withLock { $0 = true }
            return .none
        }
        #expect(decision == .refused(.denied))
        #expect(fixture.events(.prompt) == 0)
        #expect(fixture.approver.callCount == 0)
    }

    @Test func denialStartsCoolOff() async throws {
        let fixture = try GateFixture(step: .deny, settings: hold)
        let entry = fixture.entries[0]
        #expect(await fixture.gate.openOnWorker(fixture.ref(entry), callerUID: getuid()) == .refused(.denied))
        fixture.approver.set(.approve)
        #expect(fixture.gate.open(fixture.ref(entry), callerUID: getuid()) == .refused(.coolOff))
        #expect(fixture.approver.callCount == 1)
        #expect(fixture.events(.cooloffReject) == 1)
        #expect(fixture.grants.liveGrant(entry.id) == nil)
    }

    @Test func unansweredPromptTimesOutAndCoolsOff() async throws {
        let fixture = try GateFixture(step: .after(30, .approved), settings: GateSettings(mode: .hold, hold: 0.5, window: 5))
        let entry = fixture.entries[0]
        let start = Date()
        #expect(await fixture.gate.openOnWorker(fixture.ref(entry), callerUID: getuid()) == .refused(.timedOut))
        #expect(Date().timeIntervalSince(start) < 6)
        #expect(fixture.grants.inCoolOff(entry.id))
        #expect(fixture.events(.timeout) == 1)
    }

    @Test func opensOfOneFileJoinAndOtherFilesQueue() async throws {
        let fixture = try GateFixture(step: .after(0.4, .approved), settings: GateSettings(mode: .hold, hold: 3, window: 5))
        let a = fixture.ref(fixture.entries[0])
        let b = fixture.ref(fixture.entries[1])
        let gate = fixture.gate
        let uid = getuid()
        let start = Date()
        let bodies: [@Sendable () -> (GateDecision, Date)] = [
            { (gate.open(a, callerUID: uid), Date()) },
            { (gate.open(a, callerUID: uid), Date()) },
            { Thread.sleep(forTimeInterval: 0.05); return (gate.open(b, callerUID: uid), Date()) },
        ]
        let results = await concurrently(bodies)
        #expect(results.allSatisfy { $0.0 == .granted })
        #expect(fixture.approver.callCount == 2)
        let bDone = results[2].1.timeIntervalSince(start)
        #expect(bDone >= 0.75, "B's prompt waited for A's: \(bDone) s")
    }

    @Test func queuedOpenGivesUpWithoutShowingItsPrompt() async throws {
        let promptStarted = DispatchSemaphore(value: 0)
        let settings = GateSettings(mode: .hold, hold: 5, window: 5, queueWait: 10)
        let fixture = try GateFixture(step: .after(30, .approved, started: promptStarted), settings: settings)
        let active = fixture.ref(fixture.entries[0])
        let queued = fixture.ref(fixture.entries[1])
        let gate = fixture.gate
        let approver = fixture.approver
        let uid = getuid()
        let results: [GateDecision?] = await concurrently([
            { gate.open(active, callerUID: uid) },
            {
                guard promptStarted.wait(timeout: .now() + .seconds(15)) == .success else { return nil }
                var queuedSettings = settings
                queuedSettings.queueWait = 0.5
                gate.updateSettings(queuedSettings)
                return gate.open(queued, callerUID: uid)
            },
        ])
        #expect(results[1] != nil, "The first prompt did not start.")
        #expect(results == [.refused(.timedOut), .refused(.timedOut)])
        #expect(approver.callCount == 1)
        #expect(fixture.grants.inCoolOff(active.id))
        #expect(!fixture.grants.inCoolOff(queued.id))
    }

    @Test func anOpenThatTimesOutBehindAnotherPromptNeverShowsAndStartsNoCoolOff() async throws {
        let settings = GateSettings(mode: .hold, hold: 1, window: 5, queueWait: 0.5)
        let fixture = try GateFixture(step: .after(1.5, .approved), settings: settings, sharedPromptQueue: true)
        let entry = fixture.entries[0]
        let unlocker = fixture.unlocker
        let other = Task {
            await unlocker.unlock(ApprovalRequest(files: [], reason: .update, requestedSeconds: 0, created: Date()))
        }
        while fixture.approver.callCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
        let start = Date()
        #expect(await fixture.gate.openOnWorker(fixture.ref(entry), callerUID: getuid()) == .refused(.timedOut))
        #expect(Date().timeIntervalSince(start) < 1.2, "the open waits at most open_queue_seconds")
        #expect(!fixture.grants.inCoolOff(entry.id))
        let timeouts = AuditLog.entries(at: fixture.audit.url).filter { $0["event"] == .string("timeout") }
        #expect(timeouts.count == 1 && timeouts[0]["queued"] == .bool(true))
        _ = await other.value
        #expect(fixture.approver.callCount == 1, "the open's prompt never showed")
        fixture.approver.set(.approve)
        #expect(await fixture.gate.openOnWorker(fixture.ref(entry), callerUID: getuid()) == .granted)
    }

    @Test func aPromptGetsItsFullAnswerTimeAfterWaitingBehindAnotherPrompt() async throws {
        let settings = GateSettings(mode: .hold, hold: 0.6, window: 5, queueWait: 3)
        let fixture = try GateFixture(step: .after(1, .approved), settings: settings, sharedPromptQueue: true)
        let unlocker = fixture.unlocker
        let other = Task {
            await unlocker.unlock(ApprovalRequest(files: [], reason: .update, requestedSeconds: 0, created: Date()))
        }
        while fixture.approver.callCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        fixture.approver.set(.after(0.2, .approved))

        let gate = fixture.gate
        let file = fixture.ref(fixture.entries[0])
        let open: @Sendable () -> GateDecision = { gate.open(file, callerUID: getuid()) }
        let opened = await concurrently([open])
        #expect(opened == [.granted])
        #expect(fixture.approver.callCount == 2)
        _ = await other.value
    }

    @Test func retryModeReturnsAtOnceAndGrantsLater() async throws {
        let fixture = try GateFixture(step: .after(0.2, .approved), settings: GateSettings(mode: .retry, hold: 2, window: 5))
        let entry = fixture.ref(fixture.entries[0])
        let start = Date()
        #expect(fixture.gate.open(entry, callerUID: getuid()) == .refused(.awaitingApproval))
        #expect(Date().timeIntervalSince(start) < 0.1)
        #expect(fixture.gate.open(entry, callerUID: getuid()) == .refused(.awaitingApproval))
        var decision = GateDecision.refused(.awaitingApproval)
        let deadline = Date().addingTimeInterval(5)
        while decision == .refused(.awaitingApproval), Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
            decision = fixture.gate.open(entry, callerUID: getuid())
        }
        #expect(decision == .granted)
        #expect(Date().timeIntervalSince(start) >= 0.2)
        #expect(fixture.approver.callCount == 1)
    }

    @Test func shutdownWakesWaiters() async throws {
        let fixture = try GateFixture(step: .after(30, .approved), settings: GateSettings(mode: .hold, hold: 20, window: 5))
        let entry = fixture.ref(fixture.entries[0])
        let gate = fixture.gate
        let uid = getuid()
        let start = Date()
        let bodies: [@Sendable () -> GateDecision] = [{ gate.open(entry, callerUID: uid) }]
        async let result = concurrently(bodies)
        try await Task.sleep(for: .milliseconds(200))
        gate.shutdown()
        let decisions = await result
        #expect(decisions == [GateDecision.refused(.shuttingDown)])
        #expect(Date().timeIntervalSince(start) < 10)
        #expect(gate.open(entry, callerUID: uid) == .refused(.shuttingDown))
    }
}

@Suite struct VolumeTests {
    @Test func layoutAndAttributes() throws {
        let fixture = try GateFixture(settings: GateSettings(mode: .hold, hold: 1, window: 5))
        let entry = fixture.entries[0]
        let names = try fixture.volume.directoryEntries(path: "/").get()
        #expect(Set(names) == Set([".", "..", VaultVolume.neverIndexName] + fixture.entries.map(\.linkID)))
        #expect(try fixture.volume.directoryEntries(path: "/\(entry.linkID)").get() == [".", "..", entry.name])
        let file = try fixture.volume.attributes(path: fixture.path(entry)).get()
        #expect(file.kind == .file && file.permissions == 0o600 && file.size == entry.size)
        #expect(file.time == entry.added)
        #expect(try fixture.volume.attributes(path: "/").get().permissions == 0o700)
        #expect(try fixture.volume.attributes(path: "/\(entry.linkID)").get().kind == .directory)
        #expect(throws: Errno.noSuchFileOrDirectory) { try fixture.volume.attributes(path: "/\(entry.linkID)/other").get() }
        #expect(throws: Errno.noSuchFileOrDirectory) { try fixture.volume.attributes(path: "/\(entry.id)/\(entry.name)").get() }
        #expect(throws: Errno.noSuchFileOrDirectory) { try fixture.volume.attributes(path: "/nope").get() }
        #expect(fixture.approver.callCount == 0, "attributes and listings never prompt")
    }

    @Test(arguments: [true, false])
    func heldReadChecksLockPolicyBeforeNotification(endOnLock: Bool) throws {
        let locked = Mutex(false)
        let settings = GateSettings(mode: .hold, hold: 1, window: 5)
        let fixture = try GateFixture(settings: settings, sharedPromptQueue: true, isScreenLocked: { locked.withLock { $0 } })
        let entry = fixture.entries[0]
        fixture.grants.add(fileID: entry.id, plaintext: try SecureBytes(count: 8), source: .approve,
                           expiry: .at(Date().addingTimeInterval(60)), endOnLock: endOnLock)
        let handle = try fixture.volume.open(path: fixture.path(entry), flags: O_RDONLY, callerUID: getuid()).get()
        defer { fixture.volume.release(handle: handle) }
        locked.withLock { $0 = true }
        let result = fixture.readAll(handle: handle, size: 8)
        if endOnLock {
            #expect(throws: Errno.permissionDenied) { try result.get() }
        } else {
            #expect(try result.get().count == 8)
        }
    }

    @Test func storedModeKeepsOwnerBitsOnly() {
        #expect(VaultVolume.filePermissions(0o644) == 0o600)
        #expect(VaultVolume.filePermissions(0o400) == 0o400)
        #expect(VaultVolume.filePermissions(0o200) == 0o600)
        #expect(VaultVolume.filePermissions(0o4755) == 0o700)
    }

    @Test func readsNeedAGatedHandleAndALiveGrant() async throws {
        let fixture = try GateFixture(settings: GateSettings(mode: .hold, hold: 1, window: 5))
        let entry = fixture.entries[1]
        #expect(throws: Errno.permissionDenied) { try fixture.readAll(handle: 42, size: 10).get() }
        let handle = try await fixture.volume.openOnWorker(path: fixture.path(entry), flags: O_RDONLY, callerUID: getuid()).get()
        #expect(try fixture.readAll(handle: handle, size: entry.size).get() == fixture.contents[entry.id])

        var part = [UInt8](repeating: 0, count: 100)
        let count = try part.withUnsafeMutableBytes { try fixture.volume.read(handle: handle, offset: entry.size - 40, into: $0).get() }
        #expect(count == 40)
        #expect(Data(part[0..<40]) == fixture.contents[entry.id]?.suffix(40))
        let beyond = try part.withUnsafeMutableBytes { try fixture.volume.read(handle: handle, offset: entry.size + 5, into: $0).get() }
        #expect(beyond == 0)

        fixture.grants.end(entry.id, reason: .lock)
        #expect(throws: Errno.permissionDenied) { try fixture.readAll(handle: handle, size: 10).get() }
        fixture.volume.release(handle: handle)
        #expect(fixture.volume.openHandleCount == 0)
    }

    @Test func writesAreReadOnly() throws {
        let fixture = try GateFixture(settings: GateSettings(mode: .hold, hold: 1, window: 5))
        let path = fixture.path(fixture.entries[0])
        for flags in [O_WRONLY, O_RDWR, O_RDONLY | O_TRUNC, O_RDONLY | O_APPEND, O_RDONLY | O_CREAT] {
            #expect(throws: Errno.readOnlyFileSystem) { try fixture.volume.open(path: path, flags: flags, callerUID: getuid()).get() }
        }
        #expect(fixture.approver.callCount == 0)
    }

    @Test func foreignOpenIsRefused() throws {
        let fixture = try GateFixture(settings: GateSettings(mode: .hold, hold: 1, window: 5))
        let path = fixture.path(fixture.entries[0])
        #expect(throws: Errno.permissionDenied) { try fixture.volume.open(path: path, flags: O_RDONLY, callerUID: 0).get() }
        #expect(fixture.approver.callCount == 0)
    }

    @Test func neverIndexFileIsEmptyAndUngated() throws {
        let fixture = try GateFixture(settings: GateSettings(mode: .hold, hold: 1, window: 5))
        let handle = try fixture.volume.open(path: "/" + VaultVolume.neverIndexName, flags: O_RDONLY, callerUID: 0).get()
        #expect(try fixture.readAll(handle: handle, size: 10).get() == Data())
        #expect(fixture.approver.callCount == 0)
    }

    @Test func replacingTheCatalogReportsFilesNoLongerActive() throws {
        let fixture = try GateFixture(settings: GateSettings(mode: .hold, hold: 1, window: 5))
        let removed = fixture.entries[0]
        _ = try fixture.vault.store.delete(fileID: removed.id)
        #expect(fixture.volume.replaceCatalog(try fixture.vault.database.catalog()) == [removed.id])
        #expect(throws: Errno.noSuchFileOrDirectory) { try fixture.volume.attributes(path: fixture.path(removed)).get() }
        #expect(throws: Errno.noSuchFileOrDirectory) {
            try fixture.volume.open(path: fixture.path(removed), flags: O_RDONLY, callerUID: getuid()).get()
        }
        #expect(!(try fixture.volume.directoryEntries(path: "/").get()).contains(removed.linkID))
        _ = try fixture.vault.store.undelete(fileID: removed.id)
        #expect(fixture.volume.replaceCatalog(try fixture.vault.database.catalog()).isEmpty)
        #expect(try fixture.volume.attributes(path: fixture.path(removed)).get().kind == .file)
    }

    @Test func eachLinkHasItsOwnFolderAndThePromptNamesWhereTheLinkIsNow() async throws {
        let fixture = try GateFixture(settings: GateSettings(mode: .hold, hold: 1, window: 5), sizes: [40])
        let entry = fixture.entries[0]
        let moved = fixture.home.url.appending(path: "moved-link")
        try FileManager.default.moveItem(at: fixture.vault.paths.expand(entry.path), to: moved)

        let names = try fixture.volume.directoryEntries(path: "/").get()
        #expect(Set(names) == Set([".", "..", VaultVolume.neverIndexName, entry.linkID]))
        let handle = try await fixture.volume.openOnWorker(path: fixture.path(entry), flags: O_RDONLY, callerUID: getuid()).get()
        #expect(try fixture.readAll(handle: handle, size: entry.size).get() == fixture.contents[entry.id])
        let prompts = AuditLog.entries(at: fixture.audit.url).filter { $0["event"] == .string("prompt") }
        #expect(prompts.map { $0["file"] } == [.string("~/moved-link")])
    }
}

@Suite struct AuditLogTests {
    @Test func writesOneObjectPerLineWithoutContent() throws {
        let home = try TempHome()
        let log = AuditLog(url: home.paths.auditLog)
        #expect(log.record(.prompt, file: "~/.aws/credentials"))
        #expect(log.record(.grantEnd, file: "~/.aws/credentials", ["reason": .string("expired")]))
        let entries = AuditLog.entries(at: home.paths.auditLog)
        #expect(entries.count == 2)
        #expect(entries[0]["event"] == .string("prompt"))
        #expect(entries[1]["reason"] == .string("expired"))
        #expect(entries.allSatisfy { $0["ts"] != nil && $0["file"] == .string("~/.aws/credentials") })
        #expect(try posixMode(home.paths.auditLog) == 0o600)
    }

    @Test func rotatesAndKeepsThreeFiles() throws {
        let home = try TempHome()
        let log = AuditLog(url: home.paths.auditLog, maxBytes: 300, keepFiles: 3)
        for n in 0..<40 {
            log.record(.openServed, file: "~/file-\(n)")
        }
        let directory = home.paths.logDirectory.path(percentEncoded: false)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory).sorted()
        #expect(names == ["audit.jsonl", "audit.jsonl.1", "audit.jsonl.2"])
        for name in names {
            let size = try FileManager.default.attributesOfItem(atPath: directory + "/" + name)[.size] as? Int ?? 0
            #expect(size <= 300)
        }
        #expect(AuditLog.entries(at: home.paths.auditLog).last?["file"] == .string("~/file-39"))
    }

    @Test func latestLinesReachIntoRotatedFilesInOrder() throws {
        let home = try TempHome()
        let log = AuditLog(url: home.paths.auditLog, maxBytes: 300, keepFiles: 3)
        for n in 0..<12 {
            log.record(.openServed, file: "~/file-\(n)")
        }
        let liveCount = AuditLog.entries(at: home.paths.auditLog).count
        let lines = AuditLog.latestLines(at: home.paths.auditLog, count: liveCount + 2, keepFiles: 3)
        let files = lines.compactMap { line -> String? in
            guard case .object(let object)? = try? ShisaJSON.decoder().decode(JSONValue.self, from: line),
                  case .string(let file)? = object["file"] else { return nil }
            return file
        }
        #expect(files == (12 - liveCount - 2..<12).map { "~/file-\($0)" })
        #expect(AuditLog.latestLines(at: home.paths.auditLog, count: 1000, keepFiles: 3).count <= 12)
        #expect(AuditLog.latestLines(at: home.paths.auditLog.appending(path: "missing"), count: 5).isEmpty)
    }
}

@Test func shutdownRevokesHeldReadsBeforeWaitingForExports() throws {
    let fixture = try GateFixture(settings: GateSettings(mode: .hold, hold: 5, window: 60))
    let entry = fixture.entries[1]
    let bytes = try SecureBytes(count: entry.size)
    fixture.grants.add(fileID: entry.id, plaintext: bytes, source: .open, expiry: .at(.distantFuture))
    let handle = try fixture.volume.open(path: fixture.path(entry), flags: O_RDONLY, callerUID: getuid()).get()
    defer { fixture.volume.release(handle: handle) }
    #expect(try fixture.readAll(handle: handle, size: entry.size).get().count == entry.size)
    let revoked = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    fixture.grants.observeEnds { _ in revoked.signal() }
    let gate = fixture.gate
    try fixture.grants.withPlaintextExport {
        Thread {
            gate.shutdown()
            finished.signal()
        }.start()
        try #require(revoked.wait(timeout: .now() + 5) == .success)
        #expect(bytes.wiped)
        #expect(throws: Errno.permissionDenied) { try fixture.readAll(handle: handle, size: 1).get() }
        #expect(finished.wait(timeout: .now()) == .timedOut)
    }
    #expect(finished.wait(timeout: .now() + 5) == .success)
    #expect(gate.shutdown().isEmpty)
}
