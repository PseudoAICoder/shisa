import Dispatch
import Foundation
import ShisaCore
import Synchronization
import XPC

public enum ControlListenerEvent: Sendable, Equatable, CustomStringConvertible {
    case listenerFailed(String)
    case refusedPeer
    case requirementNotSet
    /// A program of ours sent a request that its role does not allow.
    case refusedRequest(CallerRole, ControlOperation)
    /// A later message of a connection came from a program without the role of the connection.
    case roleChanged(CallerRole)
    /// A subscriber did not read its messages.
    case stuckSubscriber(CallerRole)

    public var description: String {
        switch self {
        case .listenerFailed(let reason): "the control listener failed: \(reason)"
        case .refusedPeer: "refused a peer that does not meet the client code requirement"
        case .requirementNotSet: "could not set the peer requirement; connection refused"
        case .refusedRequest(let role, let operation): "refused \(operation.rawValue) from the role \(role)"
        case .roleChanged(let role): "closed a connection of the role \(role): a message came from another program"
        case .stuckSubscriber(let role): "closed a connection of the role \(role): it does not read its messages"
        }
    }
}

/// A second protocol that the control listener carries, such as the file system module's. A connection whose first
/// message the side channel claims belongs to it from then on: it gets no `hello`, no idle timeout and no control
/// requests.
public protocol ControlSideChannel: Sendable {
    func claims(_ message: xpc_object_t) -> Bool
    func receive(_ message: xpc_object_t, on connection: xpc_connection_t)
    func closed(_ connection: xpc_connection_t)
}

/// The daemon's side of the control channel (install spec 8): a Mach service listener that admits only the callers
/// of its `CallerAdmission`. A service for other callers is one more listener with its own
/// name and admission. Each connection must start with `hello`, which gives it its role. Requests run on their own threads, so a
/// slow client or a prompt never blocks the listener or a file system call.
public final class XPCControlListener: @unchecked Sendable {
    /// How many connections may wait for their `hello`, and for how long.
    static let maxUnidentified = 32
    static let maxUnreadMessages = 1000

    public enum Service: Sendable {
        case machService(String)
        #if DEBUG
        case anonymous(name: String)
        #endif

        var name: String {
            switch self {
            case .machService(let name): name
            #if DEBUG
            case .anonymous(let name): name
            #endif
            }
        }
    }

    struct State {
        var listener: xpc_connection_t?
        var sessions: [ObjectIdentifier: ControlSession] = [:]
        var roles: [ObjectIdentifier: CallerRole] = [:]
        var stopped = false
    }

    private let service: Service
    let admission: CallerAdmission
    let rules: @Sendable (CallerRole) -> RoleRules
    private let handler: Mutex<any ControlRequestHandling>
    private let sideChannel = Mutex<(any ControlSideChannel)?>(nil)
    private let report: @Sendable (ControlListenerEvent) -> Void
    private let lock = NSLock()
    private var stateValue = State()
    private let queue = DispatchQueue(label: "shisa.control.listener")

    public init(
        service: Service, admission: CallerAdmission, handler: any ControlRequestHandling,
        rules: @escaping @Sendable (CallerRole) -> RoleRules = { $0.rules },
        report: @escaping @Sendable (ControlListenerEvent) -> Void = { _ in }
    ) {
        self.service = service
        self.admission = admission
        self.rules = rules
        self.handler = Mutex(handler)
        self.report = report
    }

    public func start() {
        let listener: xpc_connection_t
        switch service {
        case .machService(let name):
            listener = xpc_connection_create_mach_service(name, queue, UInt64(XPC_CONNECTION_MACH_SERVICE_LISTENER))
        #if DEBUG
        case .anonymous:
            listener = xpc_connection_create(nil, queue)
        #endif
        }
        withState { $0.listener = listener }
        xpc_connection_set_event_handler(listener) { [weak self] event in
            self?.accept(event)
        }
        xpc_connection_activate(listener)
    }

    /// Changes who answers new requests. A request that already runs keeps its handler.
    public func replaceHandler(_ newHandler: any ControlRequestHandling) {
        handler.withLock { $0 = newHandler }
    }

    /// Changes who answers messages of the second protocol, and closes the connections of the side channel before, so that
    /// its clients connect again and reach the new one.
    public func replaceSideChannel(_ newChannel: (any ControlSideChannel)?) {
        sideChannel.withLock { $0 = newChannel }
        withState { Array($0.sessions.values) }.forEach { $0.leaveSideChannel() }
    }

    #if DEBUG
    /// An endpoint for in-process clients of an anonymous listener.
    public var endpoint: xpc_endpoint_t? {
        withState { state in state.listener.map { xpc_endpoint_create($0) } }
    }
    #endif

    public func stop() {
        let (listener, sessions) = withState { state -> (xpc_connection_t?, [ControlSession]) in
            state.stopped = true
            return (state.listener, Array(state.sessions.values))
        }
        if let listener { xpc_connection_cancel(listener) }
        sessions.forEach { $0.cancel() }
    }

    public var connectionCount: Int {
        withState { $0.sessions.count }
    }

    private func withState<T>(_ body: (inout State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&stateValue)
    }

    var currentHandler: any ControlRequestHandling {
        handler.withLock { $0 }
    }

    var serviceName: String { service.name }

    var currentSideChannel: (any ControlSideChannel)? {
        sideChannel.withLock { $0 }
    }

    func note(_ event: ControlListenerEvent) {
        report(event)
    }

    enum Place {
        case free
        /// The last connection of a role: it takes only `lock`, so a lock works while every other connection is busy.
        case onlyLock
        case none
    }

    /// Counts `session` under `role` and says whether the role has a place for it.
    func give(_ role: CallerRole, to session: ControlSession) -> Place {
        let limit = rules(role).limits.maxConnections
        return withState { state in
            let others = state.roles.count { $0.value == role }
            guard others < limit || (others == limit && role != .fileSystem) else { return .none }
            state.roles[ObjectIdentifier(session)] = role
            return others == limit ? .onlyLock : .free
        }
    }

    func remove(_ session: ControlSession) {
        withState { state in
            state.sessions[ObjectIdentifier(session)] = nil
            state.roles[ObjectIdentifier(session)] = nil
        }
    }

    private func accept(_ event: xpc_object_t) {
        guard xpc_get_type(event) == XPC_TYPE_CONNECTION else {
            let stopped = withState { $0.stopped }
            if !stopped { report(.listenerFailed("\(service.name): \(XPCText.describe(event))")) }
            return
        }
        let peer = event
        let admitted = withState { state -> ControlSession? in
            guard !state.stopped, state.sessions.count - state.roles.count < Self.maxUnidentified else { return nil }
            let session = ControlSession(connection: peer, listener: self)
            state.sessions[ObjectIdentifier(session)] = session
            return session
        }
        guard let session = admitted else {
            XPCText.refuse(peer)
            return
        }
        guard admission.peerCheck.apply(to: peer) else {
            remove(session)
            XPCText.refuse(peer)
            report(.requirementNotSet)
            return
        }
        session.begin()
    }
}

/// One accepted connection. Its phase, role and timer change only on its own queue.
final class ControlSession: ControlPeer, @unchecked Sendable {
    enum Phase {
        case awaitingHello, ready, busy, lease, side, closed
        case stream(@Sendable (ControlRequest) -> ControlResponse)
    }

    private let connection: xpc_connection_t
    private weak var listener: XPCControlListener?
    private let serviceName: String
    private let queue = DispatchQueue(label: "shisa.control.session")
    private var transport: ControlTransport?
    private var phase = Phase.awaitingHello
    private var identity: (role: CallerRole, rules: RoleRules)?
    private var onlyLock = false
    private var longLivedRequest: UUID?
    private var side: (any ControlSideChannel)?
    private var timer: (any DispatchSourceTimer)?
    private var unread = 0
    private let knownRole = Mutex(CallerRole.cli)
    private let closed = NSCondition()
    private var isClosedValue = false

    init(connection: xpc_connection_t, listener: XPCControlListener) {
        self.connection = connection
        self.listener = listener
        serviceName = listener.serviceName
    }

    func begin() {
        xpc_connection_set_target_queue(connection, queue)
        xpc_connection_set_event_handler(connection) { [self] event in
            receive(event)
        }
        queue.async { [self] in armIdleTimer() }
        xpc_connection_activate(connection)
    }

    func cancel() {
        xpc_connection_cancel(connection)
    }

    func leaveSideChannel() {
        queue.async { [self] in
            if case .side = phase { cancel() }
        }
    }

    private var isClosed: Bool {
        closed.lock()
        defer { closed.unlock() }
        return isClosedValue
    }

    var role: CallerRole { knownRole.withLock { $0 } }

    @discardableResult
    func send(_ response: ControlResponse) -> Bool {
        queue.sync {
            switch phase {
            case .busy:
                longLivedRequest = nil
                phase = .ready
                armIdleTimer()
            case .stream, .lease: break
            default: return false
            }
            return write(response)
        }
    }

    @discardableResult
    private func write(_ response: ControlResponse) -> Bool {
        guard unread < XPCControlListener.maxUnreadMessages else {
            listener?.note(.stuckSubscriber(role))
            cancel()
            return false
        }
        guard let transport, var data = try? ControlCoding.encode(response) else {
            cancel()
            return false
        }
        defer { data.zeroAndClear() }
        let nativeCheck: RuntimeCheck?
        if (identity?.role == .app || identity?.role == .cli), case .status(let report) = response {
            nativeCheck = report.nativeCheck
        } else {
            nativeCheck = nil
        }
        do {
            try ControlWire.appendEvidence(nativeCheck, to: &data)
            xpc_connection_send_message(connection, try transport.seal(data))
        } catch {
            cancel()
            return false
        }
        if case .stream = phase {
            unread += 1
            xpc_connection_send_barrier(connection) { [self] in
                queue.async { [self] in unread -= 1 }
            }
        }
        return true
    }

    func openStream(_ response: ControlResponse, receive: @escaping @Sendable (ControlRequest) -> ControlResponse) -> Bool {
        queue.sync {
            guard case .busy = phase, write(response) else { return false }
            phase = .stream(receive)
            return true
        }
    }

    func closeStream() {
        xpc_connection_send_barrier(connection) { [self] in cancel() }
    }

    func waitForClosure(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        closed.lock()
        defer { closed.unlock() }
        while !isClosedValue {
            if !closed.wait(until: deadline) { break }
        }
        return isClosedValue
    }

    private func receive(_ event: xpc_object_t) {
        guard xpc_get_type(event) == XPC_TYPE_DICTIONARY else {
            if event === XPC_ERROR_PEER_CODE_SIGNING_REQUIREMENT { listener?.note(.refusedPeer) }
            finish()
            return
        }
        if let role = identity?.role ?? (side == nil ? nil : .fileSystem),
           listener?.admission.confirms(role, sent: event) != true {
            listener?.note(.roleChanged(role))
            cancel()
            return
        }
        switch phase {
        case .awaitingHello:
            if let channel = listener?.currentSideChannel, channel.claims(event) {
                open(channel, with: event)
            } else {
                hello(event)
            }
        case .side:
            side?.receive(event, on: connection)
        case .ready:
            request(event)
        case .stream(let receive):
            request(event, stream: receive)
        case .busy, .lease:
            refuse(ControlAdmission.usage)
        case .closed:
            break
        }
    }

    private func open(_ channel: any ControlSideChannel, with message: xpc_object_t) {
        guard let listener, listener.admission.role(ofFirst: message, onSideChannel: true) == .fileSystem,
              listener.give(.fileSystem, to: self) == .free
        else {
            cancel()
            return
        }
        side = channel
        phase = .side
        disarmIdleTimer()
        channel.receive(message, on: connection)
    }

    private func hello(_ message: xpc_object_t) {
        guard let hello = ControlWire.offer(in: message), let peer = ControlWire.share(in: message) else {
            cancel()
            return
        }
        guard let listener, let role = listener.admission.role(ofFirst: message, onSideChannel: false), role != .fileSystem else {
            cancel()
            return
        }
        let rules = listener.rules(role)
        let place = listener.give(role, to: self)
        guard place != .none else {
            phase = .closed
            cancel()
            return
        }
        knownRole.withLock { $0 = role }
        identity = (role, rules)
        onlyLock = place == .onlyLock
        let handshake = ControlHandshake()
        guard let transport = try? handshake.establish(peer: peer, service: serviceName, version: hello.v,
                                                       supported: rules.versions, initiator: false) else {
            cancel()
            return
        }
        self.transport = transport
        let reply = ControlWire.helloReply(service: serviceName, versions: rules.versions, share: handshake.share)
        xpc_connection_send_message(connection, reply)
        guard hello.reply(supported: rules.versions).accepts(hello) else {
            phase = .closed
            disarmIdleTimer()
            closeStream()
            return
        }
        phase = .ready
        armIdleTimer()
    }

    private func request(_ event: xpc_object_t, stream: ((ControlRequest) -> ControlResponse)? = nil) {
        guard let (role, rules) = identity, let listener else {
            cancel()
            return
        }
        let limit = min(rules.limits.maxMessageBytes, ControlCoding.maxMessageBytes)
        guard let transport, let decision = try? transport.open(event, limit: limit, decode: {
            ControlAdmission.evaluate($0, role: role, subscribed: stream != nil, rules: rules)
        }) else {
            phase = .closed
            cancel()
            return
        }
        let request: ControlRequest
        switch decision {
        case .oversized:
            cancel()
            return
        case .invalid:
            refuse(ControlAdmission.usage)
            return
        case .denied(let operation):
            listener.note(.refusedRequest(role, operation))
            write(ControlAdmission.denial(operation, role: role))
            if stream == nil { armIdleTimer() }
            return
        case .allowed(let allowed):
            request = allowed
        }
        if let stream {
            write(stream(request))
            return
        }
        if onlyLock && request != .lock {
            refuse(.error(code: .failure, message: "The daemon is busy. Only `shisa lock` is available."))
            return
        }
        let handler = listener.currentHandler
        let lifetime = request.operation == .lease || request.operation == .subscribe ? UUID() : nil
        longLivedRequest = lifetime
        phase = request.operation == .lease ? .lease : .busy
        disarmIdleTimer()
        Thread.detachNewThread { [self] in
            handler.handle(request, peer: self)
            if let lifetime {
                queue.async { [self] in
                    if longLivedRequest == lifetime && !isClosed { closeStream() }
                }
            }
        }
    }

    private func refuse(_ response: ControlResponse) {
        phase = .closed
        disarmIdleTimer()
        write(response)
        closeStream()
    }

    private func finish() {
        guard !isClosed else { return }
        closed.lock()
        isClosedValue = true
        closed.broadcast()
        closed.unlock()
        phase = .closed
        disarmIdleTimer()
        cancel()
        transport?.close()
        transport = nil
        side?.closed(connection)
        listener?.remove(self)
    }

    private func armIdleTimer() {
        disarmIdleTimer()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + (identity?.rules.limits ?? RoleLimits()).idleTimeout)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            switch phase {
            case .awaitingHello, .ready: cancel()
            case .busy, .lease, .side, .stream, .closed: break
            }
        }
        timer.resume()
        self.timer = timer
    }

    private func disarmIdleTimer() {
        timer?.cancel()
        timer = nil
    }
}

enum XPCText {
    static func describe(_ event: xpc_object_t) -> String {
        if event === XPC_ERROR_PEER_CODE_SIGNING_REQUIREMENT { return "the peer does not meet the code requirement" }
        if event === XPC_ERROR_CONNECTION_INVALID { return "connection invalid" }
        if event === XPC_ERROR_CONNECTION_INTERRUPTED { return "connection interrupted" }
        guard xpc_get_type(event) == XPC_TYPE_ERROR, let text = xpc_dictionary_get_string(event, XPC_ERROR_KEY_DESCRIPTION) else {
            return "unexpected event"
        }
        return String(cString: text)
    }

    static func refuse(_ connection: xpc_connection_t) {
        xpc_connection_set_event_handler(connection) { _ in }
        xpc_connection_activate(connection)
        xpc_connection_cancel(connection)
    }
}
