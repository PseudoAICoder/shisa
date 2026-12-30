import Foundation
import Security
import ShisaCore
import Synchronization
import Testing
import XPC
@testable import ShisaXPC

/// Opens the event stream of an `EventHub`, as the daemon does.
private final class StreamingHandler: ControlRequestHandling {
    let hub = EventHub()

    func handle(_ request: ControlRequest, peer: any ControlPeer) {
        guard case .subscribe(let after) = request else {
            peer.send(.ok)
            return
        }
        let app = hub.app
        guard let id = hub.subscribe(after: after, role: peer.role, opened: {
            peer.openStream(.subscribed) { request in
                if case .shown(let id, let visible) = request { app.answer(id, visible: visible) }
                return .ok
            }
        }, deliver: { peer.send(.event($0)) }, closed: { peer.closeStream() }) else { return }
        while !peer.waitForClosure(timeout: 60) {}
        hub.unsubscribe(id)
    }
}

private final class StreamFixture {
    let name = "test.stream.\(UUID().uuidString.prefix(8))"
    let handler = StreamingHandler()
    let listener: XPCControlListener
    let reports = FakeService.Recorder()

    init(limits: RoleLimits = RoleLimits()) {
        let reports = reports
        listener = XPCControlListener(service: .anonymous(name: name), admission: .test, handler: handler, rules: { role in
            var rules = role.rules
            rules.limits = limits
            return rules
        }, report: { reports.append($0.description) })
        listener.start()
    }

    deinit { listener.stop() }

    func connect(_ role: CallerRole = .cli) throws -> XPCControlClient {
        try XPCControlClient.connect(to: .endpoint(listener.endpoint!, name: name), peerCheck: .off, testRole: role, helloTimeout: 5)
    }

    func raw() -> RawConnection { RawConnection(xpc_connection_create_from_endpoint(listener.endpoint!)) }
}

private let opened = EventDraft.vaultOpened(.start)

@Suite struct CallerRoleListenerTests {
    static let requests: [ControlRequest] = [
        .status, .list, .protect(path: "~/x", groups: [], content: Data()), .update(path: "~/x", content: Data()), .delete(.path("~/x")),
        .undelete(.path("~/x")), .purge(fileIDs: [], allDeleted: true), .unprotect(selection: FileSelection(all: true)),
        .approve(selection: FileSelection(all: true), seconds: nil),
        .lease(selection: FileSelection(all: true), seconds: nil, endOnLock: false, command: ["x"]), .lock, .reload,
        .protectFolder(path: "~/x", groups: []), .purgeVersions(fileIDs: []), .initialize(replaceKeys: false), .backup(.status), .groupList,
        .groupAdd(group: "a", paths: []), .groupRemove(group: "a", paths: []), .groupDelete(group: "aws"), .groupSet(group: "a", unlockTogether: true),
        .subscribe(after: nil), .shown(id: 1, visible: true),
    ]

    @Test func aRequestOutsideTheRoleIsDeniedForEachRoleAndEachRequest() throws {
        #expect(Set(Self.requests.map(\.operation)) == Set(ControlOperation.allCases))
        for role in [CallerRole.cli, .app] {
            let fixture = ListenerFixture()
            for request in Self.requests {
                let client = try fixture.connect(role: role)
                let response = try client.call(request, timeout: 5)
                #expect(isErrorCode(response, .denied) == !role.allows(request.operation), "\(role) \(request.operation)")
                client.close()
            }
            let allowed = Self.requests.map(\.operation).filter(role.allows)
            #expect(fixture.handler.requests.withLock { $0.map(\.operation) } == allowed)
        }
    }

    @Test func aDeniedRequestIsReportedAndTheConnectionStays() throws {
        let fixture = ListenerFixture()
        let client = try fixture.connect(role: .app)
        let lease = ControlRequest.lease(selection: FileSelection(all: true), seconds: nil, endOnLock: false, command: ["x"])
        #expect(isErrorCode(try client.call(lease, timeout: 5), .denied))
        #expect(try client.call(.lock, timeout: 5) == .ok)
        #expect(fixture.reports.all.contains("refused lease from the role app"))
    }

    @Test func anUnsupportedVersionGetsOnlyTheRangeThenClosure() throws {
        for version in [5, 7] {
            let fixture = ListenerFixture()
            let raw = fixture.raw()
            raw.sendHello(version: version)
            let reply = try #require(raw.next())
            #expect(ControlWire.versions(inHelloReply: reply, service: fixture.name) == 6...6)
            #expect(raw.waitUntilClosed())
            #expect(raw.next() == nil)
        }
        let newer = ListenerFixture(versions: 7...8)
        #expect(throws: XPCControlClientError.unsupportedVersion(supported: 7...8)) { try newer.connect() }
    }

    @Test func aMissingOrInvalidVersionClosesTheConnection() throws {
        let fixture = ListenerFixture()
        for version in [nil, 0, -1] as [Int?] {
            let raw = fixture.raw()
            let hello = xpc_dictionary_create(nil, nil, 0)
            xpc_dictionary_set_string(hello, ControlWire.kindKey, "hello")
            ModuleTransport.set(ControlHandshake().share, ControlWire.shareKey, on: hello)
            if let version { xpc_dictionary_set_int64(hello, ControlWire.versionKey, Int64(version)) }
            raw.send(hello)
            #expect(raw.next() == nil)
            #expect(raw.waitUntilClosed())
        }
    }

    @Test func theFileSystemHasNoExtraPlaceForLock() throws {
        let fixture = ListenerFixture(limits: RoleLimits(maxConnections: 1))
        let side = RecordingSideChannel()
        fixture.listener.replaceSideChannel(side)
        let first = fixture.raw()
        first.send(RecordingSideChannel.message("first"))
        #expect(first.next().map(RecordingSideChannel.text) == "first")
        let extra = fixture.raw()
        extra.send(RecordingSideChannel.message("extra"))
        #expect(extra.waitUntilClosed())
        #expect(side.received == ["first"])
        #expect(try fixture.connect().call(.lock, timeout: 5) == .ok)
    }

    @Test func theLimitsOfOneRoleDoNotTakeThePlacesOfAnother() throws {
        let fixture = ListenerFixture(limits: RoleLimits(maxConnections: 1))
        let lease = ControlRequest.lease(selection: FileSelection(all: true), seconds: nil, endOnLock: false, command: ["x"])
        let cli = try fixture.connect()
        #expect(try cli.call(lease, timeout: 5) == .granted([]))
        let reserved = try fixture.connect()
        #expect(try reserved.call(.lock, timeout: 5) == .ok)
        #expect(try fixture.connect(role: .app).call(.list, timeout: 5) == .list([], folders: [], groups: []))
    }

    private static func ownRequirement() throws -> String {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        try #require(SecCodeCopySelf([], &code) == errSecSuccess)
        try #require(SecCodeCopyStaticCode(try #require(code), [], &staticCode) == errSecSuccess)
        try #require(SecCodeCopySigningInformation(try #require(staticCode), [], &information) == errSecSuccess)
        let hash = try #require((information as? [String: Any])?[kSecCodeInfoUnique as String] as? Data)
        return "cdhash H\"\(hash.map { String(format: "%02x", $0) }.joined())\""
    }

    @Test func theRoleComesFromTheCodeThatSentTheMessage() throws {
        let own = try Self.ownRequirement()
        let other = "identifier \"another.program\""
        for (role, requirements) in [(CallerRole.app, [(CallerRole.cli, other), (.app, own)]), (.cli, [(.cli, own), (.app, other)])] {
            let fixture = ListenerFixture(admission: CallerAdmission(peerCheck: .off, roles: requirements))
            let client = try fixture.connect()
            let lease = ControlRequest.lease(selection: FileSelection(all: true), seconds: nil, endOnLock: false, command: ["x"])
            #expect(isErrorCode(try client.call(lease, timeout: 5), .denied) == (role == .app), "the name in hello does not count")
        }
        let nobody = ListenerFixture(admission: CallerAdmission(peerCheck: .off, roles: [(.cli, other)]))
        #expect(throws: XPCControlClientError.self) { try nobody.connect() }
        #expect(nobody.handler.count == 0)
    }

    @Test func onlyTheModuleMayUseTheSideChannel() throws {
        let own = try Self.ownRequirement()
        for (role, isModule) in [(CallerRole.fileSystem, true), (.cli, false)] {
            let fixture = ListenerFixture(admission: CallerAdmission(peerCheck: .off, roles: [(role, own)]))
            let side = RecordingSideChannel()
            fixture.listener.replaceSideChannel(side)
            let raw = fixture.raw()
            raw.send(RecordingSideChannel.message("one"))
            if isModule {
                #expect(raw.next().map(RecordingSideChannel.text) == "one")
            } else {
                #expect(raw.next() == nil)
                #expect(side.received.isEmpty)
            }
        }
    }

    @Test func aNewSideChannelClosesTheConnectionsOfTheOldOne() throws {
        let fixture = ListenerFixture()
        let old = RecordingSideChannel()
        fixture.listener.replaceSideChannel(old)
        let raw = fixture.raw()
        raw.send(RecordingSideChannel.message("one"))
        #expect(raw.next() != nil)
        let client = try fixture.connect()
        fixture.listener.replaceSideChannel(RecordingSideChannel())
        #expect(raw.waitUntilClosed())
        #expect(waitUntil { old.closedCount == 1 })
        #expect(try client.call(.lock, timeout: 5) == .ok)
    }
}

@Suite struct EventStreamTests {
    @Test func aSubscriberGetsWhatItMissedAndThenEachNewEventOnce() throws {
        let fixture = StreamFixture()
        let ids = try (0..<3).map { _ in try #require(fixture.handler.hub.post(opened)).id }
        let events = try fixture.connect().subscribe(after: ids[0], timeout: 5)
        let new = try #require(fixture.handler.hub.post(opened))
        #expect(try (0..<3).map { _ in try events.next(timeout: 5).id } == [ids[1], ids[2], new.id])
        #expect(throws: XPCControlClientError.timedOut) { try events.next(timeout: 0.1) }
    }

    @Test func anUnansweredVisibilityReportTimesOut() throws {
        let handshake = ControlHandshake()
        let versions = controlProtocolVersion...controlProtocolVersion
        let subscribed = try ControlCoding.encode(ControlResponse.subscribed)
        let reply = Mutex<Data?>(nil)
        let fake = FakeService { name, message in
            if let share = ControlWire.share(in: message) {
                guard let server = try? handshake.establish(peer: share, service: name, version: controlProtocolVersion,
                                                            supported: versions, initiator: false),
                      let sealed = try? server.seal(subscribed) else { return nil }
                reply.withLock { $0 = try? ControlWire.payload(of: sealed, expecting: .response, limit: 1024) }
                return ControlWire.helloReply(service: name, versions: versions, share: handshake.share)
            }
            return reply.withLock { data in
                defer { data = nil }
                return data.map { ControlWire.message(.response, data: $0) }
            }
        }
        let client = try XPCControlClient.connect(to: .endpoint(fake.endpoint, name: fake.name), peerCheck: .off, testRole: .app)
        let stream = try client.subscribe(timeout: 5)
        defer { stream.close() }
        #expect(throws: XPCControlClientError.timedOut) { try stream.shown(1, timeout: 0.1) }
    }

    @Test func theStreamStaysOpenPastTheIdleTimeout() throws {
        let fixture = StreamFixture(limits: RoleLimits(idleTimeout: 0.3))
        let events = try fixture.connect().subscribe(timeout: 5)
        Thread.sleep(forTimeInterval: 1)
        let event = fixture.handler.hub.post(opened)
        #expect(try events.next(timeout: 5) == event)
    }

    @Test func streamMessagesAreFlatAndAnInvalidOperationEndsTheStream() throws {
        let fixture = StreamFixture()
        let raw = fixture.raw()
        raw.sendHello(role: "app")
        #expect(raw.next() != nil)
        raw.sendRequest(try ControlCoding.encode(ControlRequest.subscribe(after: nil)))
        guard case .subscribed? = raw.response() else {
            Issue.record("expected subscribed")
            return
        }
        fixture.handler.hub.report(opened)
        guard case .event(let event)? = raw.response() else {
            Issue.record("expected event")
            return
        }
        raw.sendRequest(try ControlCoding.encode(ControlRequest.shown(id: event.id, visible: true)))
        #expect(raw.response() == .ok)
        raw.sendRequest(try ControlCoding.encode(ControlRequest.status))
        #expect(raw.response().map { isErrorCode($0, .usage) } == true)
        #expect(raw.waitUntilClosed())
    }

    @Test func aVisibilityReportLeavesEarlierEventsInOrder() throws {
        let fixture = StreamFixture()
        let stream = try fixture.connect(.app).subscribe(timeout: 5)
        let first = try #require(fixture.handler.hub.post(opened))
        let second = try #require(fixture.handler.hub.post(opened))
        try stream.shown(first.id)
        try stream.shown(second.id)
        #expect(try stream.next(timeout: 5) == first)
        #expect(try stream.next(timeout: 5) == second)
    }

    @Test func theAnswerOfTheAppReachesThePresenter() throws {
        let fixture = StreamFixture()
        let hub = fixture.handler.hub
        let fallback = Mutex(0)
        hub.setPresenters([AppPresenter(app: hub.app, timeout: 60, wake: {}), SecurityProblemPresenter { _ in
            fallback.withLock { $0 += 1 }
            return true
        }])
        let events = try fixture.connect(.app).subscribe(timeout: 5)
        hub.report(.fileSystemOff())
        try events.shown(try events.next(timeout: 5).id)
        hub.report(.fileSystemOff())
        try events.shown(try events.next(timeout: 5).id, visible: false)
        #expect(waitUntil { fallback.withLock { $0 } == 1 })
        events.close()
        #expect(waitUntil { !hub.app.isSubscribed })
    }

    @Test func aStopOfTheDaemonEndsTheStream() throws {
        let fixture = StreamFixture()
        let events = try fixture.connect().subscribe(timeout: 5)
        fixture.listener.stop()
        #expect(throws: XPCControlClientError.closed) { try events.next(timeout: 5) }
    }

    @Test func aSubscriberThatStopsReadingLosesItsConnectionButNoEvent() throws {
        let fixture = StreamFixture()
        let hub = fixture.handler.hub
        let events = try fixture.connect().subscribe(timeout: 5)
        var ids: [Int] = []
        while fixture.listener.connectionCount > 0 && ids.count < 2 * Inbox.capacity {
            ids.append(try #require(hub.post(opened)).id)
            usleep(200)
        }
        #expect(waitUntil { fixture.listener.connectionCount == 0 })
        var read: [Int] = []
        #expect(throws: XPCControlClientError.closed) {
            while true { read.append(try events.next(timeout: 5).id) }
        }
        #expect(read.count >= Inbox.capacity && read == Array(ids.prefix(read.count)))
        let again = try fixture.connect().subscribe(after: ids[ids.count - 3], timeout: 5)
        #expect(try again.next(timeout: 5).id == ids[ids.count - 2])
    }

    @Test func theModuleMayNotSubscribe() throws {
        let fixture = StreamFixture()
        #expect(throws: XPCControlClientError.self) { try fixture.connect(.fileSystem).subscribe(timeout: 5) }
    }
}
