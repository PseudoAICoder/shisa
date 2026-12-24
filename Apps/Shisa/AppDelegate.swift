import AppKit
import ShisaAppKit
import ShisaClient
import ShisaCore

/// The parts of the copy that is the app: the models, the menu bar item, the windows, the event feed and the updates.
@MainActor
final class RunningApp {
    static let refreshPause: Duration = .seconds(60)

    let core: AppCore
    private let platform: Platform
    private let windows: Windows
    private let updater: UpdateController
    private let feed: EventFeed
    private let board: NoticeBoard
    private var statusItem: StatusItem?

    init(notices: SystemNotices, agents: BackgroundAgents) {
        let client = VaultClient()
        let platform = Platform(agents: agents)
        let feed = EventFeed(client: client)
        core = AppCore(
            client: client, preferences: AppPreferences(), poster: notices, pasteboard: ConcealedPasteboard(), platform: platform,
            version: AppVersion(info: Bundle.main.infoDictionary ?? [:]), uninstall: UninstallModel(client: client, rootPart: RootPart.run))
        windows = Windows(core: core)
        updater = UpdateController(mode: .app(core))
        board = NoticeBoard(poster: notices, screenLocked: ScreenLock.isLocked) { await feed.answer($0, visible: $1) }
        self.platform = platform
        self.feed = feed
        platform.windows = windows
        platform.checkUpdates = { [updater] in updater.checkNow() }
        core.model.changed = { [weak self] in self?.showMenuBarIcon() }
        core.setup.keyFlow.changed = { [windows] in windows.keyChanged() }
    }

    private func showMenuBarIcon() {
        guard let icon = core.model.menuBarIcon else {
            statusItem?.remove()
            statusItem = nil
            return
        }
        let item = statusItem ?? StatusItem(model: core.model) { [weak self] in self?.perform($0) }
        statusItem = item
        item.show(icon)
    }

    func start() {
        showMenuBarIcon()
        updater.start()
        ScreenLock.observe { [board] locked in Task { await board.screenLocked(locked) } }
        let loop = EventLoop(model: core.model, board: board)
        Task { await loop.run(feed) }
        Task {
            while true {
                await core.model.refresh()
                try? await Task.sleep(for: Self.refreshPause)
            }
        }
    }

    func open(_ target: OpenTarget) {
        switch target {
        case .wake: break
        case .window(let part, let check):
            if part == .overview && check == nil && !core.model.state.setupFinished {
                windows.showSetup()
            } else {
                windows.showMain(part, check: check)
            }
        case .setup: windows.showSetup()
        case .settings(let pane): platform.openSettings(pane)
        case .checkForUpdates: updater.checkNow()
        }
    }

    func becameActive() {
        Task { await core.becameActive(setupIsOpen: windows.isSetupOpen) }
    }

    private func perform(_ action: AppAction) {
        switch action {
        case .lockNow: Task { await core.lockNow() }
        case .openWindow: windows.showMain(core.part, check: nil)
        case .finishSetup: windows.showSetup()
        case .checkForUpdates: updater.checkNow()
        case .quit: NSApp.terminate(nil)
        default: break
        }
    }

    var canHandOver: Bool {
        core.canGiveItsPlace && (!windows.isSetupOpen || core.setup.facts.isDone(.background))
    }

    var shownTarget: OpenTarget {
        if windows.isSetupOpen { return .setup }
        return windows.hasOpenWindow ? .window(core.part) : .wake
    }
}

@MainActor
enum ScreenLock {
    static var isLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    static func observe(_ changed: @escaping @MainActor (Bool) -> Void) {
        for (name, locked) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            DistributedNotificationCenter.default().addObserver(forName: Notification.Name(name), object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { changed(locked) }
            }
        }
    }
}

/// Makes one copy of the app the running one (Mac app spec 5.2) and gives it the targets of the other copies.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let clickWait: Duration = .seconds(1)

    private let plan: CopyPlan
    private let agents: BackgroundAgents
    private let lock = CopyLock()
    private var listener: xpc_connection_t?
    private var termination: (any DispatchSourceSignal)?
    private var notices: SystemNotices?
    private var app: RunningApp?
    private var waiting = OpenTargetQueue()

    init(plan: CopyPlan, agents: BackgroundAgents) {
        self.plan = plan
        self.agents = agents
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        notices = SystemNotices { [weak self] in self?.receive($0) }
        guard plan == .agentCopy else { return }
        listener = AppService.listen { [weak self] fields in
            if let target = OpenTarget(fields: fields) { self?.receive(target) }
        }
        lock.acquire { [weak self] in self?.becomeTheApp() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        switch plan {
        case .agentCopy: break
        case .handOver(let target):
            Task { await handOver(target) }
        case .courier:
            Task {
                try? await Task.sleep(for: Self.clickWait)
                await handOver(waiting.targets.first ?? .wake)
            }
        case .directCopy(let target): runDirectly(target)
        }
    }

    private func handOver(_ target: OpenTarget) async {
        NSApp.yieldActivation(toApplicationWithBundleIdentifier: BuildIdentity.current.app)
        if await AppService.send(target) { NSApp.terminate(nil) } else { runDirectly(target) }
    }

    /// Runs the app in this copy, because the agent is off or does not answer.
    private func runDirectly(_ target: OpenTarget) {
        waiting.addFirst(target)
        guard lock.tryAcquire() else {
            Task { await leave() }
            return
        }
        CopyNotification.observe { [weak self] fields in
            if let target = OpenTarget(fields: fields) { self?.receive(target) }
        }
        becomeTheApp()
        Task { await handOverWhenTheAgentIsOn() }
    }

    /// Another copy has the lock. It opens the targets, or the user hears that it does not answer.
    private func leave() async {
        var isAnswered = true
        for target in waiting.takeAll() where isAnswered { isAnswered = await CopyNotification.send(target) }
        if !isAnswered {
            let alert = NSAlert()
            alert.messageText = "Shisa does not answer"
            alert.informativeText = "Another copy of Shisa runs, but it does not answer. Log out and log in again, then open Shisa. Your protected files do not change."
            Windows.activate()
            alert.runModal()
        }
        NSApp.terminate(nil)
    }

    /// When the user allows the background item, launchd starts the agent's copy, which waits for the lock of this one.
    /// This copy keeps its place while it has the recovery key, runs an action or uninstalls.
    private func handOverWhenTheAgentIsOn() async {
        while let app {
            try? await Task.sleep(for: .seconds(1))
            guard agents.app.state == .enabled, app.canHandOver, await AppService.send(app.shownTarget), app.canHandOver
            else { continue }
            NSApp.terminate(nil)
        }
    }

    private func becomeTheApp() {
        guard let notices else { return }
        let app = RunningApp(notices: notices, agents: agents)
        self.app = app
        NSApp.mainMenu = MainMenu.make(target: self, about: #selector(showAbout), settings: #selector(showSettings),
                                       updates: #selector(checkForUpdates), guide: #selector(showGuide))
        clearKeyOnTermination()
        app.start()
        waiting.takeAll().forEach(app.open)
    }

    private func receive(_ target: OpenTarget) {
        if let app { app.open(target) } else { waiting.add(target) }
    }

    /// launchd ends the app with SIGTERM, and AppKit does not call `applicationWillTerminate` then.
    private func clearKeyOnTermination() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.app?.core.setup.keyFlow.clearPasteboard() }
            exit(0)
        }
        source.activate()
        termination = source
    }

    @objc private func showAbout() { app?.open(.window(.about)) }
    @objc private func showSettings() { app?.open(.window(.settings)) }
    @objc private func checkForUpdates() { app?.open(.checkForUpdates) }
    @objc private func showGuide() { app?.core.platform.openGuide() }

    func applicationDidBecomeActive(_ notification: Notification) { app?.becameActive() }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { app?.open(.window(app?.core.part ?? .overview)) }
        return hasVisibleWindows
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard app?.core.setup.keyFlow.holdsKey == true else { return .terminateNow }
        return KeyWarning.confirm("Quit without the recovery key?", button: "Quit Anyway") ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        app?.core.setup.keyFlow.clearPasteboard()
    }
}
