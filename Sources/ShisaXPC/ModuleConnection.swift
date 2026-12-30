import Dispatch
import Foundation
import os
import ShisaCore
import ShisaFSProtocol
import Synchronization
import XPC

/// The module's connection to `shisad` (install spec 6.2, 8). The connection carries the daemon's code
/// requirement, and the first message is a `hello` with an ephemeral public key: no request goes out until a reply to it passed
/// the requirement, so a fake service under the daemon's name never sees a request.
///
/// It starts closed. While it is open, the first request connects, and the next request connects again after a loss.
/// Each request gets exactly one answer: `EIO` when the connection is closed, is lost or cannot be made.
public final class ModuleConnection: Sendable {
    private enum Phase {
        case closed
        case idle
        case greeting(Channel, waiting: [PendingRequest])
        case ready(Channel)

        var channel: Channel? {
            switch self {
            case .closed, .idle: nil
            case .greeting(let channel, _), .ready(let channel): channel
            }
        }

        var waiting: [PendingRequest] {
            if case .greeting(_, let waiting) = self { waiting } else { [] }
        }
    }

    private struct State {
        var phase = Phase.closed
        var wasReady = false
    }

    private enum Step {
        case refuse, wait
        case greet(Channel)
        case sent, rejected
    }

    private static let log = Logger(subsystem: ControlIdentity.fileSystem, category: "fs")

    private let target: XPCControlClient.Target
    private let peerCheck: PeerCheck
    private let queue = DispatchQueue(label: "\(ControlIdentity.fileSystem).daemon", attributes: .concurrent)
    private let state = Mutex(State())
    private let onEvent: @Sendable (ModuleEvent) -> Void
    private let onDisconnect: @Sendable () -> Void
    private let onReconnect: @Sendable () -> Void

    /// `onReconnect` runs each time the daemon answers a new `hello` after the first one: events of the time between are lost.
    public convenience init(onEvent: @escaping @Sendable (ModuleEvent) -> Void, onReconnect: @escaping @Sendable () -> Void,
                            onDisconnect: @escaping @Sendable () -> Void = {}) {
        self.init(to: .machService(ControlIdentity.machService), peerCheck: .requirement(ControlIdentity.daemonRequirement),
                  onEvent: onEvent, onReconnect: onReconnect, onDisconnect: onDisconnect)
    }

    init(to target: XPCControlClient.Target, peerCheck: PeerCheck, onEvent: @escaping @Sendable (ModuleEvent) -> Void,
         onReconnect: @escaping @Sendable () -> Void,
         onDisconnect: @escaping @Sendable () -> Void = {}) {
        self.target = target
        self.peerCheck = peerCheck
        self.onEvent = onEvent
        self.onReconnect = onReconnect
        self.onDisconnect = onDisconnect
    }

    /// Lets requests connect. Does nothing when the connection is open.
    public func open() {
        state.withLock { state in
            if case .closed = state.phase { state.phase = .idle }
        }
    }

    /// Ends the connection to the daemon. Each request that has no answer yet, and each later one until `open`, gets `EIO`.
    public func close() {
        disconnect(then: .closed)
    }

    /// Sends `request`. `completion` runs once, on any thread.
    public func send(_ request: ModuleRequest, completion: @escaping (ModuleAnswer) -> Void) {
        guard let message = try? ModuleWire.encode(request) else {
            completion(ModuleAnswer(reply: .failure(errno: EINVAL)))
            return
        }
        let pending = PendingRequest(request: request, message: message, completion: completion)
        switch state.withLock({ place(pending, in: &$0.phase) }) {
        case .refuse: pending.fail()
        case .wait: break
        case .greet(let channel): greet(channel)
        case .sent: break
        case .rejected: pending.reject()
        }
    }

    private func place(_ pending: PendingRequest, in phase: inout Phase) -> Step {
        switch phase {
        case .closed:
            return .refuse
        case .idle:
            guard let channel = makeChannel() else { return .refuse }
            phase = .greeting(channel, waiting: [pending])
            return .greet(channel)
        case .greeting(let channel, let waiting):
            phase = .greeting(channel, waiting: waiting + [pending])
            return .wait
        case .ready(let channel):
            return transmit(pending, on: channel) ? .sent : .rejected
        }
    }

    private func makeChannel() -> Channel? {
        let connection = target.makeConnection(queue: queue)
        guard peerCheck.apply(to: connection) else {
            Self.log.error("cannot set the daemon requirement on the connection; nothing was sent")
            XPCText.refuse(connection)
            return nil
        }
        let channel = Channel(connection)
        xpc_connection_set_event_handler(connection) { [weak self, weak channel] event in
            guard let self, let channel else { return }
            receive(event, on: channel)
        }
        xpc_connection_activate(connection)
        return channel
    }

    private func greet(_ channel: Channel) {
        guard let hello = try? ModuleWire.encode(ModuleRequest.hello) else {
            disconnect(only: channel, then: .idle)
            return
        }
        let handshake = ModuleHandshake()
        let message = xpc_dictionary_create(nil, nil, 0)
        ModuleTransport.set(hello, ModuleWire.messageKey, on: message)
        ModuleTransport.set(handshake.share, ModuleTransport.share, on: message)
        xpc_connection_send_message_with_reply(channel.connection, message, queue) { [self] reply in
            guard Self.decode(reply) == .hello(version: ModuleWire.version),
                  let share = ModuleTransport.data(reply, ModuleTransport.share, limit: 32),
                  let cipher = try? handshake.establish(peer: share, initiator: true),
                  channel.install(cipher) else {
                disconnect(only: channel, then: .idle)
                return
            }
            finishGreeting(channel)
        }
    }

    private func finishGreeting(_ channel: Channel) {
        let greeted = state.withLock { state -> (rejected: [PendingRequest], again: Bool)? in
            guard case .greeting(channel, let waiting) = state.phase else { return nil }
            let again = state.wasReady
            state = State(phase: .ready(channel), wasReady: true)
            return (waiting.filter { !transmit($0, on: channel) }, again)
        }
        guard let greeted else { return }
        if greeted.again { onReconnect() }
        greeted.rejected.forEach { $0.reject() }
    }

    private func disconnect(only channel: Channel? = nil, then next: Phase) {
        let left = state.withLock { state -> Phase? in
            if let channel, state.phase.channel != channel { return nil }
            defer { state.phase = next }
            return state.phase
        }
        left?.channel?.cancel()
        if case .ready = left, case .idle = next { onDisconnect() }
        left?.waiting.forEach { $0.fail() }
    }

    private func transmit(_ pending: PendingRequest, on channel: Channel) -> Bool {
        channel.submit(pending.request) { sequence, grant in
            let dictionary = xpc_dictionary_create(nil, nil, 0)
            ModuleTransport.set(pending.message, ModuleWire.messageKey, on: dictionary)
            xpc_dictionary_set_uint64(dictionary, ModuleTransport.sequence, sequence)
            if let grant { ModuleTransport.setGeneration(grant.generation, on: dictionary) }
            xpc_connection_send_message_with_reply(channel.connection, dictionary, queue) { reply in
                let decoded = Self.decode(reply) ?? .failure(errno: EIO)
                do {
                    let answer = try channel.answer(decoded, reply: reply, pending: pending,
                                                    sequence: sequence, grant: grant)
                    pending.completion(answer)
                } catch {
                    pending.fail()
                }
            }
        }
    }

    private static func decode(_ reply: xpc_object_t) -> ModuleReply? {
        guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY,
              let message = ModuleTransport.data(reply, ModuleWire.messageKey) else { return nil }
        return try? ModuleWire.decode(ModuleReply.self, from: message)
    }

    private func receive(_ event: xpc_object_t, on channel: Channel) {
        guard xpc_get_type(event) == XPC_TYPE_DICTIONARY else {
            disconnect(only: channel, then: .idle)
            return
        }
        let isReady = state.withLock { state in
            if case .ready(channel) = state.phase { true } else { false }
        }
        guard isReady else { return }
        guard let message = ModuleTransport.data(event, ModuleWire.messageKey),
              let decoded = try? ModuleWire.decode(ModuleEvent.self, from: message)
        else { return disconnect(only: channel, then: .idle) }
        switch decoded {
        case .grantsEnded(let fileIDs, let generations):
            guard fileIDs.count == generations.count else { return disconnect(only: channel, then: .idle) }
            channel.revoke(Set(generations))
        }
        onEvent(decoded)
    }
}

private final class Channel: Equatable, @unchecked Sendable {
    let connection: xpc_connection_t

    init(_ connection: xpc_connection_t) {
        self.connection = connection
    }

    deinit {
        cancel()
    }

    struct Grant: Equatable {
        let generation: UUID
        let sequence: UInt64
    }

    private struct State {
        var closed = false
        var cipher: ModuleCipher?
        var sequence: UInt64 = 0
        var grants: [String: Grant] = [:]
        var openings: [String: PendingOpens<UInt64>] = [:]
    }

    private let state = Mutex(State())

    func install(_ cipher: ModuleCipher) -> Bool {
        state.withLock {
            guard !$0.closed else { return false }
            $0.cipher = cipher
            return true
        }
    }

    func submit(_ request: ModuleRequest, send: (UInt64, Grant?) -> Void) -> Bool {
        state.withLock { state in
            guard state.cipher != nil, state.sequence < UInt64.max else { return false }
            var grant: Grant?
            switch request {
            case .read(let path, let offset, let length):
                guard offset >= 0, (0...ModuleWire.maxReadLength).contains(length),
                      let id = state.grants[path] else { return false }
                grant = id
            case .open(let path, _, _, _):
                state.openings[path, default: PendingOpens()].begin(state.sequence + 1)
            case .close(let path, _):
                state.openings[path] = nil
                state.grants[path] = nil
            default: break
            }
            state.sequence += 1
            send(state.sequence, grant)
            return true
        }
    }

    func answer(_ decoded: ModuleReply, reply: xpc_object_t, pending: PendingRequest,
                sequence: UInt64, grant: Grant?) throws -> ModuleAnswer {
        try state.withLock { state in
            guard let cipher = state.cipher else { throw ModuleWireError.malformed }
            if case .open(let path, _, _, _) = pending.request {
                let generation = decoded == .opened ? ModuleTransport.generation(of: reply) : nil
                let result = state.openings[path]?.finish(sequence, grant: generation)
                if state.openings[path]?.isEmpty == true { state.openings[path] = nil }
                switch result {
                case .cancelled, nil: return ModuleAnswer(reply: .failure(errno: ECANCELED))
                case .revoked: return ModuleAnswer(reply: .failure(errno: EACCES))
                case .accepted: break
                }
                if case .failure = decoded { return ModuleAnswer(reply: decoded) }
                guard let id = generation else { throw ModuleWireError.malformed }
                if state.grants[path]?.generation != id {
                    state.grants[path] = Grant(generation: id, sequence: sequence)
                }
                return ModuleAnswer(reply: decoded, generation: id)
            }
            if case .failure = decoded { return ModuleAnswer(reply: decoded) }
            switch (pending.request, decoded) {
            case (.read(let path, _, let length), .bytes(let count)):
                guard let grant, state.grants[path] == grant else {
                    return ModuleAnswer(reply: .failure(errno: EACCES))
                }
                guard count >= 0, count <= length,
                      let payload = ModuleTransport.data(reply, ModuleWire.bytesKey, limit: count + 28)
                else { throw ModuleWireError.malformed }
                let bytes = try cipher.open(payload, count: count, request: pending.message,
                                            sequence: sequence, generation: grant.generation)
                return ModuleAnswer(reply: decoded, bytes: bytes, generation: grant.generation)
            case (.read, _), (_, .bytes), (.open, _): throw ModuleWireError.malformed
            default: break
            }
            return ModuleAnswer(reply: decoded)
        }
    }

    func revoke(_ ids: Set<UUID>) {
        state.withLock { state in
            state.grants = state.grants.filter { !ids.contains($0.value.generation) }
            for path in state.openings.keys { state.openings[path]?.revoke(ids) }
        }
    }

    func cancel() {
        state.withLock {
            $0.cipher?.close()
            $0 = State(closed: true)
        }
        xpc_connection_cancel(connection)
    }

    static func == (left: Channel, right: Channel) -> Bool {
        left === right
    }
}

/// FSKit's reply handlers are not `Sendable`, but FSKit allows a call to them from any thread, once.
private final class PendingRequest: @unchecked Sendable {
    let request: ModuleRequest
    let message: Data
    let completion: (ModuleAnswer) -> Void

    init(request: ModuleRequest, message: Data, completion: @escaping (ModuleAnswer) -> Void) {
        self.request = request
        self.message = message
        self.completion = completion
    }

    func reject() {
        if case .read = request { completion(ModuleAnswer(reply: .failure(errno: EACCES))) }
        else { fail() }
    }

    func fail() {
        completion(ModuleAnswer(reply: .failure(errno: EIO)))
    }
}
