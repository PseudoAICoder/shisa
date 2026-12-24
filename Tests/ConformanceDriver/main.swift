#if DEBUG
import CryptoKit
import Darwin
import Foundation
import ShisaClient
import ShisaControl
import ShisaCore
import Synchronization

struct FixedClock: TimeSource {
    let time: Date
    func now() -> Date { time }
}

struct NoApproval: Unlocker {
    func unlock(_ request: ApprovalRequest) async -> UnlockOutcome { .refused(.cancelled) }
}

func nextLine() -> Data? {
    var buffer: UnsafeMutablePointer<CChar>?
    var capacity = 0
    defer { free(buffer) }
    let length = getline(&buffer, &capacity, Darwin.stdin)
    guard length > 0, let buffer, buffer[length - 1] == 10 else { return nil }
    return Data(bytes: buffer, count: length - 1)
}

func output(_ value: some Encodable) throws {
    var data = try ControlCoding.encode(value)
    data.append(10)
    try FileHandle.standardOutput.write(contentsOf: data)
}

final class PipePeer: ControlPeer {
    let role: CallerRole
    let events: EventHub
    let live: Bool
    let receive = Mutex<(@Sendable (ControlRequest) -> ControlResponse)?>(nil)

    init(role: CallerRole, events: EventHub, live: Bool) {
        self.role = role
        self.events = events
        self.live = live
    }

    @discardableResult
    func send(_ response: ControlResponse) -> Bool {
        do {
            try output(response)
            return true
        } catch {
            return false
        }
    }

    func openStream(_ response: ControlResponse, receive: @escaping @Sendable (ControlRequest) -> ControlResponse) -> Bool {
        self.receive.withLock { $0 = receive }
        return send(response)
    }

    func closeStream() { exit(0) }

    func waitForClosure(timeout: TimeInterval) -> Bool {
        events.flush()
        guard let respond = receive.withLock({ $0 }) else { return true }
        if live {
            events.report(.fileSystemOn())
            events.flush()
        }
        readRequests(subscribed: true) { send(respond($0)) }
        return true
    }

    func readRequests(subscribed: Bool, dispatch: (ControlRequest) -> Void) {
        while let data = nextLine() {
            switch ControlAdmission.evaluate(data, role: role, subscribed: subscribed) {
            case .allowed(let request):
                dispatch(request)
                if receive.withLock({ $0 != nil }) && !subscribed { return }
            case .denied(let operation):
                guard send(ControlAdmission.denial(operation, role: role)) else { return }
            case .invalid:
                send(ControlAdmission.usage)
                return
            case .oversized: return
            }
        }
    }

    func run(_ handler: DaemonHandler) throws {
        guard let data = nextLine(), data.count <= ControlCoding.maxMessageBytes else { return }
        guard let hello = try? ControlCoding.decode(ControlHello.self, from: data) else {
            send(ControlAdmission.usage)
            return
        }
        let reply = hello.reply(supported: role.rules.versions)
        try output(reply)
        guard reply.accepts(hello) else { return }
        readRequests(subscribed: false) { handler.handle($0, peer: self) }
    }
}

func emptyVault(_ paths: VaultPaths) throws -> ControlHandler {
    let recipients = try RecipientPublicKeys(device: SoftwareDeviceKey().publicKeys, recovery: RecoveryKey.generate().publicKeys)
    let database = try VaultDatabase.create(at: paths.databaseFile, integrityKey: SymmetricKey(size: .bits256), recipients: recipients, epoch: 1)
    let audit = AuditLog(url: paths.auditLog)
    let grants = GrantTable()
    let gate = Gate(grants: grants, unlocker: NoApproval(), audit: audit, ownerUID: getuid(), settings: GateSettings(config: Config())) {
        try database.document(fileID: $0)
    }
    let volume = VaultVolume(paths: paths, catalog: VaultCatalog(), grants: grants, gate: gate)
    return ControlHandler(paths: paths, store: VaultStore(paths: paths, database: database), volume: volume, grants: grants,
                          gate: gate, unlocker: NoApproval(), audit: audit, config: Config(), mounted: { false },
                          fileSystemOff: { true }, reload: {})
}

func run(_ args: [String]) throws {
    guard args.count >= 2 else { exit(64) }
    let paths = VaultPaths(home: URL(filePath: args[0], directoryHint: .isDirectory), flavor: .debug)
    let integrity = RuntimeCheck(id: .integrity, outcome: .doNotMount, detail: "Private test evidence")
    let closed = UnavailableHandler(.closed(integrity))
    let events: EventHub
    let role: CallerRole
    let fixture = args[1]
    switch fixture {
    case "integrity":
        events = EventHub()
        events.report(.checkFailed(integrity))
        role = .cli
    case "off":
        events = EventHub()
        role = .app
    case "window":
        events = EventHub(reserve: { _ in 41..<4097 })
        events.report(.fileSystemOff())
        events.report(.fileSystemOff())
        role = .cli
    case "events":
        guard args.count == 5, let caller = CallerRole(name: args[2]), caller != .fileSystem,
              let count = Int(args[3]), count >= 0, let time = ISO8601DateFormatter().date(from: args[4]) else { exit(64) }
        let ids = try EventIDStore(paths: paths)
        events = EventHub(clock: FixedClock(time: time), reserve: ids.reserve)
        for _ in 0..<count { events.report(.fileSystemOff()) }
        role = caller
    case "cli":
        guard args.dropFirst(2).elementsEqual(["doctor", "--json"]) else { exit(64) }
        let status = StatusReport(closed: closed.vault)
        let report = DoctorReport(results: status.checks)
        try output(DoctorOutput(report: report))
        exit(report.failures > 0 ? 1 : 0)
    default: exit(64)
    }
    let handler = DaemonHandler(events: events, closed)
    if fixture == "off" {
        let home = paths.home.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        handler.replace(try emptyVault(VaultPaths(home: home, flavor: .debug)))
    }
    let peer = PipePeer(role: role, events: events, live: fixture == "events" || fixture == "window")
    try peer.run(handler)
}

try run(Array(CommandLine.arguments.dropFirst()))
#else
import Darwin
exit(64)
#endif
