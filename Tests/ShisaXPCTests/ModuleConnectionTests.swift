import Foundation
import ShisaFSProtocol
import Synchronization
import Testing
import XPC
@testable import ShisaXPC

private final class FakeDaemon: @unchecked Sendable {
    typealias Reply = @Sendable (ModuleRequest) -> ModuleReply?

    private let listener = xpc_connection_create(nil, DispatchQueue(label: "fake.daemon"))
    private let lock = NSLock()
    private let reply: Reply
    private var requests: [ModuleRequest] = []
    private var peers: [xpc_connection_t] = []
    private var awaitingHello: Set<ObjectIdentifier> = []
    private var unanswered: [xpc_object_t] = []
    private var opened = 0
    private var currentGeneration = UUID()
    var generation: UUID { lock.withLock { currentGeneration } }
    func renew() { lock.withLock { currentGeneration = UUID() } }
    private var delayFirstOpen: Bool
    private var delayed: [(xpc_connection_t, xpc_object_t)] = []
    private let delayReads: Bool

    var hasDelayedReply: Bool { lock.withLock { !delayed.isEmpty } }

    func releaseReplies() {
        let messages = lock.withLock {
            defer { delayed.removeAll() }
            return delayed
        }
        for (connection, reply) in messages { xpc_connection_send_message(connection, reply) }
    }

    private let alterPayload: @Sendable (Data) -> Data

    init(delayReads: Bool = false, delayFirstOpen: Bool = false,
         alterPayload: @escaping @Sendable (Data) -> Data = { $0 }, reply: @escaping Reply = { $0 == .hello ? .hello(version: ModuleWire.version) : .opened }) {
        self.delayReads = delayReads
        self.delayFirstOpen = delayFirstOpen
        self.alterPayload = alterPayload
        self.reply = reply
        xpc_connection_set_event_handler(listener) { [weak self] peer in
            guard let self, xpc_get_type(peer) == XPC_TYPE_CONNECTION else { return }
            accept(peer)
        }
        xpc_connection_activate(listener)
    }

    deinit {
        xpc_connection_cancel(listener)
    }

    var target: XPCControlClient.Target { .endpoint(xpc_endpoint_create(listener), name: "fake.daemon") }
    var received: [ModuleRequest] { lock.withLock { requests } }
    var openConnections: Int { lock.withLock { peers.count } }
    var connectionsEver: Int { lock.withLock { opened } }

    func dropConnections() {
        lock.withLock { peers }.forEach { xpc_connection_cancel($0) }
    }

    func broadcast(_ event: ModuleEvent) throws {
        let message = xpc_dictionary_create(nil, nil, 0)
        Self.set(try ModuleWire.encode(event), in: message)
        lock.withLock { peers }.forEach { xpc_connection_send_message($0, message) }
    }

    private static func set(_ data: Data, in message: xpc_object_t) {
        data.withUnsafeBytes { xpc_dictionary_set_data(message, ModuleWire.messageKey, $0.baseAddress!, $0.count) }
    }

    private func accept(_ peer: xpc_connection_t) {
        let transport = ModuleServerSession()
        nonisolated(unsafe) let connection = peer
        xpc_connection_set_event_handler(peer) { [weak self] event in
            guard let self else { return }
            guard xpc_get_type(event) == XPC_TYPE_DICTIONARY else {
                lock.withLock {
                    awaitingHello.remove(ObjectIdentifier(connection))
                    peers.removeAll { $0 === connection }
                }
                return
            }
            answer(event, on: connection, transport: transport)
        }
        lock.withLock {
            peers.append(peer)
            awaitingHello.insert(ObjectIdentifier(peer))
            opened += 1
            xpc_connection_activate(peer)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(2)) { [weak self] in
            self?.expireUngreetedPeer(connection)
        }
    }

    private func expireUngreetedPeer(_ peer: xpc_connection_t) {
        lock.withLock {
            if awaitingHello.remove(ObjectIdentifier(peer)) != nil {
                peers.removeAll { $0 === peer }
                xpc_connection_cancel(peer)
            }
        }
    }

    private func answer(_ message: xpc_object_t, on connection: xpc_connection_t, transport: ModuleServerSession) {
        var length = 0
        guard let pointer = xpc_dictionary_get_data(message, ModuleWire.messageKey, &length),
              let request = try? ModuleWire.decode(ModuleRequest.self, from: Data(bytes: pointer, count: length)),
              let answer = xpc_dictionary_create_reply(message)
        else { return }
        lock.withLock {
            if request == .hello { awaitingHello.remove(ObjectIdentifier(connection)) }
            requests.append(request)
        }
        guard let reply = reply(request), let data = try? ModuleWire.encode(reply) else {
            lock.withLock { unanswered.append(answer) }
            return
        }
        let generation = self.generation
        switch request {
        case .hello:
            try? transport.greet(message, reply: answer)
        case .open:
            ModuleTransport.setGeneration(generation, on: answer)
        case .read:
            let sequence = xpc_dictionary_get_uint64(message, ModuleTransport.sequence)
            let encoded = Data(bytes: pointer, count: length)
            if let cipher = transport.accept(sequence: sequence), ModuleTransport.generation(of: message) == generation,
               let sealed = try? Data("synthetic".utf8).withUnsafeBytes({
                   try cipher.seal($0, request: encoded, sequence: sequence, generation: generation)
               }) {
                ModuleTransport.set(alterPayload(sealed), ModuleWire.bytesKey, on: answer)
            }
        default: break
        }
        Self.set(data, in: answer)
        let held = lock.withLock {
            switch request {
            case .open where delayFirstOpen: delayFirstOpen = false
            case .read where delayReads: break
            default: return false
            }
            delayed.append((connection, answer))
            return true
        }
        if !held { xpc_connection_send_message(connection, answer) }
    }
}

private final class Answers: Sendable {
    private let replies = Mutex<[ModuleReply]>([])

    var all: [ModuleReply] { replies.withLock { $0 } }

    func add(_ answer: ModuleAnswer) {
        replies.withLock { $0.append(answer.reply) }
    }
}

@Suite(.serialized) struct ModuleConnectionTests {
    private static let request = ModuleRequest.list(directory: ModulePath.root)
    private static let failure = ModuleReply.failure(errno: EIO)

    private func connection(to daemon: FakeDaemon, peerCheck: PeerCheck = .off, onEvent: @escaping @Sendable (ModuleEvent) -> Void = { _ in },
                            onReconnect: @escaping @Sendable () -> Void = {}) -> ModuleConnection {
        ModuleConnection(to: daemon.target, peerCheck: peerCheck, onEvent: onEvent, onReconnect: onReconnect)
    }

    private func call(_ connection: ModuleConnection) -> ModuleReply? {
        let answers = Answers()
        connection.send(Self.request, completion: answers.add)
        return waitUntil { !answers.all.isEmpty } ? answers.all[0] : nil
    }

    @Test(arguments: [false, true])
    func onlyAuthenticatedReadReachesTheCaller(tamper: Bool) throws {
        let marker = Data("synthetic".utf8)
        let daemon = FakeDaemon(alterPayload: { encrypted in
            #expect(encrypted.range(of: marker) == nil)
            return tamper ? marker : encrypted
        }, reply: { request in
            switch request {
            case .hello: .hello(version: ModuleWire.version)
            case .open: .opened
            case .read: .bytes(count: marker.count)
            default: nil
            }
        })
        let events = EventRecorder()
        let connection = connection(to: daemon, onEvent: events.add)
        connection.open()
        defer { connection.close() }
        let answers = Answers()
        let caller = ModuleCaller(realUID: 501, effectiveUID: 501)
        connection.send(.open(path: "/a", caller: caller, write: false, kind: .open), completion: answers.add)
        try #require(waitUntil { answers.all == [.opened] })
        let read = ModuleRequest.read(path: "/a", offset: 0, length: marker.count)
        connection.send(read) { answer in
            defer { answer.bytes?.wipe() }
            if tamper { #expect(answer.bytes == nil) }
            else { #expect((try? answer.bytes?.withUnsafeBytes { Data($0) }) == marker) }
            answers.add(answer)
        }
        try #require(waitUntil { answers.all.count == 2 })
        #expect(answers.all.last == (tamper ? Self.failure : .bytes(count: marker.count)))
        try daemon.broadcast(.grantsEnded(fileIDs: ["a"], generations: [daemon.generation]))
        try #require(waitUntil { !events.events.isEmpty })
        connection.send(read, completion: answers.add)
        #expect(waitUntil { answers.all.last == .failure(errno: EACCES) })
        #expect(daemon.received.filter { $0 == read }.count == 1)
    }

    @Test(arguments: [false, true])
    func delayedReadIsDiscardedAfterRevokeOrDisconnect(disconnect: Bool) throws {
        let daemon = FakeDaemon(delayReads: true, reply: { request in
            switch request {
            case .hello: .hello(version: ModuleWire.version)
            case .open: .opened
            case .read: .bytes(count: 9)
            default: nil
            }
        })
        let events = EventRecorder()
        let connection = connection(to: daemon, onEvent: events.add)
        connection.open()
        defer { connection.close() }
        let answers = Answers()
        let caller = ModuleCaller(realUID: 501, effectiveUID: 501)
        connection.send(.open(path: "/a", caller: caller, write: false, kind: .open), completion: answers.add)
        try #require(waitUntil { answers.all == [.opened] })
        connection.send(.read(path: "/a", offset: 0, length: 9)) { answer in
            #expect(answer.bytes == nil)
            answers.add(answer)
        }
        try #require(waitUntil { daemon.hasDelayedReply })
        if disconnect {
            connection.close()
        } else {
            try daemon.broadcast(.grantsEnded(fileIDs: ["a"], generations: [daemon.generation]))
            try #require(waitUntil { !events.events.isEmpty })
        }
        daemon.releaseReplies()
        try #require(waitUntil { answers.all.count == 2 })
        #expect(answers.all.last == (disconnect ? Self.failure : .failure(errno: EACCES)))
    }

    @Test(arguments: [false, true])
    func lateOpenCannotUndoCloseOrReplaceANewerOpen(reopen: Bool) throws {
        let daemon = FakeDaemon(delayFirstOpen: true, reply: { request in
            switch request {
            case .hello: .hello(version: ModuleWire.version)
            case .open: .opened
            case .close: .closed
            case .read: .bytes(count: 9)
            default: nil
            }
        })
        let connection = connection(to: daemon)
        connection.open()
        defer { connection.close() }
        let answers = Answers()
        let caller = ModuleCaller(realUID: 501, effectiveUID: 501)
        let open = ModuleRequest.open(path: "/a", caller: caller, write: false, kind: .open)
        connection.send(open, completion: answers.add)
        try #require(waitUntil { daemon.hasDelayedReply })
        daemon.renew()
        connection.send(reopen ? open : .close(path: "/a", caller: caller), completion: answers.add)
        try #require(waitUntil { answers.all == [reopen ? .opened : .closed] })
        daemon.releaseReplies()
        try #require(waitUntil { answers.all.last == .failure(errno: ECANCELED) })
        connection.send(.read(path: "/a", offset: 0, length: 9)) { answer in
            defer { answer.bytes?.wipe() }
            if reopen { #expect(answer.generation == daemon.generation) }
            answers.add(answer)
        }
        #expect(waitUntil { answers.all.last == (reopen ? .bytes(count: 9) : .failure(errno: EACCES)) })
    }

    @Test func delayedOpenCanShareAnUpgradeGeneration() throws {
        let daemon = FakeDaemon(delayFirstOpen: true)
        let connection = connection(to: daemon)
        connection.open()
        defer { connection.close() }
        let answers = Answers()
        let caller = ModuleCaller(realUID: 501, effectiveUID: 501)
        connection.send(.open(path: "/a", caller: caller, write: false, kind: .open), completion: answers.add)
        try #require(waitUntil { daemon.hasDelayedReply })
        connection.send(.open(path: "/a", caller: caller, write: false, kind: .upgrade), completion: answers.add)
        try #require(waitUntil { answers.all == [.opened] })
        daemon.releaseReplies()
        #expect(waitUntil { answers.all == [.opened, .opened] })
    }

    @Test func expiryRejectsALateOpenReply() throws {
        let daemon = FakeDaemon(delayFirstOpen: true)
        let events = EventRecorder()
        let connection = connection(to: daemon, onEvent: events.add)
        connection.open()
        defer { connection.close() }
        let answers = Answers()
        let caller = ModuleCaller(realUID: 501, effectiveUID: 501)
        connection.send(.open(path: "/a", caller: caller, write: false, kind: .open), completion: answers.add)
        try #require(waitUntil { daemon.hasDelayedReply })
        try daemon.broadcast(.grantsEnded(fileIDs: ["a"], generations: [daemon.generation]))
        try #require(waitUntil { !events.events.isEmpty })
        daemon.releaseReplies()
        #expect(waitUntil { answers.all == [.failure(errno: EACCES)] })
    }

    @Test(arguments: [ModuleOpenKind.open, .upgrade], [false, true])
    func sameGrantPreservesDelayedReadOnlyWithoutAClose(kind: ModuleOpenKind, close: Bool) throws {
        let daemon = FakeDaemon(delayReads: true, reply: { request in
            switch request {
            case .hello: .hello(version: ModuleWire.version)
            case .open: .opened
            case .close: .closed
            case .read: .bytes(count: 9)
            default: nil
            }
        })
        let connection = connection(to: daemon)
        connection.open()
        defer { connection.close() }
        let answers = Answers()
        let reads = Answers()
        let caller = ModuleCaller(realUID: 501, effectiveUID: 501)
        connection.send(.open(path: "/a", caller: caller, write: false, kind: .open), completion: answers.add)
        try #require(waitUntil { answers.all == [.opened] })
        connection.send(.read(path: "/a", offset: 0, length: 9)) { answer in
            defer { answer.bytes?.wipe() }
            if close { #expect(answer.bytes == nil) }
            else { #expect(answer.bytes?.count == 9) }
            reads.add(answer)
        }
        try #require(waitUntil { daemon.hasDelayedReply })
        if close {
            connection.send(.close(path: "/a", caller: caller), completion: answers.add)
            try #require(waitUntil { answers.all.last == .closed })
        }
        connection.send(.open(path: "/a", caller: caller, write: false, kind: kind), completion: answers.add)
        try #require(waitUntil { answers.all.filter { $0 == .opened }.count == 2 })
        daemon.releaseReplies()
        #expect(waitUntil { reads.all == [close ? .failure(errno: EACCES) : .bytes(count: 9)] })
    }

    @Test func oldExpiryDuringRenewedReadPreservesNewGrant() throws {
        let daemon = FakeDaemon(delayReads: true, reply: { request in
            switch request {
            case .hello: .hello(version: ModuleWire.version)
            case .open: .opened
            case .read: .bytes(count: 9)
            default: nil
            }
        })
        let events = EventRecorder()
        let connection = connection(to: daemon, onEvent: events.add)
        connection.open()
        defer { connection.close() }
        let answers = Answers()
        let caller = ModuleCaller(realUID: 501, effectiveUID: 501)
        let open = ModuleRequest.open(path: "/a", caller: caller, write: false, kind: .open)
        connection.send(open, completion: answers.add)
        try #require(waitUntil { answers.all == [.opened] })
        let old = daemon.generation
        daemon.renew()
        connection.send(open, completion: answers.add)
        try #require(waitUntil { answers.all == [.opened, .opened] })
        connection.send(.read(path: "/a", offset: 0, length: 9)) { answer in
            defer { answer.bytes?.wipe() }
            #expect(answer.generation == daemon.generation)
            #expect(answer.bytes?.count == 9)
            answers.add(answer)
        }
        try #require(waitUntil { daemon.hasDelayedReply })
        try daemon.broadcast(.grantsEnded(fileIDs: ["a"], generations: [old]))
        try #require(waitUntil { !events.events.isEmpty })
        daemon.releaseReplies()
        #expect(waitUntil { answers.all.last == .bytes(count: 9) })
    }

    @Test func requestsWaitForTheHelloAndThenGoOut() {
        let daemon = FakeDaemon()
        let connection = connection(to: daemon)
        connection.open()
        let answers = Answers()
        for _ in 0..<20 { connection.send(Self.request, completion: answers.add) }
        #expect(waitUntil { answers.all.count == 20 })
        #expect(answers.all.allSatisfy { $0 == .opened })
        #expect(daemon.received.first == .hello && daemon.received.filter { $0 == .hello }.count == 1)
        #expect(daemon.connectionsEver == 1)
    }

    @Test func aConnectionThatIsNotOpenRefusesRequestsAndSendsNothing() {
        let daemon = FakeDaemon()
        let connection = connection(to: daemon)
        #expect(call(connection) == Self.failure)
        #expect(daemon.connectionsEver == 0)
    }

    @Test func closeEndsTheConnectionAndOpenMakesItWorkAgain() {
        let daemon = FakeDaemon()
        let connection = connection(to: daemon)
        for round in 1...40 {
            connection.open()
            #expect(call(connection) == .opened)
            connection.close()
            #expect(call(connection) == Self.failure)
            #expect(waitUntil { daemon.openConnections == 0 }, "round \(round)")
        }
        #expect(daemon.connectionsEver == 40)
    }

    @Test func aReleasedConnectionEndsWithoutClose() {
        let daemon = FakeDaemon()
        weak var released: ModuleConnection?
        do {
            let connection = connection(to: daemon)
            released = connection
            connection.open()
            #expect(call(connection) == .opened)
        }
        #expect(waitUntil { daemon.openConnections == 0 && released == nil })
    }

    @Test func closeAnswersARequestThatTheDaemonHolds() {
        let daemon = FakeDaemon(reply: { $0 == .hello ? .hello(version: ModuleWire.version) : nil })
        let connection = connection(to: daemon)
        connection.open()
        let answers = Answers()
        connection.send(Self.request, completion: answers.add)
        #expect(waitUntil { daemon.received.contains(Self.request) })
        #expect(answers.all.isEmpty)
        connection.close()
        #expect(waitUntil { answers.all == [Self.failure] })
    }

    @Test func closeAnswersTheRequestsThatWaitForTheHello() {
        let daemon = FakeDaemon(reply: { _ in nil })
        let connection = connection(to: daemon)
        connection.open()
        let answers = Answers()
        for _ in 0..<3 { connection.send(Self.request, completion: answers.add) }
        #expect(waitUntil { daemon.received == [.hello] })
        connection.close()
        #expect(waitUntil { answers.all == Array(repeating: Self.failure, count: 3) })
        #expect(daemon.received == [.hello])
    }

    @Test func eachRequestGetsOneAnswerWhileTheConnectionOpensAndCloses() {
        let daemon = FakeDaemon()
        let connection = connection(to: daemon)
        let answers = Answers()
        let count = 2000
        DispatchQueue.concurrentPerform(iterations: count) { index in
            switch index % 20 {
            case 0: connection.open()
            case 7: connection.close()
            case 13: daemon.dropConnections()
            default: break
            }
            connection.send(Self.request, completion: answers.add)
        }
        #expect(waitUntil(timeout: 20) { answers.all.count == count })
        Thread.sleep(forTimeInterval: 0.2)
        #expect(answers.all.count == count)
        connection.close()
        #expect(waitUntil { daemon.openConnections == 0 })
        connection.open()
        #expect(call(connection) == .opened)
    }

    @Test func aRequirementThatCannotBeSetSendsNothing() {
        let daemon = FakeDaemon()
        let connection = connection(to: daemon, peerCheck: .requirement("this is (no requirement"))
        connection.open()
        for _ in 0..<3 { #expect(call(connection) == Self.failure) }
        #expect(daemon.received.isEmpty)
    }

    @Test func aDaemonThatFailsTheRequirementGetsOnlyTheHello() {
        let daemon = FakeDaemon()
        let connection = connection(to: daemon, peerCheck: .requirement(ControlIdentity.daemonRequirement))
        connection.open()
        #expect(call(connection) == Self.failure)
        #expect(daemon.received.allSatisfy { $0 == .hello })
    }

    @Test func aWrongHelloReplyFailsTheRequestAndTheNextOneTriesAgain() {
        let versions = Mutex([ModuleWire.version + 1])
        let daemon = FakeDaemon(reply: { request in
            guard request == .hello else { return .opened }
            return .hello(version: versions.withLock { $0.popLast() } ?? ModuleWire.version)
        })
        let connection = connection(to: daemon)
        connection.open()
        #expect(call(connection) == Self.failure)
        #expect(!daemon.received.contains(Self.request))
        #expect(call(connection) == .opened)
    }

    @Test func aLossDuringTheHelloFailsTheRequestAndTheNextOneConnects() {
        let holds = Mutex(true)
        let daemon = FakeDaemon(reply: { request in
            guard request == .hello else { return .opened }
            return holds.withLock { $0 } ? nil : .hello(version: ModuleWire.version)
        })
        let connection = connection(to: daemon)
        connection.open()
        let answers = Answers()
        connection.send(Self.request, completion: answers.add)
        #expect(waitUntil { daemon.received == [.hello] })
        holds.withLock { $0 = false }
        daemon.dropConnections()
        #expect(waitUntil { answers.all == [Self.failure] })
        #expect(call(connection) == .opened)
    }

    @Test func aNewConnectionAfterALossOrACloseReportsItOnce() {
        let daemon = FakeDaemon()
        let reconnects = Answers()
        let connection = connection(to: daemon, onReconnect: { reconnects.add(ModuleAnswer(reply: .closed)) })
        connection.open()
        #expect(call(connection) == .opened)
        #expect(reconnects.all.isEmpty)
        daemon.dropConnections()
        #expect(waitUntil { daemon.openConnections == 0 })
        #expect(waitUntil { call(connection) == .opened })
        #expect(reconnects.all.count == 1)
        connection.close()
        connection.open()
        #expect(call(connection) == .opened)
        #expect(reconnects.all.count == 2)
    }

    @Test func anEventOfTheDaemonArrives() throws {
        let daemon = FakeDaemon()
        let received = EventRecorder()
        let connection = connection(to: daemon, onEvent: received.add)
        connection.open()
        #expect(call(connection) == .opened)
        try daemon.broadcast(.grantsEnded(fileIDs: ["a"], generations: [daemon.generation]))
        #expect(waitUntil { received.events == [.grantsEnded(fileIDs: ["a"], generations: [daemon.generation])] })
    }
}

private final class EventRecorder: Sendable {
    private let received = Mutex<[ModuleEvent]>([])

    var events: [ModuleEvent] { received.withLock { $0 } }

    @Sendable func add(_ event: ModuleEvent) {
        received.withLock { $0.append(event) }
    }
}
