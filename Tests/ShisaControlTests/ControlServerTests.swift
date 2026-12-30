import Darwin
import Foundation
import ShisaCore
import ShisaXPC
import Testing
@testable import ShisaControl

@Suite(.serialized) struct ControlServerTests {
    final class Fixture {
        let rig: ControlRig
        let name = "test.control.\(UUID().uuidString.prefix(8))"
        let listener: XPCControlListener

        init(admission: CallerAdmission = .test) throws {
            rig = try ControlRig()
            listener = XPCControlListener(service: .anonymous(name: name), admission: admission, handler: rig.handler)
            listener.start()
        }

        deinit {
            listener.stop()
        }

        func connect() throws -> XPCControlClient {
            try XPCControlClient.connect(to: .endpoint(listener.endpoint!, name: name), peerCheck: .off, helloTimeout: 5)
        }
    }

    @Test func newLockClientRevokesLiveGrantsAtTheMemoryAndConnectionLimits() async throws {
        _ = try await #require(processExitsWith: .exitCode(0)) {
            var limit = rlimit(rlim_cur: 1 << 20, rlim_max: 1 << 20)
            guard setrlimit(RLIMIT_MEMLOCK, &limit) == 0 else { exit(2) }
            try MemoryStartup.prepareForDaemon()
            guard try ControlServerTests.lockUnderPressure(limit: Int(limit.rlim_cur)) else { exit(3) }
            exit(0)
        }
    }

    private static func lockUnderPressure(limit: Int) throws -> Bool {
        let fixture = try Fixture()
        let clients = try (0..<CallerRole.cli.rules.limits.maxConnections).map { _ in try fixture.connect() }
        defer { clients.forEach { $0.close() } }
        let grants = fixture.rig.grants
        let page = Int(getpagesize())
        var plaintext = [SecureBytes]()
        for index in 0..<(limit / page) {
            guard let bytes = try? SecureBytes(count: page) else { break }
            plaintext.append(bytes)
            grants.add(fileID: "grant-\(index)", plaintext: bytes, source: .open, expiry: .at(Date().addingTimeInterval(60)))
        }
        guard !plaintext.isEmpty, grants.liveGrant("grant-0") === plaintext.first,
              (try? SecureBytes(count: 1)) == nil else { return false }
        let client = try fixture.connect()
        defer { client.close() }
        return try client.call(.lock, timeout: 5) == .ok && grants.liveGrant("grant-0") == nil
            && plaintext.allSatisfy(\.wiped)
    }

    @Test func answersSequentialRequestsOnOneConnection() async throws {
        let fixture = try Fixture()
        let client = try fixture.connect()
        guard case .status(let report) = try client.call(.status, timeout: 5) else {
            Issue.record("expected a status")
            return
        }
        #expect(report.mounted)
        #expect(try client.call(.list, timeout: 5) == .list([], folders: [], groups: []))
        #expect(try client.call(.lock, timeout: 5) == .ok)
    }

    @Test func aClientThatFailsTheRequirementIsRefusedBeforeTheHandler() async throws {
        let fixture = try Fixture(admission: .control)
        #expect(throws: XPCControlClientError.self) {
            try XPCControlClient.connect(to: .endpoint(fixture.listener.endpoint!, name: fixture.name), peerCheck: .off, helloTimeout: 3)
        }
        #expect(AuditLog.entries(at: fixture.rig.paths.auditLog).isEmpty)
    }

    @Test func stopClosesClients() async throws {
        let fixture = try Fixture()
        let client = try fixture.connect()
        #expect(try client.call(.status, timeout: 5) != .ok)
        fixture.listener.stop()
        #expect(throws: XPCControlClientError.closed) { try client.receive(timeout: 3) }
    }

    @Test func aLeaseKeepsItsConnectionAndEndsWhenItCloses() async throws {
        let fixture = try Fixture()
        let entry = try await fixture.rig.setUpProtected("a", sampleContent(12))
        let client = try fixture.connect()
        let request = ControlRequest.lease(selection: FileSelection(paths: [entry.path]), seconds: nil, endOnLock: false, command: ["x"])
        guard case .granted = try client.call(request, timeout: 5) else {
            Issue.record("expected grants")
            return
        }
        #expect(fixture.rig.grants.liveGrant(entry.id) != nil)
        #expect(throws: XPCControlClientError.timedOut) { try client.receive(timeout: 0.3) }
        client.close()
        #expect(waitUntil { fixture.rig.grants.liveGrant(entry.id) == nil })
    }

    @Test func aLeaseEndReachesTheClient() async throws {
        let fixture = try Fixture()
        let entry = try await fixture.rig.setUpProtected("a", sampleContent(12))
        let client = try fixture.connect()
        let request = ControlRequest.lease(selection: FileSelection(paths: [entry.path]), seconds: nil, endOnLock: false, command: ["x"])
        guard case .granted = try client.call(request, timeout: 5) else {
            Issue.record("expected grants")
            return
        }
        let other = try fixture.connect()
        #expect(try other.call(.lock, timeout: 5) == .ok)
        #expect(try client.receive(timeout: 5) == .leaseEnded(reason: .lock))
        #expect(throws: XPCControlClientError.closed) { try client.receive(timeout: 3) }
    }

    @Test func addOverXPCMovesThePlaintextOnlyToTheDaemon() async throws {
        let fixture = try Fixture()
        let content = sampleContent(200)
        let url = try fixture.rig.plainFile("viaxpc", content)
        let client = try fixture.connect()
        guard case .entry(let entry) = try client.call(.protect(path: url.path(percentEncoded: false), groups: [], content: content), timeout: 10) else {
            Issue.record("expected an entry")
            return
        }
        #expect(entry.file.size == 200)
        #expect(isSymlink(url))
    }

    @Test func theLargestAllowedFileFitsInOneMessage() async throws {
        let fixture = try Fixture()
        let content = sampleContent(2_000_000)
        let url = try fixture.rig.plainFile("big", content)
        let client = try fixture.connect()
        guard case .entry(let entry) = try client.call(.protect(path: url.path(percentEncoded: false), groups: [], content: content), timeout: 10) else {
            Issue.record("expected an entry")
            return
        }
        #expect(entry.file.size == 2_000_000)
    }

    @Test func initOnAnExistingVaultIsRefused() async throws {
        let fixture = try Fixture()
        let client = try fixture.connect()
        #expect(isErrorCode(try client.call(.initialize(replaceKeys: false), timeout: 5), .exists))
        #expect(isErrorCode(try client.call(.initialize(replaceKeys: true), timeout: 5), .exists))
    }
}
