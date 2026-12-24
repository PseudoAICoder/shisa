import Dispatch
import Foundation
import os
import ShisaFSProtocol
import Synchronization
import XPC

/// The module's connection to `shisad` (install spec 6.2, 8). The connection carries the daemon's code
/// requirement, and the first message is a `hello` with no content: no request goes out until a reply to it passed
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
        case transmit(Channel)
    }

    private static let log = Logger(subsystem: ControlIdentity.fileSystem, category: "fs")

    private let target: XPCControlClient.Target
    private let peerCheck: PeerCheck
    private let queue = DispatchQueue(label: "\(ControlIdentity.fileSystem).daemon", attributes: .concurrent)
    private let state = Mutex(State())
    private let onEvent: @Sendable (ModuleEvent) -> Void
    private let onReconnect: @Sendable () -> Void

    /// `onReconnect` runs each time the daemon answers a new `hello` after the first one: events of the time between are lost.
    public convenience init(onEvent: @escaping @Sendable (ModuleEvent) -> Void, onReconnect: @escaping @Sendable () -> Void) {
        self.init(to: .machService(ControlIdentity.machService), peerCheck: .requirement(ControlIdentity.daemonRequirement),
                  onEvent: onEvent, onReconnect: onReconnect)
    }

    init(to target: XPCControlClient.Target, peerCheck: PeerCheck, onEvent: @escaping @Sendable (ModuleEvent) -> Void,
         onReconnect: @escaping @Sendable () -> Void) {
        self.target = target
        self.peerCheck = peerCheck
        self.onEvent = onEvent
        self.onReconnect = onReconnect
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
        let pending = PendingRequest(message: message, completion: completion)
        switch state.withLock({ place(pending, in: &$0.phase) }) {
        case .refuse: pending.fail()
        case .wait: break
        case .greet(let channel): greet(channel)
        case .transmit(let channel): transmit(pending, on: channel)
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
            return .transmit(channel)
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
        transmit(PendingRequest(message: hello) { [self] answer in
            if answer.reply == .hello(version: ModuleWire.version) {
                finishGreeting(channel)
            } else {
                Self.log.error("the daemon did not answer the hello with a valid reply; no request was sent")
                disconnect(only: channel, then: .idle)
            }
        }, on: channel)
    }

    private func finishGreeting(_ channel: Channel) {
        let greeted = state.withLock { state -> (waiting: [PendingRequest], again: Bool)? in
            guard case .greeting(channel, let waiting) = state.phase else { return nil }
            let again = state.wasReady
            state = State(phase: .ready(channel), wasReady: true)
            return (waiting, again)
        }
        guard let greeted else { return }
        if greeted.again { onReconnect() }
        for pending in greeted.waiting { transmit(pending, on: channel) }
    }

    private func disconnect(only channel: Channel? = nil, then next: Phase) {
        let left = state.withLock { state -> Phase? in
            if let channel, state.phase.channel != channel { return nil }
            defer { state.phase = next }
            return state.phase
        }
        left?.channel?.cancel()
        left?.waiting.forEach { $0.fail() }
    }

    private func transmit(_ pending: PendingRequest, on channel: Channel) {
        let dictionary = xpc_dictionary_create(nil, nil, 0)
        pending.message.withUnsafeBytes { xpc_dictionary_set_data(dictionary, ModuleWire.messageKey, $0.baseAddress!, $0.count) }
        xpc_connection_send_message_with_reply(channel.connection, dictionary, queue) { reply in
            pending.completion(Self.answer(from: reply))
        }
    }

    private static func answer(from reply: xpc_object_t) -> ModuleAnswer {
        guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY else {
            if reply === XPC_ERROR_PEER_CODE_SIGNING_REQUIREMENT {
                log.error("the service \(ControlIdentity.machService, privacy: .public) does not meet the daemon requirement")
            }
            return ModuleAnswer(reply: .failure(errno: EIO))
        }
        guard let message = data(reply, ModuleWire.messageKey), let answer = try? ModuleWire.decode(ModuleReply.self, from: message)
        else { return ModuleAnswer(reply: .failure(errno: EIO)) }
        return ModuleAnswer(reply: answer, bytes: data(reply, ModuleWire.bytesKey))
    }

    private static func data(_ message: xpc_object_t, _ key: String) -> Data? {
        var length = 0
        return xpc_dictionary_get_data(message, key, &length).map { Data(bytes: $0, count: length) }
    }

    private func receive(_ event: xpc_object_t, on channel: Channel) {
        guard xpc_get_type(event) == XPC_TYPE_DICTIONARY else {
            disconnect(only: channel, then: .idle)
            return
        }
        let isReady = state.withLock { state in
            if case .ready(channel) = state.phase { true } else { false }
        }
        guard isReady, let message = Self.data(event, ModuleWire.messageKey),
              let decoded = try? ModuleWire.decode(ModuleEvent.self, from: message)
        else { return }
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

    func cancel() {
        xpc_connection_cancel(connection)
    }

    static func == (left: Channel, right: Channel) -> Bool {
        left === right
    }
}

/// FSKit's reply handlers are not `Sendable`, but FSKit allows a call to them from any thread, once.
private final class PendingRequest: @unchecked Sendable {
    let message: Data
    let completion: (ModuleAnswer) -> Void

    init(message: Data, completion: @escaping (ModuleAnswer) -> Void) {
        self.message = message
        self.completion = completion
    }

    func fail() {
        completion(ModuleAnswer(reply: .failure(errno: EIO)))
    }
}
