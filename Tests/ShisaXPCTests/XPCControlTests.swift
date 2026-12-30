import Foundation
import ShisaCore
import Testing
import XPC
@testable import ShisaXPC

@Suite struct XPCControlListenerTests {
    @Test func answersSequentialRequestsAfterHello() throws {
        let fixture = ListenerFixture()
        let client = try fixture.connect()
        guard case .status(let report) = try client.call(.status, timeout: 5) else {
            Issue.record("expected a status")
            return
        }
        #expect(report.mounted)
        #expect(try client.call(.list, timeout: 5) == .list([], folders: [], groups: []))
        #expect(try client.call(.lock, timeout: 5) == .ok)
        #expect(fixture.handler.requests.withLock { $0 } == [.status, .list, .lock])
    }

    @Test func nativeStatusEvidenceReachesTheAppAndCLIOutsidePortableJSON() throws {
        let app = "/Applications/Shisa.app"
        let module = RuntimeChecks.runningModule(path: ModuleRegistration.modulePath(app: app), daemonApp: app, build: .different)
        let epoch = RuntimeChecks.storeEpoch(bundle: 5, store: 2)
        var providerFailure = StatusReport(mounted: false, gateMode: .hold, grants: [], problems: [], checks: [module.result])
        providerFailure.nativeCheck = module
        var epochFailure = StatusReport(closed: .closed(epoch))
        epochFailure.nativeCheck = epoch

        let temporary = RuntimeChecks.integrityKeyUnavailable
        var unavailable = StatusReport(closed: .closed(temporary))
        unavailable.nativeCheck = temporary

        var keychain = StatusReport(closed: .closed(RuntimeChecks.keychainUnavailable))
        keychain.nativeCheck = RuntimeChecks.keychainUnavailable
        for report in [providerFailure, epochFailure, unavailable, keychain] {
            let fixture = ListenerFixture(handler: RecordingHandler(statusReport: report))
            for role in [CallerRole.cli, .app] {
                let client = try fixture.connect(role: role)
                defer { client.close() }
                #expect(try client.call(.status, timeout: 5) == .status(report))
            }
            let raw = fixture.raw()
            raw.sendHello()
            _ = try #require(raw.next())
            raw.sendRequest(try ControlCoding.encode(ControlRequest.status))
            guard case .status(let portable) = try #require(raw.response()) else {
                Issue.record("expected a status")
                return
            }
            #expect(portable.nativeCheck == nil)
            #expect(portable.checks == report.checks)
        }
    }

    @Test func nativeEvidenceMustMatchAFailedStatusCheck() throws {
        let check = RuntimeChecks.storeEpoch(bundle: 4, store: 1)
        let wrongStatus = ControlResponse.status(StatusReport(closed: .locked))
        var data = try ControlCoding.encode(wrongStatus)
        try ControlWire.appendEvidence(check, to: &data)
        #expect(throws: ControlCodingError.malformed) { try ControlWire.response(from: data) }
    }

    @Test func nativeEvidenceHasItsOwnLimitAndFitsThePayloadLimit() throws {
        var check = RuntimeChecks.storeEpoch(bundle: 5, store: 2)
        var data = Data(repeating: 32, count: ControlCoding.maxMessageBytes)
        try ControlWire.appendEvidence(check, to: &data)
        #expect(try ControlWire.splitResponse(data).evidence.isEmpty)
        check.detail = String(repeating: "x", count: 16_385)
        data = Data()
        try ControlWire.appendEvidence(check, to: &data)
        #expect(try ControlWire.splitResponse(data).evidence.isEmpty)
        data = Data([0]) + Data(repeating: 32, count: 16_385)
        #expect(throws: ControlCodingError.malformed) { try ControlWire.splitResponse(data) }
        #expect(throws: ControlCodingError.malformed) { try ControlWire.splitResponse(Data(count: ControlCoding.maxMessageBytes + 1)) }
    }

    @Test func theHelloReplyNamesTheServiceAndTheProtocolVersion() throws {
        let fixture = ListenerFixture()
        let raw = fixture.raw()
        raw.sendHello()
        let reply = try #require(raw.next())
        #expect(ControlWire.versions(inHelloReply: reply, service: fixture.name) == controlProtocolVersion...controlProtocolVersion)
        #expect(ControlWire.versions(inHelloReply: reply, service: "another.service") == nil)
    }

    @Test func aRequestBeforeHelloIsRefusedAndNeverHandled() throws {
        let fixture = ListenerFixture()
        let raw = fixture.raw()
        raw.sendRequest(try ControlCoding.encode(ControlRequest.status))
        #expect(raw.next() == nil)
        #expect(raw.waitUntilClosed())
        #expect(fixture.handler.count == 0)
    }

    @Test func aHelloWithContentIsRefused() throws {
        let fixture = ListenerFixture()
        let raw = fixture.raw()
        let hello = ControlWire.hello(share: ControlHandshake().share)
        xpc_dictionary_set_string(hello, "extra", "content")
        raw.send(hello)
        #expect(raw.next() == nil)
        #expect(raw.waitUntilClosed())
    }

    @Test func anOversizedRequestIsRefusedAndTheConnectionCloses() throws {
        let fixture = ListenerFixture()
        let raw = fixture.raw()
        raw.sendHello()
        _ = try #require(raw.next())
        raw.sendRequest(Data(repeating: 0x20, count: ControlCoding.maxMessageBytes + 1))
        #expect(raw.next() == nil)
        #expect(raw.waitUntilClosed())
        #expect(fixture.handler.count == 0)
    }

    @Test func theClientRefusesToSendAnOversizedRequest() throws {
        let fixture = ListenerFixture()
        let client = try fixture.connect()
        let content = Data(count: ControlCoding.maxMessageBytes)
        #expect(throws: XPCControlClientError.self) {
            try client.send(.protect(path: "~/big", groups: [], content: content))
        }
        #expect(try client.call(.status, timeout: 5) != .ok)
    }

    @Test func malformedRequestsGetOneErrorAndClosure() throws {
        let fixture = ListenerFixture()
        for text in ["this is not json", #"{"v":6,"op":"status"}"#, #"{"op":"explode"}"#,
                     #"{"op":"status","op":"list"}"#, String(repeating: "[", count: 100_000)] {
            let raw = fixture.raw()
            raw.sendHello()
            _ = try #require(raw.next())
            raw.sendRequest(Data(text.utf8))
            #expect(isErrorCode(try #require(raw.response()), .usage))
            #expect(raw.waitUntilClosed())
            #expect(raw.next() == nil)
        }
        #expect(fixture.handler.count == 0)
    }

    @Test func aMessageWithoutDataIsRefused() throws {
        let fixture = ListenerFixture()
        let raw = fixture.raw()
        raw.sendHello()
        _ = try #require(raw.next())
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(message, ControlWire.kindKey, "request")
        xpc_dictionary_set_string(message, ControlWire.dataKey, #"{"v":2,"op":"status"}"#)
        raw.send(message)
        #expect(raw.next() == nil)
        #expect(raw.waitUntilClosed())
        #expect(fixture.handler.count == 0)
    }

    @Test func anIdleConnectionClosesAfterTheTimeout() throws {
        let fixture = ListenerFixture(limits: RoleLimits(idleTimeout: 0.4))
        let client = try fixture.connect()
        #expect(try client.call(.status, timeout: 5) != .ok)
        #expect(throws: XPCControlClientError.closed) { try client.receive(timeout: 3) }
        #expect(waitUntil { fixture.listener.connectionCount == 0 })

        let silent = fixture.raw()
        silent.sendHello()
        #expect(silent.next() != nil)
        #expect(silent.waitUntilClosed(timeout: 3))
        #expect(waitUntil { fixture.listener.connectionCount == 0 })
    }

    @Test func aLongRequestIsNotIdle() throws {
        let fixture = ListenerFixture(handler: RecordingHandler(reloadSeconds: 1), limits: RoleLimits(idleTimeout: 0.4))
        let client = try fixture.connect()
        #expect(try client.call(.reload, timeout: 5) == .ok)
        #expect(try client.call(.lock, timeout: 5) == .ok)
    }

    @Test func aLeaseStaysOpenPastTheIdleTimeoutAndEndsWhenTheClientCloses() throws {
        let fixture = ListenerFixture(limits: RoleLimits(idleTimeout: 0.3))
        let client = try fixture.connect()
        #expect(try client.call(.lease(selection: FileSelection(all: true), seconds: nil, endOnLock: false, command: ["x"]), timeout: 5) == .granted([]))
        Thread.sleep(forTimeInterval: 0.8)
        #expect(fixture.listener.connectionCount == 1)
        client.close()
        #expect(waitUntil { fixture.listener.connectionCount == 0 })
    }

    @Test func oneSlotIsLeftForLockWhenAllOthersAreBusy() throws {
        let fixture = ListenerFixture(limits: RoleLimits(maxConnections: 2))
        let lease = ControlRequest.lease(selection: FileSelection(all: true), seconds: nil, endOnLock: false, command: ["x"])
        let first = try fixture.connect()
        let second = try fixture.connect()
        #expect(try first.call(lease, timeout: 5) == .granted([]))
        #expect(try second.call(lease, timeout: 5) == .granted([]))

        let reserved = try fixture.connect()
        #expect(throws: XPCControlClientError.self) { try fixture.connect(helloTimeout: 1) }
        #expect(try reserved.call(.lock, timeout: 5) == .ok)
        let refused = try reserved.call(.status, timeout: 5)
        #expect(isErrorCode(refused, .failure))
        #expect(throws: XPCControlClientError.closed) { try reserved.receive(timeout: 3) }

        let again = try fixture.connect()
        #expect(isErrorCode(try again.call(.list, timeout: 5), .failure))
        #expect(fixture.handler.requests.withLock { $0 }.filter { $0 == .lock }.count == 1)

        first.close()
        #expect(waitUntil { fixture.listener.connectionCount <= 1 })
        let afterwards = try fixture.connect()
        #expect(try afterwards.call(.list, timeout: 5) == .list([], folders: [], groups: []))
    }

    @Test func aClaimedFirstMessageGivesTheConnectionToTheSideChannelWithNoIdleTimeout() throws {
        let fixture = ListenerFixture(limits: RoleLimits(idleTimeout: 0.3))
        let side = RecordingSideChannel()
        fixture.listener.replaceSideChannel(side)

        let module = fixture.raw()
        module.send(RecordingSideChannel.message("one"))
        #expect(module.next().map(RecordingSideChannel.text) == "one")
        Thread.sleep(forTimeInterval: 0.8)
        module.sendHello()
        module.send(RecordingSideChannel.message("two"))
        #expect(module.next().map(RecordingSideChannel.text) == "two")
        #expect(side.received == ["one", "?", "two"])
        #expect(fixture.handler.count == 0)

        let client = try fixture.connect()
        #expect(try client.call(.list, timeout: 5) == .list([], folders: [], groups: []))
        let late = fixture.raw()
        late.sendHello()
        #expect(late.next() != nil)
        late.send(RecordingSideChannel.message("three"))
        #expect(late.next() == nil)
        #expect(!side.received.contains("three"))

        #expect(side.closedCount == 0)
        xpc_connection_cancel(module.connection)
        #expect(waitUntil { side.closedCount == 1 })
    }

    @Test func withoutASideChannelAClaimedMessageIsRefusedLikeAnyMessageBeforeHello() throws {
        let fixture = ListenerFixture()
        let raw = fixture.raw()
        raw.send(RecordingSideChannel.message("one"))
        #expect(raw.next() == nil)
        #expect(raw.waitUntilClosed())
    }

    @Test func aMachServiceThatLaunchdDidNotGiveUsIsReportedAsFailed() {
        let reports = FakeService.Recorder()
        let name = ControlIdentity.testServicePrefix + "unregistered-\(UUID().uuidString.prefix(8))"
        let listener = XPCControlListener(service: .machService(name), admission: .test, handler: RecordingHandler(), report: { event in
            if case .listenerFailed = event { reports.append(event.description) }
        })
        listener.start()
        defer { listener.stop() }
        #expect(waitUntil { reports.all.count == 1 })
        #expect(reports.all.first?.contains(name) == true)
    }

    @Test func stopClosesEveryConnection() throws {
        let fixture = ListenerFixture()
        let client = try fixture.connect()
        #expect(try client.call(.status, timeout: 5) != .ok)
        fixture.listener.stop()
        #expect(throws: XPCControlClientError.closed) { try client.receive(timeout: 3) }
    }

    @Test func aPeerThatFailsTheClientRequirementNeverReachesTheHandler() throws {
        let requirement = ControlIdentity.requirement(for: [ControlIdentity.cli])
        let fixture = ListenerFixture(admission: CallerAdmission(peerCheck: .requirement(requirement), roles: [(.cli, requirement)]))
        #expect(throws: XPCControlClientError.self) { try fixture.connect(helloTimeout: 3) }
        let raw = fixture.raw()
        raw.sendHello()
        raw.sendRequest(try ControlCoding.encode(ControlRequest.lock))
        #expect(raw.waitUntilClosed())
        #expect(fixture.handler.count == 0)
        #expect(waitUntil { fixture.reports.all.contains("refused a peer that does not meet the client code requirement") })
    }
}

@Suite struct XPCControlClientTests {
    static func badReplies() -> [(String, @Sendable (String) -> xpc_object_t?)] {
        [
            ("no reply", { _ in nil }),
            ("zero minimum version", { name in ControlWire.helloReply(service: name, versions: 0...6, share: ControlHandshake().share) }),
            ("wrong service", { _ in ControlWire.helloReply(service: "DUH2FZN555.other.daemon", versions: 6...6, share: ControlHandshake().share) }),
            ("wrong protocol version", { name in
                let reply = ControlWire.helloReply(service: name, versions: controlProtocolVersion...controlProtocolVersion, share: ControlHandshake().share)
                xpc_dictionary_set_int64(reply, ControlWire.oldestVersionKey, Int64(controlProtocolVersion + 1))
                return reply
            }),
            ("a response instead of hello", { _ in ControlWire.message(.response, data: (try? ControlCoding.encode(ControlResponse.ok)) ?? Data()) }),
            ("an extra key", { name in
                let reply = ControlWire.helloReply(service: name, versions: controlProtocolVersion...controlProtocolVersion, share: ControlHandshake().share)
                xpc_dictionary_set_bool(reply, "trusted", true)
                return reply
            }),
        ]
    }

    @Test func refusesAServiceWhoseHelloReplyIsMissingOrWrong() throws {
        for (label, reply) in Self.badReplies() {
            let fake = FakeService(reply: reply)
            #expect(throws: XPCControlClientError.self, "\(label)") {
                try XPCControlClient.connect(to: .endpoint(fake.endpoint, name: fake.name), peerCheck: .off, helloTimeout: 1)
            }
            #expect(fake.messages == ["hello:kind,protocol,share_v1"], "\(label): the fake must get only the hello")
        }
    }

    @Test func acceptsAFakeOnlyWhenItsReplyIsRight() throws {
        let fake = FakeService { name in ControlWire.helloReply(service: name, versions: controlProtocolVersion...controlProtocolVersion, share: ControlHandshake().share) }
        _ = try XPCControlClient.connect(to: .endpoint(fake.endpoint, name: fake.name), peerCheck: .off, helloTimeout: 2)
        #expect(fake.messages == ["hello:kind,protocol,share_v1"])
    }

    @Test func refusesAServiceThatFailsTheDaemonRequirementAndSendsNoRequest() throws {
        let fixture = ListenerFixture()
        #expect(throws: XPCControlClientError.self) {
            try fixture.connect(peerCheck: .requirement(ControlIdentity.daemonRequirement), helloTimeout: 3)
        }
        let fake = FakeService { name in ControlWire.helloReply(service: name, versions: controlProtocolVersion...controlProtocolVersion, share: ControlHandshake().share) }
        #expect(throws: XPCControlClientError.self) {
            try XPCControlClient.connect(to: .endpoint(fake.endpoint, name: fake.name),
                                         peerCheck: .requirement(ControlIdentity.daemonRequirement), helloTimeout: 3)
        }
        #expect(fake.messages == ["hello:kind,protocol,share_v1"])
        #expect(fixture.handler.count == 0)
    }

    @Test func aRequirementThatCannotBeSetSendsNothing() throws {
        let fake = FakeService { name in ControlWire.helloReply(service: name, versions: controlProtocolVersion...controlProtocolVersion, share: ControlHandshake().share) }
        #expect(throws: XPCControlClientError.notGenuine("cannot set the daemon requirement")) {
            try XPCControlClient.connect(to: .endpoint(fake.endpoint, name: fake.name), peerCheck: .requirement("this is (no requirement"),
                                         helloTimeout: 1)
        }
        Thread.sleep(forTimeInterval: 0.2)
        #expect(fake.messages.isEmpty)
    }

    @Test func anInvalidReplyClosesTheConnection() throws {
        for data in [Data(#"{"kind":"status","status":null}"#.utf8), try ControlCoding.encode(ControlResponse.ok)] {
            let inbox = Inbox()
            #expect(inbox.accept(ControlWire.helloReply(service: "test", versions: 6...6, share: ControlHandshake().share)))
            _ = try inbox.hello(timeout: 0)
            let (client, server) = try ControlTransportTests.pair()
            try inbox.install(client)
            _ = try inbox.begin(.status, data: Data())
            let message = try server.seal(data)
            #expect(!inbox.accept(message))
            #expect(throws: XPCControlClientError.self) { try inbox.next(timeout: 0) }
            #expect(throws: XPCControlClientError.self) { try inbox.begin(.status, data: Data()) }
        }
    }

    @Test func aMissingServiceIsReportedAsNotGenuine() {
        #expect {
            try XPCControlClient.connect(to: .machService(ControlIdentity.testServicePrefix + "missing-\(UUID().uuidString)"), peerCheck: .off,
                                         helloTimeout: 3)
        } throws: { error in
            guard case XPCControlClientError.notGenuine = error else { return false }
            return String(describing: error).contains("daemon not running or not genuine")
        }
    }
}

@Suite struct ControlIdentityTests {
    @Test func requirementsNameTheTeamAndTheParts() {
        #expect(ControlIdentity.base == "local.swiftpm.shisa.debug")
        #expect(ControlIdentity.machService == "SWIFTPM000.local.swiftpm.shisa.debug.daemon")
        #expect(ControlIdentity.daemonRequirement
            == #"anchor apple generic and certificate leaf[subject.OU] = "SWIFTPM000" and (identifier "local.swiftpm.shisa.debug.daemon")"#)
        #expect(ControlIdentity.clientRequirement.hasSuffix(
            #"(identifier "local.swiftpm.shisa.debug" or identifier "local.swiftpm.shisa.debug.cli" or identifier "local.swiftpm.shisa.debug.fs")"#))
    }

    @Test func endpointsUseTheMachServiceAndTheOtherSidesRequirement() throws {
        let client = try ControlEndpoint.forClient(environment: [:])
        #expect(client == ControlEndpoint(serviceName: ControlIdentity.machService, peerCheck: .requirement(ControlIdentity.daemonRequirement)))
        let daemon = try ControlEndpoint.forDaemon(environment: [:])
        #expect(daemon == ControlEndpoint(serviceName: ControlIdentity.machService, peerCheck: .requirement(ControlIdentity.clientRequirement)))
    }

    @Test func theTestServiceMustHaveTheTestPrefix() throws {
        let name = ControlIdentity.testServicePrefix + "abc"
        #expect(try ControlEndpoint.forClient(environment: [ControlEndpoint.testServiceVariable: name])
            == ControlEndpoint(serviceName: name, peerCheck: .off))
        for bad in [ControlIdentity.machService, ControlIdentity.testServicePrefix, "com.example.test.abc"] {
            #expect(throws: ControlEndpointError.badTestService(bad)) {
                try ControlEndpoint.forDaemon(environment: [ControlEndpoint.testServiceVariable: bad])
            }
        }
    }
}

func isErrorCode(_ response: ControlResponse, _ expected: ControlErrorCode) -> Bool {
    if case .error(let code, _, _) = response { return code == expected }
    return false
}
