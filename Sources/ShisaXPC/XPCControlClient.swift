import Dispatch
import Foundation
import ShisaCore
import XPC

public enum XPCControlClientError: Error, Equatable, CustomStringConvertible {
    /// The hello failed: no service, a service that does not meet the daemon requirement, or a wrong reply.
    case notGenuine(String)
    /// The genuine daemon does not support the protocol version of this program.
    case unsupportedVersion(supported: ClosedRange<Int>)
    case closed
    case timedOut
    case tooLarge(Int)
    case unreadable(String)

    public var isUnsupportedVersion: Bool {
        if case .unsupportedVersion = self { true } else { false }
    }

    public var description: String {
        switch self {
        case .notGenuine(let reason): "daemon not running or not genuine (\(reason))"
        case .unsupportedVersion(let supported): ProtocolVersionText.unsupported(controlProtocolVersion, supported: supported)
        case .closed: "the daemon closed the connection"
        case .timedOut: "the daemon did not answer in time"
        case .tooLarge(let count): "the message has \(count) bytes; the limit is \(ControlCoding.maxMessageBytes)"
        case .unreadable(let reason): "unreadable reply from the daemon: \(reason)"
        }
    }
}

/// A client of the control channel (install spec 8). It sets the daemon requirement on the connection and sends
/// a request only after the reply to `hello`, which carries the version and public key, arrived and passed that requirement, because a fake
/// service with the daemon's name still receives every message that is sent to it. A program that leaves more than 1000
/// messages unread loses the connection: it can still read those, and then gets `XPCControlClientError.closed`.
public final class XPCControlClient: @unchecked Sendable {
    public enum Target: @unchecked Sendable {
        case machService(String)
        #if DEBUG
        case endpoint(xpc_endpoint_t, name: String)
        #endif

        var name: String {
            switch self {
            case .machService(let name): name
            #if DEBUG
            case .endpoint(_, let name): name
            #endif
            }
        }

        func makeConnection(queue: dispatch_queue_t?) -> xpc_connection_t {
            switch self {
            case .machService(let name):
                return xpc_connection_create_mach_service(name, queue, 0)
            #if DEBUG
            case .endpoint(let endpoint, _):
                let connection = xpc_connection_create_from_endpoint(endpoint)
                xpc_connection_set_target_queue(connection, queue)
                return connection
            #endif
            }
        }
    }

    public static let helloTimeout: TimeInterval = 10

    private let connection: xpc_connection_t
    private let inbox = Inbox()

    private init(connection: xpc_connection_t) {
        self.connection = connection
    }

    deinit {
        inbox.close()
        xpc_connection_cancel(connection)
    }

    public static func connect(_ endpoint: ControlEndpoint, helloTimeout: TimeInterval = helloTimeout) throws -> XPCControlClient {
        let handshake = ControlHandshake()
        let hello = ControlWire.hello(share: handshake.share)
        #if DEBUG
        if endpoint.peerCheck == .off, let role = ProcessInfo.processInfo.environment[ControlEndpoint.testRoleVariable], !role.isEmpty {
            xpc_dictionary_set_string(hello, ControlWire.testRoleKey, role)
        }
        #endif
        return try connect(to: .machService(endpoint.serviceName), peerCheck: endpoint.peerCheck, hello: hello, handshake: handshake, helloTimeout: helloTimeout)
    }

    #if DEBUG
    public static func connect(to target: Target, peerCheck: PeerCheck, testRole: CallerRole = .cli,
                               helloTimeout: TimeInterval = helloTimeout) throws -> XPCControlClient {
        let handshake = ControlHandshake()
        let hello = ControlWire.hello(share: handshake.share)
        if testRole != .cli { xpc_dictionary_set_string(hello, ControlWire.testRoleKey, testRole.description) }
        return try connect(to: target, peerCheck: peerCheck, hello: hello, handshake: handshake, helloTimeout: helloTimeout)
    }
    #endif

    private static func connect(to target: Target, peerCheck: PeerCheck, hello: xpc_object_t,
                                handshake: ControlHandshake, helloTimeout: TimeInterval) throws -> XPCControlClient {
        let connection = target.makeConnection(queue: nil)
        guard peerCheck.apply(to: connection) else {
            XPCText.refuse(connection)
            throw XPCControlClientError.notGenuine("cannot set the daemon requirement")
        }
        let client = XPCControlClient(connection: connection)
        let inbox = client.inbox
        xpc_connection_set_event_handler(connection) { [weak client] event in
            if !inbox.accept(event) { client?.close() }
        }
        xpc_connection_activate(connection)
        xpc_connection_send_message(connection, hello)
        do {
            let reply = try inbox.hello(timeout: helloTimeout)
            guard let supported = ControlWire.versions(inHelloReply: reply, service: target.name) else {
                throw XPCControlClientError.notGenuine("the reply to hello is not the daemon's")
            }
            guard supported.contains(controlProtocolVersion) else {
                throw XPCControlClientError.unsupportedVersion(supported: supported)
            }
            guard let share = ControlWire.share(in: reply),
                  let transport = try? handshake.establish(peer: share, service: target.name, version: controlProtocolVersion,
                                                           supported: supported, initiator: true)
            else { throw XPCControlClientError.notGenuine("cannot establish the encrypted connection") }
            try inbox.install(transport)
            return client
        } catch {
            client.close()
            throw error
        }
    }

    public func send(_ request: ControlRequest) throws {
        var data: Data
        do {
            data = try ControlCoding.encode(request)
        } catch ControlCodingError.tooLarge(let count) {
            throw XPCControlClientError.tooLarge(count)
        }
        defer { data.zeroAndClear() }
        do {
            let message = try inbox.begin(request.operation, data: data)
            xpc_connection_send_message(connection, message)
        } catch XPCControlClientError.closed {
            close()
            throw XPCControlClientError.closed
        }
    }

    /// The next response. Waits without limit when `timeout` is nil.
    public func receive(timeout: TimeInterval? = nil) throws -> ControlResponse {
        try inbox.next(timeout: timeout)
    }

    /// Opens the event stream on this connection, which then carries nothing else. With `after`, the first events are those
    /// with a larger id that the daemon still has.
    public func subscribe(after: Int? = nil, timeout: TimeInterval? = nil) throws -> EventSubscription {
        switch try call(.subscribe(after: after), timeout: timeout) {
        case .subscribed: return EventSubscription(client: self)
        case .error(let code, let message, let check): throw EventSubscriptionError(code: code, message: message, check: check)
        default: throw XPCControlClientError.unreadable("unexpected reply to subscribe")
        }
    }

    fileprivate func nextEvent(timeout: TimeInterval?) throws -> Event {
        try inbox.nextEvent(timeout: timeout)
    }

    public func call(_ request: ControlRequest, timeout: TimeInterval? = nil) throws -> ControlResponse {
        try send(request)
        return try receive(timeout: timeout)
    }

    public func close() {
        inbox.close()
        xpc_connection_cancel(connection)
    }
}

/// The daemon refused to open the event stream.
public struct EventSubscriptionError: Error, Equatable, CustomStringConvertible {
    public let code: ControlErrorCode
    public let message: String
    public let check: CheckReference?

    public var description: String { message }
}

/// An open event stream. `next` is for one thread; `shown` and `close` may be called from any thread.
public final class EventSubscription: Sendable {
    private let client: XPCControlClient
    private let reporting = NSLock()

    fileprivate init(client: XPCControlClient) {
        self.client = client
    }

    /// Waits without a time limit when `timeout` is nil. Resume with the last handled ID after a disconnect.
    public func next(timeout: TimeInterval? = nil) throws -> Event {
        try client.nextEvent(timeout: timeout)
    }

    /// Reports whether the user can see an attention event. Only the app can send this request.
    public func shown(_ id: Int, visible: Bool = true, timeout: TimeInterval = AppPresenter.answerTimeout) throws {
        try reporting.withLock {
            switch try client.call(.shown(id: id, visible: visible), timeout: timeout) {
            case .ok: break
            case .error(let code, let message, let check):
                throw EventSubscriptionError(code: code, message: message, check: check)
            default: throw XPCControlClientError.unreadable("unexpected reply to shown")
            }
        }
    }

    public func close() {
        client.close()
    }
}

final class Inbox: @unchecked Sendable {
    static let capacity = XPCControlListener.maxUnreadMessages

    private enum Phase {
        case greeting, ready, stream, lease, ended
    }

    private let condition = NSCondition()
    private var phase = Phase.greeting
    private var greeting: xpc_object_t?
    private var transport: ControlTransport?
    private var pending: ControlOperation?
    private var replies: [ControlResponse] = []
    private var events: [Event] = []
    private var lastEventID = 0
    private var failure: XPCControlClientError?

    func hello(timeout: TimeInterval) throws -> xpc_object_t {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while greeting == nil && failure == nil {
            if !condition.wait(until: deadline) { break }
        }
        guard let greeting else {
            throw failure ?? XPCControlClientError.notGenuine("no reply to hello")
        }
        self.greeting = nil
        return greeting
    }

    func install(_ transport: ControlTransport) throws {
        condition.lock()
        defer { condition.unlock() }
        if let failure { throw failure }
        self.transport = transport
    }

    func close() {
        condition.lock()
        defer { condition.unlock() }
        transport?.close()
        transport = nil
        if failure == nil { failure = .closed }
        condition.broadcast()
    }

    func begin(_ operation: ControlOperation, data: Data) throws -> xpc_object_t {
        condition.lock()
        defer { condition.unlock() }
        if let failure { throw failure }
        guard pending == nil, replies.isEmpty, phase == .ready || (phase == .stream && operation == .shown) else {
            throw XPCControlClientError.unreadable("unexpected request for this connection")
        }
        guard let message = try? transport?.seal(data) else {
            transport?.close()
            failure = .closed
            condition.broadcast()
            throw XPCControlClientError.closed
        }
        pending = operation
        return message
    }

    func accept(_ message: xpc_object_t) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard failure == nil else { return true }
        defer {
            if failure != nil { transport?.close() }
            condition.broadcast()
        }
        guard xpc_get_type(message) == XPC_TYPE_DICTIONARY else {
            failure = phase == .greeting ? .notGenuine(XPCText.describe(message)) : .closed
            return true
        }
        if phase == .greeting {
            greeting = message
            phase = .ready
            return true
        }
        guard let response = try? transport?.open(message, limit: ControlCoding.maxMessageBytes, decode: ControlWire.response),
              record(response) else {
            failure = .unreadable("invalid response for this connection")
            return false
        }
        return failure == nil
    }

    private func record(_ response: ControlResponse) -> Bool {
        if case .event(let event) = response {
            guard phase == .stream, event.id > lastEventID else { return false }
            guard events.count < Self.capacity else {
                failure = .closed
                return true
            }
            lastEventID = event.id
            events.append(event)
            return true
        }
        if case .leaseEnded = response {
            guard phase == .lease else { return false }
            phase = .ended
        } else {
            guard let pending, response.answers(pending) else { return false }
            if case .subscribed = response { phase = .stream }
            if case .granted = response, pending == .lease { phase = .lease }
            self.pending = nil
        }
        replies.append(response)
        return true
    }

    func next(timeout: TimeInterval?) throws -> ControlResponse {
        try wait(timeout: timeout) { replies.isEmpty ? nil : replies.removeFirst() }
    }

    func nextEvent(timeout: TimeInterval?) throws -> Event {
        try wait(timeout: timeout) { events.isEmpty ? nil : events.removeFirst() }
    }

    private func wait<T>(timeout: TimeInterval?, take: () -> T?) throws -> T {
        let deadline = timeout.map { Date().addingTimeInterval($0) }
        condition.lock()
        defer { condition.unlock() }
        while true {
            if let value = take() { return value }
            if let failure { throw failure }
            if let deadline {
                if !condition.wait(until: deadline) { throw XPCControlClientError.timedOut }
            } else {
                condition.wait()
            }
        }
    }
}
