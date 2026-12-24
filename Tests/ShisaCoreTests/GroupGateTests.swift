import Darwin
import Foundation
import Synchronization
import System
import Testing
@testable import ShisaCore

extension GateFixture {
    func group(_ name: String, _ members: [Entry], marked: Bool = true) throws {
        try vault.database.addFiles(members.map(\.id), toGroup: name)
        if marked { try vault.database.setUnlockTogether(true, group: name) }
        volume.replaceCatalog(try vault.database.catalog())
    }

    func opened(_ entry: Entry) async -> Bool {
        let volume = volume
        let path = path(entry)
        return await concurrently([{ (try? volume.open(path: path, flags: O_RDONLY, callerUID: getuid()).get()) != nil }])[0]
    }

    func lines(_ event: AuditEvent) -> [[String: JSONValue]] {
        AuditLog.entries(at: audit.url).filter { $0["event"] == .string(event.rawValue) }
    }

    var lastRequest: ApprovalRequest? { approver.requests.withLock { $0.last } }
}

@Suite(.serialized) struct GroupGateTests {
    let hold = GateSettings(mode: .hold, hold: 2, window: 30)

    @Test func oneApprovalGrantsTheCompanionsWithTheSameExpiry() async throws {
        let fixture = try GateFixture(settings: hold, sizes: [10, 20, 30, 40])
        let (a, b, c, d) = (fixture.entries[0], fixture.entries[1], fixture.entries[2], fixture.entries[3])
        try fixture.group("aws", [a, b, c])
        #expect(await fixture.opened(a))
        #expect(fixture.approver.callCount == 1)
        let request = try #require(fixture.lastRequest)
        #expect(request.files.map(\.id) == [a.id])
        #expect(Set(request.companions.files.map(\.id)) == [b.id, c.id] && request.companions.groups == ["aws"])
        #expect(PromptText.reason(for: request) == "unlock \(a.path), \(b.path) and \(c.path) (aws) for a program that is opening it")
        let infos = try [a, b, c].map { try #require(fixture.grants.info($0.id)) }
        #expect(infos.allSatisfy { $0.source == .open && $0.until == infos[0].until })
        #expect(fixture.grants.liveGrant(d.id) == nil)
        for entry in [b, c] {
            #expect(fixture.grants.liveGrant(entry.id).flatMap { try? $0.withUnsafeBytes { Data($0) } } == fixture.contents[entry.id])
        }
        let approved = fixture.lines(.approved)
        #expect(approved.count == 3)
        #expect(approved.filter { $0["with"] == .string(a.path) }.compactMap { $0["file"] } == [.string(b.path), .string(c.path)])
        #expect(fixture.lines(.prompt).count == 3)
        #expect(await fixture.opened(b))
        #expect(fixture.approver.callCount == 1, "a companion's grant serves its own open")
    }

    @Test func aQueuedCompanionUsesTheGroupApprovalWithoutWaitingForTheNextPrompt() async throws {
        let fixture = try GateFixture(step: .after(1, .approved), settings: hold, sizes: [10, 20, 30])
        let (a, b, c) = (fixture.entries[0], fixture.entries[1], fixture.entries[2])
        try fixture.group("aws", [a, b])
        let gate = fixture.gate
        let volume = fixture.volume
        let pathA = fixture.path(a)
        let pathB = fixture.path(b)
        let pathC = fixture.path(c)
        let openA: @Sendable () -> Bool = { (try? volume.open(path: pathA, flags: O_RDONLY, callerUID: getuid()).get()) != nil }
        let openB: @Sendable () -> Bool = { (try? volume.open(path: pathB, flags: O_RDONLY, callerUID: getuid()).get()) != nil }
        let openC: @Sendable () -> Bool = { (try? volume.open(path: pathC, flags: O_RDONLY, callerUID: getuid()).get()) != nil }

        async let first = concurrently([openA])
        let deadline = Date().addingTimeInterval(0.8)
        while fixture.approver.callCount == 0 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        async let unrelated = concurrently([openC])
        while gate.queuedFileIDs != [c.id] && Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        async let companion = concurrently([openB])
        while gate.queuedFileIDs != [c.id, b.id] && Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(gate.queuedFileIDs == [c.id, b.id])
        #expect(await companion == [true])
        #expect(fixture.grants.liveGrant(c.id) == nil)
        #expect(await first == [true])
        #expect(await unrelated == [true])
        #expect(fixture.approver.requests.withLock { $0.flatMap(\.files).map(\.id) } == [a.id, c.id])
    }

    @Test func expansionIsNotTransitive() async throws {
        let fixture = try GateFixture(settings: hold, sizes: [10, 20, 30])
        let (a, b, c) = (fixture.entries[0], fixture.entries[1], fixture.entries[2])
        try fixture.group("aws", [a, b])
        try fixture.group("gcp", [b, c])
        #expect(await fixture.opened(a))
        #expect(fixture.grants.liveGrant(b.id) != nil)
        #expect(fixture.grants.liveGrant(c.id) == nil, "c shares a marked group with b, not with a")
        #expect(fixture.lastRequest?.companions.groups == ["aws"])
    }

    @Test func aFileInSeveralMarkedGroupsBringsThemAll() async throws {
        let fixture = try GateFixture(settings: hold, sizes: [10, 20, 30, 40])
        let (a, b, c, d) = (fixture.entries[0], fixture.entries[1], fixture.entries[2], fixture.entries[3])
        try fixture.group("aws", [a, b])
        try fixture.group("gcp", [a, c])
        try fixture.group("dev", [a, d], marked: false)
        #expect(await fixture.opened(a))
        let request = try #require(fixture.lastRequest)
        #expect(PromptText.reason(for: request) == "unlock \(a.path), \(b.path) and \(c.path) (aws, gcp) for a program that is opening it")
        #expect(fixture.grants.liveGrant(d.id) == nil, "an unmarked group brings no file")
    }

    @Test func deletedMembersAreNotUnlocked() async throws {
        let fixture = try GateFixture(settings: hold, sizes: [10, 20, 30])
        let (a, b, c) = (fixture.entries[0], fixture.entries[1], fixture.entries[2])
        try fixture.group("aws", [a, b, c])
        try fixture.vault.database.markDeleted(fileID: c.id)
        fixture.volume.replaceCatalog(try fixture.vault.database.catalog())
        #expect(await fixture.opened(a))
        #expect(fixture.lastRequest?.companions.files.map(\.id) == [b.id])
        #expect(fixture.grants.liveGrant(c.id) == nil)
    }

    @Test(arguments: [ScriptedApprover.Step.deny, .after(10, .approved)])
    func aRefusalCoolsOffTheFileAndEveryCompanion(_ step: ScriptedApprover.Step) async throws {
        let fixture = try GateFixture(step: step, settings: GateSettings(mode: .hold, hold: 0.5, window: 30), sizes: [10, 20, 30, 40])
        let (a, b, c, d) = (fixture.entries[0], fixture.entries[1], fixture.entries[2], fixture.entries[3])
        try fixture.group("aws", [a, b, c])
        #expect(await !fixture.opened(a))
        #expect([a, b, c].allSatisfy { fixture.grants.inCoolOff($0.id) })
        #expect(!fixture.grants.inCoolOff(d.id))
        let refused = fixture.lines(.denied) + fixture.lines(.timeout)
        #expect(refused.filter { $0["with"] == .string(a.path) }.count == 2)
        fixture.approver.set(.approve)
        #expect(await !fixture.opened(b))
        #expect(fixture.approver.callCount == 1, "a companion in cool-off raises no prompt")
    }

    @Test func aCompanionWithALiveGrantIsNotDecryptedAgain() async throws {
        let fixture = try GateFixture(settings: hold, sizes: [10, 20, 30])
        let (a, b, c) = (fixture.entries[0], fixture.entries[1], fixture.entries[2])
        #expect(await fixture.opened(b))
        let before = try #require(fixture.grants.info(b.id))
        try fixture.group("aws", [a, b, c])
        try await Task.sleep(for: .milliseconds(50))
        #expect(await fixture.opened(a))
        let request = try #require(fixture.lastRequest)
        #expect(request.companions.files.map(\.id) == [c.id])
        #expect(PromptText.reason(for: request) == "unlock \(a.path) and \(c.path) (aws) for a program that is opening it")
        #expect(fixture.grants.info(b.id) == before)
        #expect(fixture.grants.liveGrant(c.id) != nil)
    }

    @Test func aCompanionThatFailsToDecryptIsAuditedAndSkipped() async throws {
        let fixture = try GateFixture(settings: hold, sizes: [10, 20, 30])
        let (a, b, c) = (fixture.entries[0], fixture.entries[1], fixture.entries[2])
        try fixture.group("aws", [a, b, c])
        try fixture.vault.database.markDeleted(fileID: c.id)
        try fixture.vault.database.purge(fileID: c.id)
        #expect(await fixture.opened(a))
        #expect(fixture.grants.liveGrant(a.id) != nil && fixture.grants.liveGrant(b.id) != nil)
        #expect(fixture.grants.liveGrant(c.id) == nil)
        let failed = fixture.lines(.denied)
        #expect(failed.count == 1 && failed[0]["file"] == .string(c.path) && failed[0]["with"] == .string(a.path))
        #expect(!fixture.grants.inCoolOff(c.id))
    }

    @Test func companionsAreReadWhenThePromptStarts() async throws {
        let fixture = try GateFixture(settings: hold, sizes: [10, 20])
        let (a, b) = (fixture.entries[0], fixture.entries[1])
        let reads = Counter()
        let companion = fixture.ref(b)
        let gate = fixture.gate
        let opened = fixture.ref(a)
        let decision = await concurrently([{ @Sendable in
            gate.open(opened, callerUID: getuid()) {
                reads.increment()
                return Companions(files: [companion], groups: ["aws"])
            }
        }])[0]
        #expect(decision == .granted && reads.value == 1)
        #expect(fixture.grants.liveGrant(b.id) != nil)
        #expect(gate.open(opened, callerUID: getuid()) { reads.increment(); return .none } == .granted)
        #expect(reads.value == 1, "an open served by a live grant reads no companions")
    }
}

final class Counter: Sendable {
    private let count = Mutex(0)

    func increment() { count.withLock { $0 += 1 } }

    var value: Int { count.withLock { $0 } }
}
