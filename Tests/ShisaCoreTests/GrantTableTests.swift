import Foundation
import Testing
@testable import ShisaCore

@Suite struct GrantTableTests {
    let clock = FakeClock()

    func bytes(_ size: Int = 16) throws -> SecureBytes {
        var data = fakeContent(size)
        return try SecureBytes(consuming: &data)
    }

    @Test func refusalPauseIsCappedAtStartupAndReload() {
        let table = GrantTable(clock: clock, coolOffSeconds: .max)
        table.recordDenial("a")
        table.setCoolOffSeconds(.max)
        table.recordDenial("b")
        clock.advance(by: 899)
        #expect(table.inCoolOff("a") && table.inCoolOff("b"))
        clock.advance(by: 1)
        #expect(!table.inCoolOff("a") && !table.inCoolOff("b"))
    }

    @Test func revocationRejectsAndWipesTheWholePendingBatch() throws {
        let table = GrantTable(clock: clock)
        let epoch = table.approvalEpoch
        let a = try bytes(), b = try bytes()
        let batch = [
            NewGrant(fileID: "a", plaintext: a, source: .open, expiry: .at(.distantFuture), endOnLock: false),
            NewGrant(fileID: "b", plaintext: b, source: .open, expiry: .at(.distantFuture)),
        ]
        table.endForScreenLock()
        let fresh = try bytes()
        table.add(fileID: "a", plaintext: fresh, source: .open, expiry: .at(.distantFuture))
        table.observeStarts { _ in Issue.record("a revoked batch must not start grants") }
        #expect(table.install(batch, epoch: epoch) == nil)
        #expect(a.wiped && b.wiped)
        #expect(table.liveGrant("a") === fresh)
        #expect(table.liveGrant("b") == nil)
    }

    @Test func cancelledApprovalCannotPublish() async throws {
        let table = GrantTable(clock: clock)
        let grant = NewGrant(fileID: "a", plaintext: try bytes(), source: .run, expiry: .at(.distantFuture))
        let result = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return table.install([grant], epoch: table.approvalEpoch)
        }.value
        #expect(result == nil)
        #expect(grant.plaintext.wiped)
        #expect(table.liveGrants().isEmpty)
    }

    @Test func grantExpiresAndIsWiped() throws {
        let table = GrantTable(clock: clock)
        let plaintext = try bytes()
        table.add(fileID: "a", plaintext: plaintext, source: .open, expiry: .at(clock.now().addingTimeInterval(60)))
        #expect(table.liveGrant("a") === plaintext)
        let generation = try #require(table.liveEntry("a")?.generation)
        clock.advance(by: 59)
        #expect(table.liveGrant("a") != nil)
        clock.advance(by: 1)
        #expect(table.liveGrant("a") == nil)
        #expect(plaintext.wiped)
        #expect(throws: SecureBytesError.wiped) { try plaintext.withUnsafeBytes { _ in } }
        #expect(table.takeExpired() == [EndedGrant(fileID: "a", source: .open, leaseID: nil, reason: .expired, generation: generation)])
        #expect(table.takeExpired().isEmpty)
    }

    @Test func leaseEndsItsGrantsOnly() throws {
        let table = GrantTable(clock: clock)
        let lease = UUID()
        let cap = clock.now().addingTimeInterval(8 * 3600)
        let a = try bytes(), b = try bytes(), c = try bytes()
        table.add(fileID: "a", plaintext: a, source: .run, expiry: .lease(id: lease, cap: cap))
        table.add(fileID: "b", plaintext: b, source: .run, expiry: .lease(id: lease, cap: cap))
        table.add(fileID: "c", plaintext: c, source: .approve, expiry: .at(cap))
        let ended = table.endLease(lease)
        #expect(ended.map(\.fileID) == ["a", "b"])
        #expect(ended.allSatisfy { $0.reason == .leaseEnded && $0.leaseID == lease })
        #expect(a.wiped && b.wiped && !c.wiped)
        #expect(table.liveGrant("c") != nil)
    }

    @Test func aLeaseReportsWhyItsFirstGrantEnded() throws {
        let table = GrantTable(clock: clock)
        let lease = UUID()
        let cap = clock.now().addingTimeInterval(100)
        table.add(fileID: "a", plaintext: try bytes(), source: .run, expiry: .lease(id: lease, cap: cap), endOnLock: true)
        table.add(fileID: "b", plaintext: try bytes(), source: .run, expiry: .lease(id: lease, cap: cap), endOnLock: true)
        #expect(table.takeLeaseEnd(lease) == nil)
        table.end("a", reason: .updated)
        #expect(table.takeLeaseEnd(lease) == nil)
        table.endForScreenLock(reason: .userSwitch)
        #expect(table.takeLeaseEnd(lease) == .updated)
    }

    @Test func aLeaseThatReachesItsCapReportsExpired() throws {
        let table = GrantTable(clock: clock)
        let lease = UUID()
        table.add(fileID: "a", plaintext: try bytes(), source: .run, expiry: .lease(id: lease, cap: clock.now().addingTimeInterval(10)))
        clock.advance(by: 10)
        #expect(table.takeLeaseEnd(lease) == .expired)
    }

    @Test func leaseCapExpires() throws {
        let table = GrantTable(clock: clock)
        table.add(fileID: "a", plaintext: try bytes(), source: .run, expiry: .lease(id: UUID(), cap: clock.now().addingTimeInterval(100)))
        clock.advance(by: 100)
        #expect(table.liveGrant("a") == nil)
        #expect(table.takeExpired().map(\.reason) == [.expired])
    }

    @Test func screenLockRules() throws {
        let table = GrantTable(clock: clock)
        let until = clock.now().addingTimeInterval(600)
        table.add(fileID: "open", plaintext: try bytes(), source: .open, expiry: .at(until))
        table.add(fileID: "approve", plaintext: try bytes(), source: .approve, expiry: .at(until))
        table.add(fileID: "run", plaintext: try bytes(), source: .run, expiry: .lease(id: UUID(), cap: until))
        table.add(fileID: "runLock", plaintext: try bytes(), source: .run, expiry: .lease(id: UUID(), cap: until), endOnLock: true)
        table.add(fileID: "openFlagFalse", plaintext: try bytes(), source: .open, expiry: .at(until), endOnLock: false)
        let ended = table.endForScreenLock()
        #expect(Set(ended.map(\.fileID)) == ["open", "approve", "runLock", "openFlagFalse"])
        #expect(ended.allSatisfy { $0.reason == .screenLock })
        #expect(table.liveGrants().map(\.fileID) == ["run"])
    }

    @Test func userSwitchEndsGrantsByTheScreenLockRules() throws {
        let table = GrantTable(clock: clock)
        let until = clock.now().addingTimeInterval(600)
        table.add(fileID: "open", plaintext: try bytes(), source: .open, expiry: .at(until))
        table.add(fileID: "run", plaintext: try bytes(), source: .run, expiry: .lease(id: UUID(), cap: until))
        let ended = table.endForScreenLock(reason: .userSwitch)
        #expect(ended.map(\.fileID) == ["open"])
        #expect(ended.map(\.reason.rawValue) == ["user_switch"])
        #expect(table.liveGrants().map(\.fileID) == ["run"])
    }

    @Test func endAllAndEndOne() throws {
        let table = GrantTable(clock: clock)
        let until = clock.now().addingTimeInterval(600)
        let a = try bytes()
        table.add(fileID: "a", plaintext: a, source: .open, expiry: .at(until))
        table.add(fileID: "b", plaintext: try bytes(), source: .approve, expiry: .at(until))
        let generation = try #require(table.liveEntry("a")?.generation)
        #expect(table.end("a", reason: .updated) == [EndedGrant(fileID: "a", source: .open, leaseID: nil, reason: .updated, generation: generation)])
        #expect(a.wiped)
        #expect(table.end("a", reason: .updated).isEmpty)
        table.add(fileID: "c", plaintext: try bytes(), source: .run, expiry: .lease(id: UUID(), cap: until))
        let ended = table.endAll(reason: .lock)
        #expect(ended.map(\.fileID) == ["b", "c"])
        #expect(table.liveGrants().isEmpty)
    }

    @Test func replacingGrantWipesOld() throws {
        let table = GrantTable(clock: clock)
        let until = clock.now().addingTimeInterval(60)
        let old = try bytes(), new = try bytes()
        table.add(fileID: "a", plaintext: old, source: .open, expiry: .at(until))
        let ended = table.add(fileID: "a", plaintext: new, source: .approve, expiry: .at(until))
        #expect(ended.map(\.reason) == [.replaced])
        #expect(old.wiped && !new.wiped)
        #expect(table.info("a")?.source == .approve)
    }

    @Test func renewalWithTheSameStorageRetiresTheOldGeneration() throws {
        let table = GrantTable(clock: clock)
        let grant = NewGrant(fileID: "a", plaintext: try bytes(), source: .approve, expiry: .at(.distantFuture))
        table.add([grant])
        let first = try #require(table.liveEntry("a")?.generation)
        let ended = table.add([grant])
        let second = try #require(table.liveEntry("a")?.generation)
        #expect(ended.map(\.generation) == [first])
        #expect(first != second)
        #expect(table.withLiveBytes("a", generation: first) { $0.count } == nil)
        #expect(table.withLiveBytes("a", generation: second) { $0.count } == grant.plaintext.count)
        table.endAll(reason: .lock)
        #expect(grant.plaintext.wiped)
    }

    @Test func coolOff() {
        let table = GrantTable(clock: clock, coolOffSeconds: 30)
        #expect(!table.inCoolOff("a"))
        table.recordDenial("a")
        #expect(table.inCoolOff("a"))
        #expect(!table.inCoolOff("b"))
        clock.advance(by: 29)
        #expect(table.inCoolOff("a"))
        clock.advance(by: 1)
        #expect(!table.inCoolOff("a"))
    }

    @Test func concurrentAccess() async throws {
        let table = GrantTable(clock: clock)
        let until = clock.now().addingTimeInterval(600)
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<200 {
                group.addTask {
                    let id = "f\(i % 10)"
                    if let plaintext = try? SecureBytes(count: 32) {
                        table.add(fileID: id, plaintext: plaintext, source: .open, expiry: .at(until))
                    }
                    if let live = table.liveGrant(id) { _ = try? live.withUnsafeBytes { $0.count } }
                    if i % 7 == 0 { table.end(id, reason: .lock) }
                    if i % 11 == 0 { table.recordDenial(id) }
                    _ = table.inCoolOff(id)
                }
            }
        }
        table.endAll(reason: .daemonStop)
        #expect(table.liveGrants().isEmpty)
    }
}

extension GrantTableTests {
    @Test(arguments: [GrantEndReason.updated, .deleted, .unprotected])
    func fileChangesInvalidateAnApprovalBeforeItsFirstGrant(reason: GrantEndReason) throws {
        let table = GrantTable(clock: clock)
        let epoch = table.approvalEpoch
        let pending = NewGrant(fileID: "a", plaintext: try bytes(), source: .open, expiry: .at(.distantFuture))
        let other = NewGrant(fileID: "b", plaintext: try bytes(), source: .open, expiry: .at(.distantFuture))
        #expect(table.end("a", reason: reason).isEmpty)
        #expect(table.install([pending], epoch: epoch) == nil)
        #expect(pending.plaintext.wiped)
        #expect(table.install([other], epoch: epoch) != nil)
        #expect(table.liveGrant("b") === other.plaintext)
    }
}

extension GrantTableTests {
    @Test(arguments: [false, true])
    func lockWaitsForAnAdmittedRename(screenLock: Bool) throws {
        let table = GrantTable(clock: clock)
        table.add(fileID: "a", plaintext: try bytes(), source: .open, expiry: .at(.distantFuture))
        let epoch = table.approvalEpoch
        let revoked = DispatchSemaphore(value: 0)
        let returned = DispatchSemaphore(value: 0)
        table.observeEnds { _ in revoked.signal() }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileIO.ensureDirectory(directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let staged = directory.appending(path: "pending")
        let target = directory.appending(path: "export")
        try Data([42]).write(to: staged)
        try table.withPlaintextExport {
            try #require(table.isCurrent(epoch, fileIDs: ["a"], endOnLock: true))
            Thread {
                if screenLock {
                    table.endForScreenLock()
                } else {
                    table.endAll(reason: .lock)
                }
                returned.signal()
            }.start()
            try #require(revoked.wait(timeout: .now() + 5) == .success)
            #expect(!table.isCurrent(epoch, fileIDs: ["a"], endOnLock: true))
            #expect(returned.wait(timeout: .now() + 0.05) == .timedOut)
            try FileIO.rename(from: staged, to: target)
        }
        #expect(returned.wait(timeout: .now() + 5) == .success)
        #expect(try Data(contentsOf: target) == Data([42]))
    }
}
