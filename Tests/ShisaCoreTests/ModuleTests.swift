import Darwin
import Foundation
import Security
import ShisaFSProtocol
import Synchronization
import System
import Testing
@testable import ShisaCore

@Suite struct ModuleWireTests {
    @Test func requestsRepliesAndEventsRoundTrip() throws {
        let caller = ModuleCaller(realUID: 501, effectiveUID: 501)
        let requests: [ModuleRequest] = [
            .hello,
            .lookup(directory: "/", name: "abc"),
            .attributes(path: "/abc/credentials"),
            .list(directory: "/abc"),
            .open(path: "/abc/credentials", caller: caller, write: false, kind: .open),
            .open(path: "/abc/credentials", caller: caller, write: false, kind: .upgrade),
            .read(path: "/abc/credentials", offset: 4096, length: 65536),
            .close(path: "/abc/credentials", caller: caller),
        ]
        for request in requests {
            #expect(try ModuleWire.decode(ModuleRequest.self, from: ModuleWire.encode(request)) == request)
        }
        let node = ModuleNode(path: "/abc", kind: .directory, fileID: nil, size: 0, permissions: 0o700, linkCount: 2, modified: 1.5)
        let replies: [ModuleReply] = [
            .hello(version: ModuleWire.version), .node(node), .entries([ModuleEntry(name: "abc", node: node)]), .opened, .bytes(count: 12), .closed,
            .failure(errno: EACCES),
        ]
        for reply in replies {
            #expect(try ModuleWire.decode(ModuleReply.self, from: ModuleWire.encode(reply)) == reply)
        }
        let event = ModuleEvent.grantsEnded(fileIDs: ["a", "b"], generations: [UUID(), UUID()])
        #expect(try ModuleWire.decode(ModuleEvent.self, from: ModuleWire.encode(event)) == event)
    }

    @Test func helloCarriesNoContent() throws {
        let text = String(decoding: try ModuleWire.encode(ModuleRequest.hello), as: UTF8.self)
        #expect(text == #"{"body":{"hello":{}},"v":2}"#)
    }

    @Test func refusesOtherVersionsMalformedAndOversizedMessages() throws {
        #expect(throws: ModuleWireError.unsupportedVersion(1)) {
            try ModuleWire.decode(ModuleRequest.self, from: Data(#"{"v":1,"body":{"hello":{}}}"#.utf8))
        }
        #expect(throws: ModuleWireError.malformed) { try ModuleWire.decode(ModuleRequest.self, from: Data("[1,2]".utf8)) }
        #expect(throws: ModuleWireError.malformed) {
            try ModuleWire.decode(ModuleRequest.self, from: Data(#"{"v":2,"body":{"format":{}}}"#.utf8))
        }
        let big = Data(repeating: 0x20, count: ModuleWire.maxMessageBytes + 1)
        #expect(throws: ModuleWireError.tooLarge(big.count)) { try ModuleWire.decode(ModuleRequest.self, from: big) }
        let longName = String(repeating: "x", count: ModuleWire.maxMessageBytes)
        #expect(throws: (any Error).self) { try ModuleWire.encode(ModuleRequest.lookup(directory: "/", name: longName)) }
    }

    @Test func pathsOfTheLayout() {
        #expect(ModulePath.child(of: "/", named: "abc") == "/abc")
        #expect(ModulePath.child(of: "/abc", named: "credentials") == "/abc/credentials")
        for bad in ["", ".", "..", "a/b", "a\0b"] {
            #expect(ModulePath.child(of: "/", named: bad) == nil)
        }
        #expect(ModulePath.parent(of: "/abc/credentials") == "/abc")
        #expect(ModulePath.parent(of: "/abc") == "/")
        #expect(ModulePath.parent(of: "/") == "/")
    }
}

final class FakeItem {
    let id: UInt64
    init(_ id: UInt64) { self.id = id }
}

@Suite struct ModuleItemTableTests {
    static func node(_ path: String, _ kind: ModuleNodeKind, fileID: String? = nil) -> ModuleNode {
        ModuleNode(path: path, kind: kind, fileID: fileID, size: 0, permissions: 0o400, linkCount: 1, modified: 0)
    }

    func table() -> ModuleItemTable<FakeItem> {
        ModuleItemTable(root: FakeItem(2), rootID: 2, rootNode: Self.node("/", .directory))
    }

    @Test func aPathKeepsItsItemUntilReclaimed() {
        let items = table()
        let first = items.item(for: Self.node("/abc", .directory)) { FakeItem($0) }
        let again = items.item(for: Self.node("/abc", .directory)) { FakeItem($0) }
        #expect(first.item === again.item)
        #expect(first.id == again.id)
        #expect(first.id >= ModuleItemTable<FakeItem>.firstItemID)
        items.forget(path: "/abc")
        let new = items.item(for: Self.node("/abc", .directory)) { FakeItem($0) }
        #expect(new.item !== first.item)
        #expect(new.id != first.id)
        items.forget(path: "/")
        #expect(items.id(path: "/") == 2)
    }

    @Test func grantEndRevokesOnlyTheFileItemsOfThoseFiles() {
        let items = table()
        let a = items.item(for: Self.node("/l1/credentials", .file, fileID: "A")) { FakeItem($0) }
        let a2 = items.item(for: Self.node("/l2/credentials", .file, fileID: "A")) { FakeItem($0) }
        let b = items.item(for: Self.node("/l3/token", .file, fileID: "B")) { FakeItem($0) }
        _ = items.item(for: Self.node("/l1", .directory)) { FakeItem($0) }
        _ = items.item(for: Self.node("/.metadata_never_index", .file)) { FakeItem($0) }

        #expect(items.revokeTargets(fileIDs: ["A"]).map(\.id) == [a.id, a2.id])
        #expect(items.revokeTargets(fileIDs: ["B", "C"]).map(\.id) == [b.id])
        #expect(items.revokeTargets(fileIDs: []).isEmpty)
        #expect(!items.revokeTargets(fileIDs: ["A", "B"]).contains { $0.id == 2 })
        #expect(items.fileItems().count == 4)
        #expect(!items.fileItems().contains { $0.id == 2 })
    }
}

final class CountingUnlocks: Sendable {
    let count = Mutex(0)
}

@Suite struct ModuleServiceTests {
    let hold = GateSettings(mode: .hold, hold: 1.5, window: 5)
    let owner = ModuleCaller(realUID: getuid(), effectiveUID: getuid())

    func service(_ fixture: GateFixture) -> ModuleService {
        ModuleService(volume: fixture.volume, audit: fixture.audit, ownerUID: getuid())
    }

    private func open(_ path: String, on service: ModuleService, session: ModuleSession,
                      kind: ModuleOpenKind = .open) async -> ModuleReply {
        await runBlocking { [owner] in
            service.handle(.open(path: path, caller: owner, write: false, kind: kind), session: session)
        }
    }

    func read(_ service: ModuleService, _ path: String, session: ModuleSession, length: Int = 1 << 16) -> (ModuleReply, Data) {
        var bytes = Data()
        let reply = service.handle(.read(path: path, offset: 0, length: length), session: session) { bytes = Data($0) }
        return (reply, bytes)
    }

    @Test(arguments: [false, true])
    func queuedOpenSurvivesSameGenerationOpenButNotClose(reopen: Bool) throws {
        let fixture = try GateFixture(settings: hold)
        let service = service(fixture)
        let session = ModuleSession()
        let path = fixture.path(fixture.entries[0])
        let request = ModuleRequest.open(path: path, caller: owner, write: false, kind: .open)
        let ticket = try #require(session.beginOpen(path))
        if reopen {
            #expect(service.handle(request, session: session) == .opened)
        } else {
            #expect(service.handle(.close(path: path, caller: owner), session: session) == .closed)
        }
        let late = service.handleAuthenticated(request, session: session, openTicket: ticket) { _, _ in
            Issue.record("unexpected delivery")
        }
        #expect(late == (reopen ? .opened : .failure(errno: ECANCELED)))
        #expect(session.openPaths == (reopen ? [path] : []))
        #expect(fixture.approver.callCount == (reopen ? 1 : 0))
        service.end(session)
    }

    @Test func helloAnswersWithTheVersion() throws {
        let fixture = try GateFixture(settings: hold)
        #expect(service(fixture).handle(.hello, session: ModuleSession()) == .hello(version: ModuleWire.version))
    }

    @Test func lookupAttributesAndListingNeverPrompt() throws {
        let fixture = try GateFixture(settings: hold)
        let service = service(fixture)
        let session = ModuleSession()
        let entry = fixture.entries[0]

        guard case .entries(let rootEntries) = service.handle(.list(directory: "/"), session: session) else {
            Issue.record("no listing")
            return
        }
        #expect(rootEntries.first?.name == VaultVolume.neverIndexName)
        #expect(Set(rootEntries.dropFirst().map(\.name)) == Set(fixture.entries.map(\.linkID)))
        #expect(rootEntries.allSatisfy { $0.node.path == "/" + $0.name })

        guard case .node(let folder) = service.handle(.lookup(directory: "/", name: entry.linkID), session: session) else {
            Issue.record("no folder")
            return
        }
        #expect(folder.kind == .directory)
        #expect(folder.fileID == nil)

        guard case .node(let file) = service.handle(.lookup(directory: "/\(entry.linkID)", name: entry.name), session: session) else {
            Issue.record("no file")
            return
        }
        #expect(file.kind == .file)
        #expect(file.fileID == entry.id)
        #expect(file.size == UInt64(entry.size))
        #expect(file.path == fixture.path(entry))

        #expect(service.handle(.attributes(path: fixture.path(entry)), session: session) == .node(file))
        #expect(service.handle(.list(directory: "/\(entry.linkID)"), session: session) == .entries([ModuleEntry(name: entry.name, node: file)]))
        #expect(service.handle(.lookup(directory: "/", name: "missing"), session: session) == .failure(errno: ENOENT))
        #expect(service.handle(.lookup(directory: "/", name: ".."), session: session) == .failure(errno: ENOENT))
        #expect(service.handle(.list(directory: fixture.path(entry)), session: session) == .failure(errno: ENOTDIR))

        #expect(fixture.approver.callCount == 0)
        #expect(fixture.events(.prompt) == 0)
    }

    @Test func openRunsTheGateAndReadServesOnlyWhileTheGrantIsLive() async throws {
        let fixture = try GateFixture(settings: hold)
        let service = service(fixture)
        let session = ModuleSession()
        let entry = fixture.entries[1]
        let path = fixture.path(entry)

        #expect(read(service, path, session: session).0 == .failure(errno: EACCES))
        #expect(await open(path, on: service, session: session) == .opened)
        #expect(fixture.approver.callCount == 1)
        let (reply, bytes) = read(service, path, session: session)
        #expect(reply == .bytes(count: entry.size))
        #expect(bytes == fixture.contents[entry.id])

        var tail = Data()
        #expect(service.handle(.read(path: path, offset: Int64(entry.size - 10), length: 100), session: session) { tail = Data($0) }
            == .bytes(count: 10))
        #expect(tail == fixture.contents[entry.id]?.suffix(10))
        #expect(service.handle(.read(path: path, offset: -1, length: 1), session: session) == .failure(errno: EINVAL))

        fixture.grants.end(entry.id, reason: .lock)
        #expect(read(service, path, session: session).0 == .failure(errno: EACCES))
    }

    @Test func readBorrowsTheApprovedRangeAndAuthenticatesEOF() throws {
        let fixture = try GateFixture(settings: hold)
        let service = service(fixture)
        let session = ModuleSession()
        defer { service.end(session) }
        let entry = fixture.entries[0]
        let path = fixture.path(entry)
        let plaintext = try SecureBytes(count: entry.size)
        fixture.grants.add(fileID: entry.id, plaintext: plaintext, source: .approve, expiry: .at(.distantFuture))
        let base = try plaintext.withUnsafeBytes { UInt(bitPattern: $0.baseAddress) }
        var generation: UUID?
        let request = ModuleRequest.open(path: path, caller: owner, write: false, kind: .open)
        let reply = service.handleAuthenticated(request, session: session, opened: { generation = $0 }) { _, _ in
            Issue.record("Open returned file bytes")
        }
        #expect(reply == .opened)
        let original = try #require(generation)
        var counts = [Int]()
        for offset in [Int64(3), Int64(entry.size), Int64.max] {
            let read = ModuleRequest.read(path: path, offset: offset, length: .max)
            let reply = service.handleAuthenticated(read, session: session, expectedGeneration: original) { bytes, id in
                #expect(id == original)
                if offset == 3 { #expect(UInt(bitPattern: bytes.baseAddress) == base + 3) }
                counts.append(bytes.count)
            }
            #expect(reply == .bytes(count: offset == 3 ? entry.size - 3 : 0))
        }
        #expect(counts == [entry.size - 3, 0, 0])
        let ended = fixture.grants.add(fileID: entry.id, plaintext: try SecureBytes(count: entry.size),
                                       source: .approve, expiry: .at(.distantFuture))
        #expect(ended.map(\.generation) == [original])
        #expect(read(service, path, session: session).0 == .failure(errno: EACCES))
        #expect(service.handle(request, session: session) == .opened)
        let stale = service.handleAuthenticated(.read(path: path, offset: 0, length: 1), session: session,
                                                expectedGeneration: original) { _, _ in Issue.record("Stale read") }
        #expect(stale == .failure(errno: EACCES))
        #expect(read(service, path, session: session).0 == .bytes(count: entry.size))
    }

    @Test func failedDeliveryReleasesTheBorrow() async throws {
        let fixture = try GateFixture(settings: hold)
        let service = service(fixture)
        let session = ModuleSession()
        defer { service.end(session) }
        let entry = fixture.entries[0]
        let path = fixture.path(entry)
        #expect(await open(path, on: service, session: session) == .opened)
        let request = ModuleRequest.read(path: path, offset: 0, length: 1)
        let cancelled = service.handleAuthenticated(request, session: session) { _, _ in throw CancellationError() }
        #expect(cancelled == .failure(errno: ECANCELED))
        let exhausted = service.handleAuthenticated(request, session: session) { _, _ in throw Errno(rawValue: ENOMEM) }
        #expect(exhausted == .failure(errno: ENOMEM))
        #expect(fixture.grants.end(entry.id, reason: .lock).count == 1)
        #expect(read(service, path, session: session).0 == .failure(errno: EACCES))
    }

    @Test func revokeWaitsForTheBorrowToFinish() async throws {
        let fixture = try GateFixture(settings: hold)
        let service = service(fixture)
        let session = ModuleSession()
        defer { service.end(session) }
        let entry = fixture.entries[0]
        let path = fixture.path(entry)
        #expect(await open(path, on: service, session: session) == .opened)
        let grants = fixture.grants
        let plaintext = try #require(grants.liveGrant(entry.id))
        let borrowed = DispatchSemaphore(value: 0)
        let revoking = DispatchSemaphore(value: 0)
        let revoked = DispatchSemaphore(value: 0)
        let results = await concurrently([
            { @Sendable in
                let request = ModuleRequest.read(path: path, offset: 0, length: 1)
                return service.handleAuthenticated(request, session: session) { bytes, _ in
                    borrowed.signal()
                    #expect(revoking.wait(timeout: .now() + 2) == .success)
                    #expect(revoked.wait(timeout: .now() + 0.05) == .timedOut)
                    #expect(bytes.count == 1)
                } == .bytes(count: 1)
            },
            { @Sendable in
                guard borrowed.wait(timeout: .now() + 2) == .success else { return false }
                revoking.signal()
                let ended = grants.end(entry.id, reason: .lock)
                revoked.signal()
                return ended.count == 1
            },
        ])
        #expect(results == [true, true])
        #expect(plaintext.wiped)
        #expect(read(service, path, session: session).0 == .failure(errno: EACCES))
    }

    @Test(arguments: [true, false])
    func closeOrDisconnectCancelsAnOpenBeforeItCanInstallAHandle(disconnect: Bool) async throws {
        let fixture = try GateFixture(settings: hold)
        let service = service(fixture)
        let session = ModuleSession()
        let path = fixture.path(fixture.entries[0])
        fixture.grants.observeStarts { [owner] _ in
            if disconnect {
                service.end(session)
            } else {
                _ = service.handle(.close(path: path, caller: owner), session: session)
            }
        }
        #expect(await open(path, on: service, session: session) == .failure(errno: ECANCELED))
        fixture.grants.observeStarts { _ in }
        #expect(session.openPaths.isEmpty)
        #expect(fixture.volume.openHandleCount == 0)
        let next = await open(path, on: service, session: session)
        #expect(next == (disconnect ? .failure(errno: ECANCELED) : .opened))
        service.end(session)
        #expect(fixture.volume.openHandleCount == 0)
    }

    @Test(arguments: [true, false])
    func abandoningPromptDoesNotCreateAGrant(disconnect: Bool) async throws {
        let started = DispatchSemaphore(value: 0)
        let fixture = try GateFixture(step: .after(0.4, .approved, started: started), settings: hold)
        let service = service(fixture)
        let session = ModuleSession()
        let entry = fixture.entries[0]
        let path = fixture.path(entry)
        let replies = await concurrently([
            { @Sendable [owner] in
                service.handle(.open(path: path, caller: owner, write: false, kind: .open), session: session)
            },
            { @Sendable [owner] in
                guard started.wait(timeout: .now() + 2) == .success else { return ModuleReply.failure(errno: ETIMEDOUT) }
                if disconnect {
                    service.end(session)
                    return .closed
                }
                return service.handle(.close(path: path, caller: owner), session: session)
            },
        ])
        #expect(replies == [.failure(errno: ECANCELED), .closed])
        fixture.approver.set(.approve)
        let next = ModuleSession()
        defer { service.end(next) }
        #expect(await open(path, on: service, session: next) == .opened)
        #expect(fixture.approver.callCount == 2)
        #expect(fixture.events(.approved) == 1)
    }

    @Test func concurrentOpenAndUpgradeShareOneHandle() async throws {
        let fixture = try GateFixture(step: .after(0.2, .approved), settings: hold)
        let service = service(fixture)
        let session = ModuleSession()
        defer { service.end(session) }
        let path = fixture.path(fixture.entries[0])
        let replies = await concurrently([ModuleOpenKind.open, .upgrade].map { kind in
            { @Sendable [owner] in
                service.handle(.open(path: path, caller: owner, write: false, kind: kind), session: session)
            }
        })
        #expect(replies == [.opened, .opened])
        #expect(fixture.approver.callCount == 1)
        #expect(fixture.volume.openHandleCount == 1)
    }

    @Test func exhaustedHandlesCannotWrap() throws {
        var handles = VaultVolume.Handles(next: .max - 1)
        let target = VaultVolume.Target(fileID: nil, generation: UUID())
        #expect(try handles.insert(target).get() == UInt64.max - 1)
        #expect(throws: Errno(rawValue: EMFILE)) { try handles.insert(target).get() }
        #expect(handles.open.count == 1)
    }

    @Test func upgradeIsGatedLikeOpen() async throws {
        let fixture = try GateFixture(step: .deny, settings: hold, coolOff: 30)
        let service = service(fixture)
        let holder = ModuleSession()
        let entry = fixture.entries[0]
        let path = fixture.path(entry)

        fixture.approver.set(.approve)
        #expect(await open(path, on: service, session: holder) == .opened)
        let originalHandle = try #require(holder.handle(for: path))
        #expect(await open(path, on: service, session: holder, kind: .upgrade) == .opened)
        #expect(holder.handle(for: path) == originalHandle)
        #expect(fixture.volume.openHandleCount == 1)
        #expect(fixture.approver.callCount == 1)

        fixture.grants.end(entry.id, reason: .lock)
        fixture.approver.set(.deny)
        #expect(await open(path, on: service, session: holder, kind: .upgrade) == .failure(errno: EACCES))
        #expect(fixture.approver.callCount == 2)
        #expect(read(service, path, session: holder).0 == .failure(errno: EACCES))

        let foreign = ModuleCaller(realUID: getuid() + 1, effectiveUID: getuid() + 1)
        #expect(service.handle(.open(path: path, caller: foreign, write: false, kind: .upgrade), session: holder) == .failure(errno: EACCES))
        #expect(fixture.approver.callCount == 2)
    }

    @Test func anotherUIDIsRefusedWithoutAPromptAndAudited() throws {
        let fixture = try GateFixture(settings: hold)
        let service = service(fixture)
        let session = ModuleSession()
        let path = fixture.path(fixture.entries[0])
        let other = getuid() + 1
        for caller in [ModuleCaller(realUID: other, effectiveUID: other), ModuleCaller(realUID: other, effectiveUID: getuid()),
                       ModuleCaller(realUID: getuid(), effectiveUID: other)] {
            #expect(service.handle(.open(path: path, caller: caller, write: false, kind: .open), session: session) == .failure(errno: EACCES))
        }
        #expect(fixture.approver.callCount == 0)
        #expect(fixture.events(.foreignUIDReject) == 3)
        #expect(session.openPaths.isEmpty)
        #expect(service.gateUID(ModuleCaller(realUID: 0, effectiveUID: getuid())) == 0)
        #expect(service.gateUID(ModuleCaller(realUID: getuid(), effectiveUID: 0)) == 0)
    }

    @Test func writesAreRefusedBeforeTheGate() throws {
        let fixture = try GateFixture(settings: hold)
        let service = service(fixture)
        let path = fixture.path(fixture.entries[0])
        #expect(service.handle(.open(path: path, caller: owner, write: true, kind: .open), session: ModuleSession()) == .failure(errno: EROFS))
        #expect(fixture.approver.callCount == 0)
    }

    @Test func coolOffRefusesAtOnceAfterADenial() async throws {
        let fixture = try GateFixture(step: .deny, settings: hold, coolOff: 30)
        let service = service(fixture)
        let path = fixture.path(fixture.entries[0])
        #expect(await open(path, on: service, session: ModuleSession()) == .failure(errno: EACCES))
        #expect(await open(path, on: service, session: ModuleSession(), kind: .upgrade) == .failure(errno: EACCES))
        #expect(fixture.approver.callCount == 1)
        #expect(fixture.events(.cooloffReject) == 1)
    }

    @Test func holdModeGivesUpAfterTheHoldTime() async throws {
        let fixture = try GateFixture(step: .after(30, .approved), settings: GateSettings(mode: .hold, hold: 0.5, window: 5))
        let service = service(fixture)
        let path = fixture.path(fixture.entries[0])
        let (reply, elapsed) = await runBlocking { [owner] in
            let start = Date()
            let reply = service.handle(.open(path: path, caller: owner, write: false, kind: .open), session: ModuleSession())
            return (reply, Date().timeIntervalSince(start))
        }
        #expect(reply == .failure(errno: EACCES))
        #expect(elapsed >= 0.4 && elapsed < 5)
        #expect(fixture.events(.timeout) >= 1)
    }

    @Test func holdIsCappedAtThirtySeconds() throws {
        let config = try Config.decode(Data(#"{"hold_seconds":600}"#.utf8))
        #expect(GateSettings(config: config).hold == 30)
    }

    @Test func otherRequestsAnswerWhileAnOpenWaits() async throws {
        let fixture = try GateFixture(step: .after(1.0, .approved), settings: GateSettings(mode: .hold, hold: 5, window: 5))
        let service = service(fixture)
        let session = ModuleSession()
        let path = fixture.path(fixture.entries[0])
        let owner = owner
        let open: @Sendable () -> (ModuleReply, TimeInterval) = {
            let start = Date()
            return (service.handle(.open(path: path, caller: owner, write: false, kind: .open), session: session), Date().timeIntervalSince(start))
        }
        let list: @Sendable () -> (ModuleReply, TimeInterval) = {
            usleep(100_000)
            let start = Date()
            return (service.handle(.list(directory: "/"), session: session), Date().timeIntervalSince(start))
        }
        let results = await concurrently([open, list])
        #expect(results[0].0 == .opened)
        #expect(results[0].1 >= 0.9)
        #expect(results[1].1 < 0.5)
    }

    @Test func closeAuditsAndReleasesTheItem() async throws {
        let fixture = try GateFixture(settings: hold)
        let service = service(fixture)
        let session = ModuleSession()
        let path = fixture.path(fixture.entries[0])
        #expect(await open(path, on: service, session: session) == .opened)
        #expect(fixture.volume.openHandleCount == 1)
        #expect(service.handle(.close(path: path, caller: owner), session: session) == .closed)
        #expect(fixture.volume.openHandleCount == 0)
        let close = AuditLog.entries(at: fixture.audit.url).filter { $0["event"] == .string(AuditEvent.close.rawValue) }
        #expect(close.count == 1 && close.first?["role"] == .string("file_system"))
        #expect(read(service, path, session: session).0 == .failure(errno: EACCES))
    }

    @Test func aGoneConnectionReleasesItsItems() async throws {
        let fixture = try GateFixture(settings: hold)
        let service = service(fixture)
        let session = ModuleSession()
        for entry in fixture.entries {
            let path = fixture.path(entry)
            #expect(await open(path, on: service, session: session) == .opened)
            #expect(await open(path, on: service, session: session, kind: .upgrade) == .opened)
        }
        #expect(fixture.volume.openHandleCount == fixture.entries.count)
        service.end(session)
        #expect(fixture.volume.openHandleCount == 0)
        #expect(session.openPaths.isEmpty)
    }

    @Test func grantEndsReachTheObserverForEveryReason() async throws {
        let fixture = try GateFixture(settings: hold)
        let ended = Mutex<[String]>([])
        fixture.grants.observeEnds { grants in ended.withLock { $0 += grants.map(\.fileID) } }
        let service = service(fixture)
        let session = ModuleSession()
        for entry in fixture.entries {
            #expect(await open(fixture.path(entry), on: service, session: session) == .opened)
        }
        fixture.grants.end(fixture.entries[0].id, reason: .lock)
        #expect(ended.withLock { $0 } == [fixture.entries[0].id])
        fixture.grants.endForScreenLock()
        #expect(ended.withLock { $0 } == [fixture.entries[0].id, fixture.entries[1].id])
        #expect(fixture.grants.endAll(reason: .daemonStop).isEmpty)
        #expect(ended.withLock { $0 }.count == 2)
    }

    @Test func expiredGrantsReachTheObserverWhenCollected() throws {
        let clock = FakeClock()
        let grants = GrantTable(clock: clock, coolOffSeconds: 30)
        let ended = Mutex<[String]>([])
        grants.observeEnds { list in ended.withLock { $0 += list.map(\.fileID) } }
        grants.add(fileID: "A", plaintext: try SecureBytes(count: 4), source: .open,
                   expiry: .at(clock.now().addingTimeInterval(5)))
        clock.advance(by: 6)
        #expect(grants.liveGrant("A") == nil)
        #expect(ended.withLock { $0 }.isEmpty)
        #expect(grants.takeExpired().map(\.fileID) == ["A"])
        #expect(ended.withLock { $0 } == ["A"])
    }
}

final class FakeMounter: VolumeMounter, @unchecked Sendable {
    let lock = NSLock()
    var mounted = false
    var module = FileSystemModuleState.registered
    var failMount: String?
    var offReason: String?
    var offChecks = 0
    var switchUnknown = false
    var vanishesAfterLook = false
    var mountCalls = 0
    var unmountCalls = 0
    var moduleChecks = 0
    var stuck = false
    var hold: String?

    let mountPath = "/tmp/fake/.shisa-debug/mnt"

    func updateHold() -> String? { lock.withLock { hold } }

    func isMounted() -> Bool {
        lock.withLock {
            let answer = mounted
            if vanishesAfterLook { mounted = false }
            vanishesAfterLook = false
            return answer
        }
    }

    func mount() -> MountAttempt {
        lock.withLock {
            mountCalls += 1
            if let failMount { return .failed(failMount, fileSystemOff: MountCommand.showsModuleOff(failMount)) }
            mounted = true
            return .mounted
        }
    }

    func checkSwitch() -> SwitchCheck {
        lock.withLock {
            offChecks += 1
            if switchUnknown { return .unknown }
            if !mounted {
                mounted = true
                return .mountedAgain
            }
            return offReason.map { .off($0) } ?? .on
        }
    }

    func unmount() -> Int32 {
        lock.withLock {
            unmountCalls += 1
            if !stuck { mounted = false }
            return stuck ? EBUSY : 0
        }
    }

    func moduleState() -> FileSystemModuleState {
        lock.withLock {
            moduleChecks += 1
            return module
        }
    }

    func set(_ change: (FakeMounter) -> Void) { lock.withLock { change(self) } }
}

@Suite struct MountSupervisorTests {
    @Test func notifiesOnceWhenMacOSKeepsTheModuleOffAndAgainAfterAMount() {
        let mounter = FakeMounter()
        let calls = Mutex([Bool]())
        let supervisor = MountSupervisor(mounter: mounter, audit: nil, moduleOff: { mounted in calls.withLock { $0.append(mounted) } })
        mounter.set { $0.failMount = "mount exited with 69: mount: Probing resource: ExtensionKit error 2" }
        for _ in 0..<40 { supervisor.tick() }
        #expect(calls.withLock { $0 }.isEmpty)
        mounter.set { $0.failMount = "mount exited with 69: mount: Unable to invoke task" }
        for _ in 0..<200 { supervisor.tick() }
        #expect(calls.withLock { $0.count } == 1)
        mounter.set { $0.failMount = nil }
        for _ in 0..<40 { supervisor.tick() }
        #expect(mounter.isMounted())
        mounter.set {
            $0.mounted = false
            $0.failMount = "mount: Module tech.samma.apps.shisa.fs is disabled!"
        }
        for _ in 0..<200 { supervisor.tick() }
        #expect(calls.withLock { $0 } == [false, false])
    }

    @Test func saysThatTheModuleIsOffWhileTheVolumeStaysMounted() {
        let mounter = FakeMounter()
        let calls = Mutex([String]())
        let supervisor = MountSupervisor(mounter: mounter, audit: nil, moduleOff: { mounted in calls.withLock { $0.append(mounted ? "off, mounted" : "off") } },
                                         moduleOn: { calls.withLock { $0.append("on") } })
        for _ in 0..<(MountSupervisor.switchCheckTicks * 4 + 1) { supervisor.tick() }
        #expect(mounter.offChecks == 4)
        #expect(!supervisor.isModuleOff && calls.withLock { $0 }.isEmpty)

        mounter.set { $0.offReason = "Module tech.samma.apps.shisa.fs is disabled!" }
        for _ in 0..<(MountSupervisor.switchCheckTicks + MountSupervisor.moduleOffFailures) { supervisor.tick() }
        #expect(supervisor.isModuleOff && supervisor.state == .mounted)
        for _ in 0..<100 { supervisor.tick() }
        #expect(calls.withLock { $0 } == ["off, mounted"])

        mounter.set { $0.offReason = nil }
        for _ in 0..<MountSupervisor.switchCheckTicks { supervisor.tick() }
        #expect(!supervisor.isModuleOff)
        #expect(calls.withLock { $0 } == ["off, mounted", "on"])
        #expect(mounter.mountCalls == 1 && mounter.unmountCalls == 0)
    }

    @Test func oneRefusalDoesNotMeanThatTheModuleIsOff() {
        let mounter = FakeMounter()
        let calls = Mutex(0)
        let supervisor = MountSupervisor(mounter: mounter, audit: nil, moduleOff: { _ in calls.withLock { $0 += 1 } }, moduleOn: { calls.withLock { $0 += 1 } })
        supervisor.tick()
        mounter.set { $0.offReason = "is disabled" }
        for _ in 0..<MountSupervisor.switchCheckTicks { supervisor.tick() }
        mounter.set { $0.offReason = nil }
        for _ in 0..<50 { supervisor.tick() }
        #expect(calls.withLock { $0 } == 0)
    }

    @Test func aVolumeThatGoesAwayWhileTheModuleIsOffGivesOneMoreMessage() {
        let mounter = FakeMounter()
        let calls = Mutex([String]())
        let supervisor = MountSupervisor(mounter: mounter, audit: nil, moduleOff: { mounted in calls.withLock { $0.append(mounted ? "off, mounted" : "off") } },
                                         moduleOn: { calls.withLock { $0.append("on") } })
        mounter.set { $0.offReason = "is disabled" }
        for _ in 0..<20 { supervisor.tick() }
        mounter.set {
            $0.mounted = false
            $0.failMount = "mount: Module tech.samma.apps.shisa.fs is disabled!"
        }
        for _ in 0..<200 { supervisor.tick() }
        #expect(supervisor.isModuleOff)
        #expect(calls.withLock { $0 } == ["off, mounted", "off"])
        mounter.set {
            $0.failMount = nil
            $0.offReason = nil
        }
        for _ in 0..<40 { supervisor.tick() }
        #expect(!supervisor.isModuleOff && mounter.isMounted())
        #expect(calls.withLock { $0 } == ["off, mounted", "off", "on"])
    }

    @Test func aMountThatFailsForAnotherReasonEndsTheOffState() {
        let mounter = FakeMounter()
        let supervisor = MountSupervisor(mounter: mounter, audit: nil)
        mounter.set { $0.failMount = "Module x is disabled!\nmount: Unable to invoke task" }
        for _ in 0..<60 { supervisor.tick() }
        #expect(supervisor.isModuleOff)
        mounter.set { $0.failMount = "mount: Final mount step ended with error: Input/output error\nmount: Unable to invoke task" }
        for _ in 0..<200 { supervisor.tick() }
        #expect(!supervisor.isModuleOff)
    }

    @Test func aCheckThatFailsItselfChangesNothing() {
        let mounter = FakeMounter()
        let supervisor = MountSupervisor(mounter: mounter, audit: nil)
        mounter.set { $0.offReason = "is disabled" }
        for _ in 0..<20 { supervisor.tick() }
        mounter.set { $0.switchUnknown = true }
        for _ in 0..<50 { supervisor.tick() }
        #expect(supervisor.isModuleOff)
    }

    @Test func aMountByTheCheckIsAudited() throws {
        let mounter = FakeMounter()
        let (supervisor, audit, _) = try supervisor(mounter)
        for _ in 0..<MountSupervisor.switchCheckTicks { supervisor.tick() }
        #expect(mounter.offChecks == 0)
        mounter.set { $0.vanishesAfterLook = true }
        supervisor.tick()
        #expect(mounter.offChecks == 1 && supervisor.state == .mounted)
        #expect(events(audit, .volumeLost) == 1)
        #expect(events(audit, .volumeMount) == 2)
    }

    @Test func aCommandThatHangsIsStopped() {
        let start = Date()
        let hung = LimitedCommand(executable: "/bin/sleep", arguments: ["30"], limit: 0.3).run()
        #expect(hung.status == LimitedCommand.timedOut && Date().timeIntervalSince(start) < 10)
        let good = LimitedCommand(executable: "/bin/sh", arguments: ["-c", "echo out; echo err >&2; exit 3"]).run()
        #expect(good.status == 3 && good.output == "out\nerr\n")
        #expect(LimitedCommand(executable: "/no/such/tool", arguments: []).run().status == LimitedCommand.notStarted)
    }

    func supervisor(_ mounter: FakeMounter) throws -> (MountSupervisor, AuditLog, TempHome) {
        let home = try TempHome()
        let audit = AuditLog(url: home.paths.auditLog)
        return (MountSupervisor(mounter: mounter, audit: audit), audit, home)
    }

    func events(_ audit: AuditLog, _ event: AuditEvent) -> Int {
        AuditLog.entries(at: audit.url).filter { $0["event"] == .string(event.rawValue) }.count
    }

    @Test func mountsOnceWhileTheVolumeStays() throws {
        let mounter = FakeMounter()
        let (supervisor, audit, _) = try supervisor(mounter)
        for _ in 0..<5 { supervisor.tick() }
        #expect(supervisor.state == .mounted)
        #expect(mounter.mountCalls == 1)
        #expect(events(audit, .volumeMount) == 1)
    }

    @Test func mountsAgainWhenTheModuleStopsAndAuditsIt() throws {
        let mounter = FakeMounter()
        let (supervisor, audit, _) = try supervisor(mounter)
        supervisor.tick()
        mounter.set { $0.mounted = false }
        supervisor.tick()
        #expect(supervisor.state == .mounted)
        #expect(mounter.mountCalls == 2)
        #expect(events(audit, .volumeLost) == 1)
        let lines = AuditLog.entries(at: audit.url).filter { $0["event"] == .string(AuditEvent.volumeMount.rawValue) }
        #expect(lines.map { $0["again"] } == [.bool(false), .bool(true)])
    }

    @Test func doesNotMountWhileTheModuleIsNotRegisteredAndChecksAgainLater() throws {
        let mounter = FakeMounter()
        mounter.module = .notRegistered
        let (supervisor, audit, _) = try supervisor(mounter)
        supervisor.tick()
        #expect(supervisor.state == .moduleOff(.notRegistered))
        #expect(mounter.mountCalls == 0)
        for _ in 0..<MountSupervisor.moduleCheckTicks { supervisor.tick() }
        #expect(mounter.moduleChecks == 1)
        supervisor.tick()
        #expect(mounter.moduleChecks == 2)
        #expect(events(audit, .moduleOff) == 1)

        mounter.set { $0.module = .registered }
        for _ in 0...MountSupervisor.moduleCheckTicks { supervisor.tick() }
        #expect(supervisor.state == .mounted)
        #expect(mounter.mountCalls == 1)

        mounter.set {
            $0.mounted = false
            $0.module = .notRegistered
        }
        supervisor.tick()
        #expect(supervisor.state == .moduleOff(.notRegistered))
        #expect(events(audit, .moduleOff) == 2)
        #expect(events(audit, .volumeLost) == 1)
    }

    @Test func aFailedMountIsTriedAgainLaterWithBackoffAndAuditedOnce() throws {
        let mounter = FakeMounter()
        mounter.failMount = "mount exited with 69"
        let (supervisor, audit, _) = try supervisor(mounter)
        for _ in 0..<8 { supervisor.tick() }
        #expect(mounter.mountCalls == 3)
        #expect(supervisor.state == .mountFailed("mount exited with 69"))
        #expect(events(audit, .mountFailed) == 1)
        mounter.set { $0.failMount = nil }
        for _ in 0..<5 { supervisor.tick() }
        #expect(supervisor.state == .mounted)
    }

    @Test func waitsWhileAnUpdateHoldsACopyAndMountsWhenItIsGone() throws {
        let mounter = FakeMounter()
        mounter.hold = "/Library/Application Support/Shisa Debug/.update-hold"
        let (supervisor, audit, _) = try supervisor(mounter)
        for _ in 0..<30 { supervisor.tick() }
        #expect(supervisor.state == .waitingForUpdate)
        #expect(mounter.mountCalls == 0)
        #expect(mounter.moduleChecks == 0)
        #expect(events(audit, .updateHoldWait) == 1)
        let line = AuditLog.entries(at: audit.url).first { $0["event"] == .string(AuditEvent.updateHoldWait.rawValue) }
        #expect(line?["hold"] == .string("/Library/Application Support/Shisa Debug/.update-hold"))

        mounter.set { $0.hold = nil }
        supervisor.tick()
        #expect(supervisor.state == .mounted)
        #expect(mounter.mountCalls == 1)
        #expect(events(audit, .updateHoldTimeout) == 0)
    }

    @Test func aMountRetryWaitsForTheHoldCopyToo() throws {
        let mounter = FakeMounter()
        mounter.failMount = "mount exited with 69"
        let (supervisor, audit, _) = try supervisor(mounter)
        supervisor.tick()
        #expect(mounter.mountCalls == 1)
        mounter.set {
            $0.hold = "/x/.update-hold"
            $0.failMount = nil
        }
        for _ in 0..<10 { supervisor.tick() }
        #expect(supervisor.state == .waitingForUpdate)
        #expect(mounter.mountCalls == 1)
        #expect(events(audit, .updateHoldWait) == 1)
        mounter.set { $0.hold = nil }
        supervisor.tick()
        #expect(supervisor.state == .mounted)
    }

    @Test func aHoldCopyThatStaysTooLongNoLongerBlocksTheMount() throws {
        let mounter = FakeMounter()
        mounter.hold = "/x/.update-hold"
        let (supervisor, audit, _) = try supervisor(mounter)
        for _ in 0..<MountSupervisor.holdWaitLimitTicks { supervisor.tick() }
        #expect(supervisor.state == .waitingForUpdate)
        #expect(mounter.mountCalls == 0)
        supervisor.tick()
        #expect(supervisor.state == .mounted)
        #expect(mounter.mountCalls == 1)
        #expect(events(audit, .updateHoldWait) == 1)
        #expect(events(audit, .updateHoldTimeout) == 1)
        mounter.set { $0.mounted = false }
        supervisor.tick()
        #expect(mounter.mountCalls == 2)
        #expect(events(audit, .updateHoldTimeout) == 1)
    }

    @Test func aHoldCopyDoesNotUnmountAMountedVolume() throws {
        let mounter = FakeMounter()
        let (supervisor, _, _) = try supervisor(mounter)
        supervisor.tick()
        mounter.set { $0.hold = "/x/.update-hold" }
        for _ in 0..<5 { supervisor.tick() }
        #expect(supervisor.state == .mounted)
        #expect(mounter.unmountCalls == 0)
    }

    @Test func removesAStaleVolumeAtStart() throws {
        let mounter = FakeMounter()
        mounter.mounted = true
        let (supervisor, _, _) = try supervisor(mounter)
        #expect(supervisor.removeStale(timeout: 1))
        #expect(mounter.unmountCalls == 1)
        #expect(!mounter.isMounted())

        let stuck = FakeMounter()
        stuck.mounted = true
        stuck.stuck = true
        let (other, _, _) = try self.supervisor(stuck)
        #expect(!other.removeStale(timeout: 0.1))
        #expect(MountSupervisor(mounter: FakeMounter(), audit: nil).removeStale(timeout: 0.1))
    }

    @Test func stopUnmountsAndNeverMountsAgain() throws {
        let mounter = FakeMounter()
        let (supervisor, _, _) = try supervisor(mounter)
        supervisor.tick()
        #expect(supervisor.stop() == 0)
        #expect(!mounter.isMounted())
        for _ in 0..<3 { supervisor.tick() }
        #expect(mounter.mountCalls == 1)
        #expect(supervisor.state == .stopped)
    }

    static let realListing = """
             tech.samma.apps.shisa.debug.fs(0.1.0)
        \t            Path = /Users/me/b/Debug/Shisa.app/Contents/Extensions/ShisaFS.appex
        \t            UUID = BBF6A7B9-0ACC-4847-B4EC-E05E7BD2C4C5
        \t       Timestamp = 2026-12-11 04:15:11 +0000
        \t             SDK = com.apple.fskit.fsmodule
        \t   Parent Bundle = /Users/me/b/Debug/Shisa.app
        \t    Display Name = Shisa Debug FS
        \t      Short Name = Shisa Debug FS
        \t     Parent Name = Shisa
        \t        Platform = macOS

        +    tech.samma.apps.shisa.debug.fs(0.1.0)
        \t            Path = /Library/Application Support/Shisa Debug/Shisa.app/Contents/Extensions/ShisaFS.appex
        \t   Parent Bundle = /Library/Application Support/Shisa Debug/Shisa.app

             tech.samma.apps.shisa.fs(0.1.0)
        \t            Path = /Users/me/b/Release/Shisa.app/Contents/Extensions/ShisaFS.appex

             com.apple.fskit.msdos((null))
        \t            Path = /System/Library/ExtensionKit/Extensions/com.apple.fskit.msdos.appex

         (4 plug-ins)

        """

    @Test func pluginkitVerboseListingGivesEachCopyOfTheModule() {
        let copies = ModuleRegistration.parse(verboseOutput: Self.realListing, bundleID: "tech.samma.apps.shisa.debug.fs")
        #expect(copies.map(\.path) == [
            "/Users/me/b/Debug/Shisa.app/Contents/Extensions/ShisaFS.appex",
            "/Library/Application Support/Shisa Debug/Shisa.app/Contents/Extensions/ShisaFS.appex",
        ])
        #expect(copies.first?.version == "0.1.0")
        #expect(copies.last?.app == "/Library/Application Support/Shisa Debug/Shisa.app")
        #expect(ModuleRegistration.parse(verboseOutput: Self.realListing, bundleID: "tech.samma.apps.shisa.fs").count == 1)
        #expect(ModuleRegistration.parse(verboseOutput: Self.realListing, bundleID: "tech.samma.apps.shisa.debug").isEmpty)
        #expect(ModuleRegistration.parse(verboseOutput: "", bundleID: "tech.samma.apps.shisa.fs").isEmpty)
        #expect(ModuleCopy(identifier: "x", version: "1", path: "/x/Other.appex").app == nil)
    }

    @Test func theMountDecisionRefusesOnlyACopyThatRanAndWasRefused() {
        let installed = "/Library/Application Support/Shisa Debug/Shisa.app"
        let build = "/Users/me/b/Debug/Shisa.app"
        func registration(_ selected: String?, _ all: [String]) -> ModuleRegistration {
            let copy = { (app: String) in
                ModuleCopy(identifier: "tech.samma.apps.shisa.debug.fs", version: "0.1.0", path: app + "/" + ModuleRegistration.bundleSuffix)
            }
            return ModuleRegistration(selected: selected.map(copy), copies: all.map(copy))
        }
        let refused = ModuleCopyReport(RuntimeChecks.runningModule(path: build + "/" + ModuleRegistration.bundleSuffix, daemonApp: installed, build: .same),
                                       path: build + "/" + ModuleRegistration.bundleSuffix)
        #expect(registration(nil, []).state(refused: nil) == .notRegistered)
        #expect(registration(installed, [installed]).state(refused: nil) == .registered)
        #expect(registration(build, [installed, build]).state(refused: nil) == .registered)
        #expect(registration(installed, [installed, build]).state(refused: refused) == .wrongCopy)
        #expect(registration(nil, []).state(refused: refused) == .wrongCopy)
    }

    static let installedApp = InstallLayout(flavor: .debug).appPath
    static let installedModule = installedApp + "/" + ModuleRegistration.bundleSuffix
    static let buildModule = "/Users/me/b/Debug/Shisa.app/" + ModuleRegistration.bundleSuffix

    @Test func theDaemonAcceptsOnlyTheModuleInItsOwnBundle() {
        let own = RuntimeChecks.runningModule(path: Self.installedModule, daemonApp: Self.installedApp, build: .same)
        #expect(own.outcome == .pass)
        #expect(own.name == "module copy in use")
        #expect(own.detail.contains(Self.installedModule))
        #expect(RuntimeChecks.runningModule(path: Self.installedModule + "/Contents/MacOS/ShisaFS", daemonApp: Self.installedApp, build: .same).outcome == .pass)

        let other = RuntimeChecks.runningModule(path: Self.buildModule, daemonApp: Self.installedApp, build: .same)
        #expect(other.outcome == .doNotMount)
        #expect(other.detail.contains("runs from \(Self.buildModule), not from \(Self.installedModule)"))
        #expect(other.fix?.contains("`pluginkit -r \(Self.buildModule)` as yourself") == true)
        #expect(other.fix?.contains("rm -rf") == false)
        #expect(other.fix?.contains("sudo") == false)
        #expect(other.fix?.contains("`pluginkit -a '\(Self.installedModule)'`") == true)
        #expect(other.fix?.contains("File System Extensions again") == true)

        let inside = RuntimeChecks.runningModule(path: "/Users/me/b/Debug/Shisa.app/Contents/Extensions/ShisaFS.appex/Contents/MacOS/ShisaFS",
                                                 daemonApp: Self.installedApp, build: .same)
        #expect(inside.detail.contains("runs from \(Self.buildModule),"))

        #expect(RuntimeChecks.runningModule(path: Self.installedModule + "x", daemonApp: Self.installedApp, build: .same).outcome == .doNotMount)
        #expect(RuntimeChecks.runningModule(path: Self.installedApp + "/Contents/Extensions/Other.appex", daemonApp: Self.installedApp, build: .same).outcome == .doNotMount)
        #expect(RuntimeChecks.runningModule(path: Self.installedApp + "/Contents/Helpers/ShisaDaemon.app", daemonApp: Self.installedApp, build: .same).outcome == .doNotMount)
        #expect(RuntimeChecks.runningModule(path: nil, daemonApp: Self.installedApp, build: .same).outcome == .doNotMount)
        #expect(RuntimeChecks.runningModule(path: Self.installedModule, daemonApp: nil, build: .same).outcome == .doNotMount)

        let installedOther = RuntimeChecks.runningModule(path: Self.installedModule, daemonApp: "/Users/me/b/Debug/Shisa.app", build: .same)
        #expect(installedOther.fix?.contains("`sudo rm -rf '\(Self.installedApp)'`") == true)
    }

    @Test func theDaemonAcceptsOnlyTheBuildInItsOwnBundle() {
        let different = RuntimeChecks.runningModule(path: Self.installedModule, daemonApp: Self.installedApp, build: .different)
        #expect(different.outcome == .doNotMount)
        #expect(different.detail.contains("another cdhash"))
        #expect(different.fix?.contains("rm") == false)
        let unknown = RuntimeChecks.runningModule(path: Self.installedModule, daemonApp: Self.installedApp, build: .unknown)
        #expect(unknown.outcome == .doNotMount)
        #expect(unknown.detail.contains("cannot read the cdhash"))
        #expect(RuntimeChecks.runningModule(path: Self.buildModule, daemonApp: Self.installedApp, build: .different).detail.contains("not from"))
    }

    @Test func thePinnedRequirementNamesTheCdhash() {
        let hash: [UInt8] = Array(0..<20)
        let pinned = ModulePin.requirement(base: "identifier \"x\" and anchor apple generic", cdhash: hash)
        #expect(pinned == "(identifier \"x\" and anchor apple generic) and cdhash H\"000102030405060708090a0b0c0d0e0f10111213\"")
        #expect(ModulePin.requirement(base: "anchor apple", cdhash: []) == nil)
        #expect(ModulePin.requirement(base: "anchor apple", cdhash: Array(repeating: 1, count: 32)) == nil)
        var requirement: SecRequirement?
        #expect(SecRequirementCreateWithString(try! #require(pinned) as CFString, [], &requirement) == errSecSuccess)
    }

    @Test func aHostileCopyPathNeverReachesACommandUnquotedOrWithSudo() {
        let hostile = [
            "/Users/me/x'; rm -rf ~; echo '/Shisa.app/" + ModuleRegistration.bundleSuffix,
            "/Users/me/$(touch pwned)/Shisa.app/" + ModuleRegistration.bundleSuffix,
            "/Library/Application Support/Evil\"/Shisa.app/" + ModuleRegistration.bundleSuffix,
            "/Applications/Shisa.app/" + ModuleRegistration.bundleSuffix,
        ]
        func commands(_ fix: String?) -> [String] {
            (fix ?? "").split(separator: "`", omittingEmptySubsequences: false).enumerated()
                .filter { $0.offset % 2 == 1 }.map { String($0.element) }
        }
        let keep = "pluginkit -a " + ShellText.word(Self.installedModule)
        for path in hostile {
            let check = RuntimeChecks.runningModule(path: path, daemonApp: Self.installedApp, build: .same)
            #expect(commands(check.fix) == ["pluginkit -r " + ShellText.word(path), keep], "\(path)")
        }
        for unsafe in ["/Users/me/x\n`sudo rm -rf /`/Shisa.app/", "/Users/me/`id`/Shisa.app/", "/Users/me/\u{1b}[2J/Shisa.app/"] {
            let path = unsafe + ModuleRegistration.bundleSuffix
            let check = RuntimeChecks.runningModule(path: path, daemonApp: Self.installedApp, build: .same)
            #expect(check.outcome == .doNotMount)
            #expect(!check.detail.contains("\n") && !check.detail.contains("`") && !check.detail.contains("\u{1b}"), "\(path.debugDescription)")
            #expect(commands(check.fix) == [keep], "\(path.debugDescription)")
            #expect((check.fix ?? "").contains("not safe to put in a command"))
            #expect(commands(RuntimeChecks.removalFix([path], keep: Self.installedModule)) == [keep])
        }
    }

    @Test func pluginkitFieldsCannotForgeAPathForARecord() {
        let id = "tech.samma.apps.shisa.debug.fs"
        let forgedAfter = """
             \(id)(0.1.0)
            \t            Path = /Users/me/b/Debug/Shisa.app/Contents/Extensions/ShisaFS.appex
            \t    Display Name = x
            \t            Path = /Library/Application Support/Shisa Debug/Shisa.app/Contents/Extensions/ShisaFS.appex

            """
        #expect(ModuleRegistration.parse(verboseOutput: forgedAfter, bundleID: id).isEmpty)
        let pathNotFirst = """
             \(id)(0.1.0)
            \t            UUID = A
            \t            Path = /Users/me/b/Debug/Shisa.app/Contents/Extensions/ShisaFS.appex

            """
        #expect(ModuleRegistration.parse(verboseOutput: pathNotFirst, bundleID: id).isEmpty)
        let twoUUIDs = """
             \(id)(0.1.0)
            \t            Path = /Users/me/b/Debug/Shisa.app/Contents/Extensions/ShisaFS.appex
            \t            UUID = A
            \t            UUID = B

            """
        #expect(ModuleRegistration.parse(verboseOutput: twoUUIDs, bundleID: id).isEmpty)
        for bad in ["/Users/me/b/Other.app", "relative/Shisa.app/Contents/Extensions/ShisaFS.appex",
                    "/Users/me/../x/Shisa.app/Contents/Extensions/ShisaFS.appex", "/Users/me/\u{202E}x/Shisa.app/Contents/Extensions/ShisaFS.appex"] {
            let listing = " \(id)(0.1.0)\n\t            Path = \(bad)\n\n"
            #expect(ModuleRegistration.parse(verboseOutput: listing, bundleID: id).isEmpty, "\(bad)")
        }
        let indentedWithSpaces = " \(id)(0.1.0)\n            Path = /Users/me/b/Debug/Shisa.app/Contents/Extensions/ShisaFS.appex\n\n"
        #expect(ModuleRegistration.parse(verboseOutput: indentedWithSpaces, bundleID: id).isEmpty)
    }

    @Test func appexContainingFindsTheModuleBundle() {
        #expect(ModuleCopy.appex(containing: Self.buildModule + "/Contents/MacOS/ShisaFS") == Self.buildModule)
        #expect(ModuleCopy.appex(containing: Self.buildModule) == Self.buildModule)
        #expect(ModuleCopy.appex(containing: Self.buildModule + "x") == nil)
        #expect(ModuleCopy.appex(containing: "/x/ShisaFS") == nil)
    }

    @Test func aRefusedCopyBlocksWhileItIsOnDiskAndIsReportedOnce() {
        let present = Mutex<Set<String>>([Self.buildModule])
        let copies = ModuleCopyGuard { path in present.withLock { $0.contains(path) } }
        #expect(copies.report == nil)
        #expect(copies.statusCheck.result == CheckID.moduleInUse.result(.warn))
        #expect(copies.blocking() == nil)

        let wrong = ModuleCopyReport(path: Self.buildModule, daemonApp: Self.installedApp, build: .different)
        #expect(!wrong.accepted)
        #expect(copies.record(wrong))
        #expect(!copies.record(wrong))
        #expect(copies.blocking() == wrong)
        #expect(copies.report == wrong)
        #expect(copies.statusCheck == wrong.check)

        present.withLock { $0 = [] }
        #expect(copies.blocking() == nil)
        #expect(copies.record(wrong))
        present.withLock { $0 = [Self.buildModule] }

        let right = ModuleCopyReport(RuntimeChecks.runningModule(path: Self.installedModule, daemonApp: Self.installedApp, build: .same), path: Self.installedModule)
        #expect(right.accepted)
        #expect(!copies.record(right))
        #expect(copies.blocking() == nil)
        #expect(copies.report == right)
        #expect(copies.statusCheck == right.check)

        let stale = ModuleCopyReport(path: Self.installedModule, daemonApp: Self.installedApp, build: .different)
        present.withLock { $0 = [Self.installedModule] }
        #expect(copies.record(stale))
        #expect(copies.report?.path == Self.installedModule)
        #expect(copies.blocking() == nil)

        let unknown = ModuleCopyReport(RuntimeChecks.runningModule(path: nil, daemonApp: Self.installedApp, build: .same), path: nil)
        #expect(copies.record(unknown))
        #expect(copies.blocking() == nil)
    }

    @Test func aRefusedModuleIsUnmountedAndNotMountedAgainWhileItsCopyBlocks() throws {
        let mounter = FakeMounter()
        let (supervisor, audit, home) = try MountSupervisorTests().supervisor(mounter)
        defer { withExtendedLifetime(home) {} }
        supervisor.tick()
        #expect(supervisor.state == .mounted)

        mounter.set { $0.module = .wrongCopy }
        supervisor.moduleRefused()
        supervisor.tick()
        #expect(supervisor.state == .moduleOff(.wrongCopy))
        #expect(mounter.unmountCalls == 1)
        #expect(!mounter.isMounted())
        #expect(MountSupervisorTests().events(audit, .volumeLost) == 0)
        for _ in 0...MountSupervisor.moduleCheckTicks { supervisor.tick() }
        #expect(mounter.mountCalls == 1)

        mounter.set { $0.module = .registered }
        for _ in 0...MountSupervisor.moduleCheckTicks { supervisor.tick() }
        #expect(supervisor.state == .mounted)
        #expect(mounter.mountCalls == 2)
    }

    @Test func statusCarriesOnlyTheModuleVerdictAndRejectsOldReplies() throws {
        let wrong = ModuleCopyReport(RuntimeChecks.runningModule(path: Self.buildModule, daemonApp: Self.installedApp, build: .same), path: Self.buildModule)
        let report = StatusReport(mounted: false, gateMode: .hold, grants: [], problems: [], checks: [wrong.check.result])
        let data = try JSONEncoder().encode(report)
        #expect(try JSONDecoder().decode(StatusReport.self, from: data) == report)
        #expect(!String(decoding: data, as: UTF8.self).contains(Self.buildModule))
        #expect(report.checks == [CheckID.moduleInUse.result(.fail)])
        let old = Data(#"{"mounted":true,"gateMode":"hold","grants":[],"problems":[]}"#.utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(StatusReport.self, from: old) }
        #expect(wrong.check.outcome == .doNotMount)
        #expect(wrong.check.name == RuntimeChecks.runningModuleCheckName)
    }

    static func listing(_ apps: [String]) -> String {
        apps.map { "     tech.samma.apps.shisa.fs((null))\n\t            Path = \($0)/\(ModuleRegistration.bundleSuffix)\n\t            UUID = 12A7C31D-CC8E-490B-9F63-1375DBF690AD\n" }
            .joined(separator: "\n")
    }

    @Test func ensureRegistersTheOwnModuleOnlyWhenPluginkitDoesNotListIt() {
        let own = "/Library/Application Support/Shisa/Shisa.app"
        let hold = "/Library/Application Support/Shisa/.update-hold/Shisa.app"
        func run(_ listed: [[String]]) -> (registered: Bool, commands: [String], lists: Bool) {
            var listings = listed
            var commands: [String] = []
            let result = ModuleRegistration.ensure(app: own, query: {
                let apps = listings.count > 1 ? listings.removeFirst() : listings[0]
                return ModuleRegistration.query(bundleID: "tech.samma.apps.shisa.fs") { _ in Self.listing(apps) }
            }, register: { commands.append(([$0] + $1).joined(separator: " ")) })
            return (result.registered, commands, result.registration.lists(app: own))
        }

        let listed = run([[own]])
        #expect(!listed.registered)
        #expect(listed.commands.isEmpty)
        #expect(listed.lists)

        let withHold = run([[hold, own]])
        #expect(!withHold.registered)
        #expect(withHold.commands.isEmpty)

        var commands: [String] = []
        let slashed = ModuleRegistration.ensure(app: own + "/", query: {
            ModuleRegistration.query(bundleID: "tech.samma.apps.shisa.fs") { _ in Self.listing([hold, own]) }
        }, register: { commands.append(([$0] + $1).joined(separator: " ")) })
        #expect(!slashed.registered && commands.isEmpty, "the app path of a directory URL ends in / and names the same copy")

        let missing = run([[hold], [hold, own]])
        #expect(missing.registered)
        #expect(missing.commands == [
            "\(ModuleRegistration.lsregister) -f \(own)",
            "\(ModuleRegistration.pluginkit) -a \(own)/\(ModuleRegistration.bundleSuffix)",
        ])
        #expect(missing.lists)

        let none = run([[], []])
        #expect(none.registered)
        #expect(!none.lists)
    }

    @Test func queryAddsTheSelectedCopyWhenTheFullListingMissesIt() {
        let registration = ModuleRegistration.query(bundleID: "tech.samma.apps.shisa.debug.fs") { arguments in
            arguments.contains("-D") ? "" : Self.realListing
        }
        #expect(registration.selected?.path == "/Users/me/b/Debug/Shisa.app/Contents/Extensions/ShisaFS.appex")
        #expect(registration.copies.count == 1)
    }

    @Test func aWrongCopyIsAuditedWithItsDetailAndNeverMounted() throws {
        let mounter = WrongCopyMounter()
        let home = try TempHome()
        let audit = AuditLog(url: home.paths.auditLog)
        let supervisor = MountSupervisor(mounter: mounter, audit: audit)
        supervisor.tick()
        #expect(supervisor.state == .moduleOff(.wrongCopy))
        #expect(mounter.mountCalls.withLock { $0 } == 0)
        let line = AuditLog.entries(at: home.paths.auditLog).first { $0["event"] == .string(AuditEvent.moduleOff.rawValue) }
        #expect(line?["state"] == .string("wrong_copy"))
        #expect(line?["detail"] == .string("pluginkit selected /b/x.appex"))
    }
}

final class WrongCopyMounter: VolumeMounter {
    let mountCalls = Mutex(0)
    let mountPath = "/tmp/fake/.shisa-debug/mnt"

    func isMounted() -> Bool { false }

    func mount() -> MountAttempt {
        mountCalls.withLock { $0 += 1 }
        return .mounted
    }

    func unmount() -> Int32 { 0 }
    func moduleState() -> FileSystemModuleState { .wrongCopy }

    func moduleCopyCheck() -> RuntimeCheck? {
        RuntimeCheck(id: .fileSystemModule, outcome: .doNotMount, detail: "pluginkit selected /b/x.appex")
    }
}
