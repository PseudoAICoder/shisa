import Foundation
import ShisaCore
import Synchronization
import XPC
@testable import ShisaXPC

final class RecordingHandler: ControlRequestHandling {
    let requests = Mutex<[ControlRequest]>([])
    let reloadSeconds: TimeInterval
    let statusReport: StatusReport

    init(reloadSeconds: TimeInterval = 0, statusReport: StatusReport = StatusReport(mounted: true, gateMode: .hold, grants: [], problems: [])) {
        self.reloadSeconds = reloadSeconds
        self.statusReport = statusReport
    }

    var count: Int { requests.withLock { $0.count } }

    func handle(_ request: ControlRequest, peer: any ControlPeer) {
        requests.withLock { $0.append(request) }
        switch request {
        case .status:
            peer.send(.status(statusReport))
        case .list:
            peer.send(.list([], folders: [], groups: []))
        case .lease:
            peer.send(.granted([]))
            while !peer.waitForClosure(timeout: 0.05) {}
        case .reload:
            Thread.sleep(forTimeInterval: reloadSeconds)
            peer.send(.ok)
        case .lock, .shown, .groupDelete:
            peer.send(.ok)
        default:
            peer.send(.error(code: .failure, message: "Test handler received the request."))
        }
    }
}

/// Claims messages that carry `side`, records their text and answers with the same text.
final class RecordingSideChannel: ControlSideChannel, @unchecked Sendable {
    static let key = "side"
    private let lock = NSLock()
    private var texts: [String] = []
    private var closures = 0

    static func message(_ text: String) -> xpc_object_t {
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(message, key, text)
        return message
    }

    static func text(_ message: xpc_object_t) -> String {
        xpc_dictionary_get_string(message, key).map { String(cString: $0) } ?? "?"
    }

    var received: [String] { lock.withLock { texts } }
    var closedCount: Int { lock.withLock { closures } }

    func claims(_ message: xpc_object_t) -> Bool {
        xpc_dictionary_get_string(message, Self.key) != nil
    }

    func receive(_ message: xpc_object_t, on connection: xpc_connection_t) {
        let text = Self.text(message)
        lock.withLock { texts.append(text) }
        if text != "?" { xpc_connection_send_message(connection, Self.message(text)) }
    }

    func closed(_ connection: xpc_connection_t) {
        lock.withLock { closures += 1 }
    }
}

final class ListenerFixture {
    let name = "test.shisa.\(UUID().uuidString.prefix(8))"
    let handler: RecordingHandler
    let listener: XPCControlListener
    let reports = FakeService.Recorder()

    init(handler: RecordingHandler = RecordingHandler(), admission: CallerAdmission = .test, limits: RoleLimits? = nil,
         versions: ClosedRange<Int>? = nil) {
        self.handler = handler
        let reports = reports
        listener = XPCControlListener(service: .anonymous(name: name), admission: admission, handler: handler, rules: { role in
            var rules = role.rules
            if let limits { rules.limits = limits }
            if let versions { rules.versions = versions }
            return rules
        }, report: { event in
            reports.append(event.description)
        })
        listener.start()
    }

    deinit {
        listener.stop()
    }

    var endpoint: xpc_endpoint_t { listener.endpoint! }

    func connect(peerCheck: PeerCheck = .off, role: CallerRole = .cli, helloTimeout: TimeInterval = 5) throws -> XPCControlClient {
        try XPCControlClient.connect(to: .endpoint(endpoint, name: name), peerCheck: peerCheck, testRole: role, helloTimeout: helloTimeout)
    }

    func raw() -> RawConnection {
        RawConnection(xpc_connection_create_from_endpoint(endpoint))
    }
}

/// An XPC connection with no protocol logic, to send what a real client never would.
final class RawConnection: @unchecked Sendable {
    let connection: xpc_connection_t
    private let condition = NSCondition()
    private let handshake = ControlHandshake()
    private var version = controlProtocolVersion
    private var transport: ControlTransport?
    private var messages: [xpc_object_t] = []
    private var closed = false

    init(_ connection: xpc_connection_t) {
        self.connection = connection
        xpc_connection_set_event_handler(connection) { [self] event in
            condition.lock()
            if xpc_get_type(event) == XPC_TYPE_DICTIONARY {
                messages.append(event)
            } else {
                closed = true
            }
            condition.broadcast()
            condition.unlock()
        }
        xpc_connection_activate(connection)
    }

    deinit {
        xpc_connection_cancel(connection)
    }

    func send(_ message: xpc_object_t) {
        xpc_connection_send_message(connection, message)
    }

    func sendHello(version: Int = controlProtocolVersion, role: String? = nil) {
        self.version = version
        let hello = ControlWire.hello(version: version, share: handshake.share)
        if let role { xpc_dictionary_set_string(hello, ControlWire.testRoleKey, role) }
        send(hello)
    }

    func sendRequest(_ data: Data) {
        if let transport {
            send(try! transport.seal(data))
        } else {
            send(ControlWire.message(.request, data: data))
        }
    }

    func next(timeout: TimeInterval = 5) -> xpc_object_t? {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while messages.isEmpty && !closed {
            if !condition.wait(until: deadline) { break }
        }
        guard !messages.isEmpty else { return nil }
        let message = messages.removeFirst()
        if let service = xpc_dictionary_get_string(message, ControlWire.serviceKey).map({ String(cString: $0) }),
           let versions = ControlWire.versions(inHelloReply: message, service: service),
           let peer = ControlWire.share(in: message) {
            transport = try? handshake.establish(peer: peer, service: service, version: version, supported: versions, initiator: true)
        }
        return message
    }

    func response(timeout: TimeInterval = 5) -> ControlResponse? {
        guard let message = next(timeout: timeout), let transport else { return nil }
        return try? transport.open(message, limit: ControlCoding.maxMessageBytes) {
            try ControlCoding.decode(ControlResponse.self, from: ControlWire.splitResponse($0).json)
        }
    }

    func waitUntilClosed(timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while !closed {
            if !condition.wait(until: deadline) { break }
        }
        return closed
    }
}

/// A listener that does not speak the protocol: it records what it receives and answers hello with `reply`.
final class FakeService: @unchecked Sendable {
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []

        func append(_ item: String) {
            lock.lock()
            items.append(item)
            lock.unlock()
        }

        var all: [String] {
            lock.lock()
            defer { lock.unlock() }
            return items
        }
    }

    let name = "test.fake.\(UUID().uuidString.prefix(8))"
    private let listener: xpc_connection_t
    private let received = Recorder()

    convenience init(reply: @escaping @Sendable (String) -> xpc_object_t?) {
        self.init { name, _ in reply(name) }
    }

    init(reply: @escaping @Sendable (String, xpc_object_t) -> xpc_object_t?) {
        listener = xpc_connection_create(nil, nil)
        let name = name
        let received = received
        xpc_connection_set_event_handler(listener) { peer in
            guard xpc_get_type(peer) == XPC_TYPE_CONNECTION else { return }
            nonisolated(unsafe) let connection = peer
            xpc_connection_set_event_handler(connection) { message in
                guard xpc_get_type(message) == XPC_TYPE_DICTIONARY else { return }
                received.append(Self.describe(message))
                if let answer = reply(name, message) { xpc_connection_send_message(connection, answer) }
            }
            xpc_connection_activate(connection)
        }
        xpc_connection_activate(listener)
    }

    deinit {
        xpc_connection_cancel(listener)
    }

    var endpoint: xpc_endpoint_t { xpc_endpoint_create(listener) }
    var messages: [String] { received.all }

    private static func describe(_ message: xpc_object_t) -> String {
        var keys: [String] = []
        xpc_dictionary_apply(message) { key, _ in
            keys.append(String(cString: key))
            return true
        }
        return "\(ControlWire.kind(of: message)?.rawValue ?? "?"):\(keys.sorted().joined(separator: ","))"
    }
}

func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() >= deadline { return false }
        usleep(10_000)
    }
    return true
}
