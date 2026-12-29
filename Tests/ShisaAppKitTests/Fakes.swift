import Foundation
import ShisaCore
import Synchronization
@testable import ShisaAppKit
@testable import ShisaClient

/// A daemon that answers from a script, records each request and gives the events that a test puts in it.
final class FakeDaemon: ControlClient {
    struct State {
        var report = StatusReport.sample()
        var catalog = Catalog()
        var unreachable = false
        var listFails = false
        var requests: [ControlRequest] = []
        var events: [Event] = []
        var answers: [String] = []
        var rejectAnswers = false
        var reply: @Sendable (ControlRequest) -> ControlResponse = { _ in .ok }
        var last: ControlRequest?
    }

    private let state = Mutex(State())

    init(_ report: StatusReport = .sample(), catalog: Catalog = Catalog(), reply: @escaping @Sendable (ControlRequest) -> ControlResponse = { _ in .ok }) {
        state.withLock {
            $0.report = report
            $0.catalog = catalog
            $0.reply = reply
        }
    }

    func change(_ body: (inout State) -> Void) { state.withLock { body(&$0) } }
    var requests: [ControlRequest] { state.withLock(\.requests) }
    var answers: [String] { state.withLock(\.answers) }
    var changes: [ControlRequest] { requests.filter { ![.status, .list, .groupList].contains($0) } }

    func send(_ request: ControlRequest) {
        state.withLock {
            $0.requests.append(request)
            $0.last = request
        }
    }

    func receive(timeout: TimeInterval?) throws -> ControlResponse {
        let state = state.withLock { $0 }
        let response: ControlResponse = switch state.last {
        case .status?: .status(state.report)
        case .list? where state.listFails: .error(code: .failure, message: "no answer")
        case .list?: .list(state.catalog.items, folders: state.catalog.folders, groups: state.catalog.groups)
        case .groupList?: .groups(state.report.groups)
        case let request?: state.reply(request)
        case nil: .ok
        }
        if case .error(let code, let message, let check) = response { throw ClientError(code: code, message: message, check: check) }
        return response
    }

    /// Gives the buffered events after `after`, as the daemon does, and only new ones for nil. Then the stream ends.
    func subscribe(after: Int?) throws -> any EventStream {
        send(.subscribe(after: after))
        let events = state.withLock(\.events)
        let replay = after.map { after in
            after > (events.last?.id ?? 0) ? events : events.filter { $0.id > after }
        } ?? []
        return Stream(events: replay) { [self] answer in
            if state.withLock(\.rejectAnswers) { throw ClientError.failure("no reply") }
            change { $0.answers.append(answer) }
        }
    }

    func close() {}

    func client(home: URL = FileManager.default.temporaryDirectory.appending(path: "shisa-no-home")) -> VaultClient {
        VaultClient(paths: VaultPaths(home: home), connect: {
            if self.state.withLock(\.unreachable) { throw ClientError.daemonNotRunning }
            return self
        })
    }

    private final class Stream: EventStream {
        private let events: Mutex<[Event]>
        private let answered: @Sendable (String) throws -> Void

        init(events: [Event], answered: @escaping @Sendable (String) throws -> Void) {
            self.events = Mutex(events)
            self.answered = answered
        }

        func next() -> Event? { events.withLock { $0.isEmpty ? nil : $0.removeFirst() } }
        func shown(_ id: Int, visible: Bool) throws { try answered("\(id) \(visible)") }
        func close() { events.withLock { $0.removeAll() } }
    }
}

@MainActor
final class FakePlatform: AppPlatform {
    var daemonAgent = AgentState.enabled
    var appAgent = AgentState.enabled
    var registrations = 0
    var daemonRestarts = 0
    var openedPanes: [SettingsPane] = []

    func registerMissingAgents() -> [String] {
        registrations += 1
        return ["daemon: enabled"]
    }

    func restartDaemonAgent() -> String {
        daemonRestarts += 1
        return "daemon: enabled"
    }

    var fileSystemProbe: FileSystemProbe.Result = .off
    var mountTests = 0
    func probeFileSystem() async -> FileSystemProbe.Result {
        mountTests += 1
        return fileSystemProbe
    }

    func openSettings(_ pane: SettingsPane) { openedPanes.append(pane) }
    func copy(_ text: String) {}
    var chosenFile: URL?
    var revealed: [URL] = []
    func chooseFile(title: String, button: String, folders: Bool) async -> URL? { chosenFile }
    var iCloudDriveFolder: URL?
    func isInICloudDrive(_ folder: URL) -> Bool {
        iCloudDriveFolder.map { folder.pathComponents.starts(with: $0.pathComponents) } ?? false
    }
    func chooseBackupFolder(startingAt folder: URL?) async -> URL? { chosenFile }
    func openICloudSettings() {}
    func reveal(_ url: URL) { revealed.append(url) }
    func openWindow(_ part: WindowPart) {}
    func openGuide() {}
    func open(_ url: URL) {}
    func openSetup() {}
    func closeSetup() {}
    func checkForUpdates() {}
    func quit() {}
}

@MainActor
final class FakePoster: NoticePoster {
    var current: NotificationPermission
    var accepts = true
    var posted: [Notice] = []
    var beforePost: () async -> Void = {}

    init(_ current: NotificationPermission = .allowed) { self.current = current }

    func permission() async -> NotificationPermission { current }
    func ask() async -> NotificationPermission { current }
    func post(_ notice: Notice) async -> Bool {
        await beforePost()
        posted.append(notice)
        return accepts
    }
}

@MainActor
final class FakePasteboard: KeyPasteboard {
    var changeCount = 0
    var text: String?

    func copyConcealed(_ text: String) -> Int {
        self.text = text
        changeCount += 1
        return changeCount
    }

    func clear() {
        text = nil
        changeCount += 1
    }
}

/// Holds what `wait` waits for until the test opens it.
actor Gate {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func pass() async {
        if !isOpen { await withCheckedContinuation { waiting.append($0) } }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

/// The whole app with a fake daemon and a fake macOS.
@MainActor
final class Fixture {
    let daemon: FakeDaemon
    let defaults: UserDefaults
    let preferences: AppPreferences
    let platform = FakePlatform()
    let poster: FakePoster
    let pasteboard = FakePasteboard()
    let doctor = Doctor()
    let core: AppCore
    private let home = FileManager.default.temporaryDirectory.appending(path: "shisa-appkit-tests-\(UUID().uuidString)", directoryHint: .isDirectory)

    init(_ daemon: FakeDaemon = FakeDaemon(), permission: NotificationPermission = .allowed) {
        self.daemon = daemon
        try! FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: home.appending(path: "preferences").path(percentEncoded: false))!
        preferences = AppPreferences(defaults: defaults)
        poster = FakePoster(permission)
        let client = daemon.client()
        let doctor = doctor
        core = AppCore(client: client, preferences: preferences, poster: poster, pasteboard: pasteboard, platform: platform,
                       version: AppVersion(version: "1", build: "2", epoch: "1"), readChecks: { doctor.report.withLock { $0 } },
                       uninstall: UninstallModel(client: client, userPart: { _ in }, rootPart: { .cancelled }),
                       makeUpdates: { preferences, _ in UpdateModel(preferences: preferences, readLastCheck: { nil }, readHoldReasons: { [] }) })
    }

    final class Doctor: Sendable {
        let report = Mutex(DoctorReport(checks: [DoctorCheck(.mount, status: .pass, detail: "mounted")]))
    }

    var setup: SetupModel { core.setup }

    deinit { try? FileManager.default.removeItem(at: home) }
}

enum Sample {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let key = "SHRK-2-ABCDEFGHJKLMNP"

    static func item(_ path: String, id: String, groups: [String] = [], state: FileState = .active, links: Bool = true, until: Date? = nil,
                     versions: Int = 0) -> ListItem {
        let file = VaultFile(id: id, name: (path as NSString).lastPathComponent, size: 6, mode: 0o600, groups: groups, added: now, state: state,
                             deletedAt: state == .deleted ? now : nil)
        let entry = FileEntry(file: file, links: links ? [VaultLink(id: "link-" + id, fileID: id, path: path, added: now)] : [])
        return ListItem(entry: entry, readableUntil: until, versions: (0..<versions).map {
            VaultVersion(id: "v\($0)", fileID: id, size: 1, stored: now, replaced: now, cause: .update)
        })
    }

    static func grant(_ id: String, _ seconds: TimeInterval) -> GrantInfo {
        GrantInfo(fileID: id, source: .approve, until: now.addingTimeInterval(seconds), leaseID: nil, endOnLock: false)
    }

    static func event(_ kind: Event.Kind, id: Int = 1, at time: Date = Date(), check: CheckReference? = nil, present: Event.Presentation = .now) -> Event {
        Event(id: id, time: time, EventDraft(kind, title: "Title \(id)", detail: "Detail \(id)", data: Event.ActionData(check: check ?? (kind == .fileSystemOff ? CheckReference(.fileSystemOff) : nil)), present: present))
    }
}

extension StatusReport {
    static func sample(_ vault: VaultStatus = .open, mounted: Bool = true, off: Bool = false, grants: [GrantInfo] = [], groups: [GroupInfo] = [], hold: [String] = []) -> StatusReport {
        StatusReport(vault: vault, mounted: mounted, fileSystemOff: off, gateMode: .hold, grants: grants, problems: [], groups: groups, holdReasons: hold)
    }
}

func wait(_ what: @MainActor () -> Bool) async {
    for _ in 0..<500 {
        if await what() { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
}
