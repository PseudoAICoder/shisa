import Foundation
import ShisaClient
import ShisaCore

/// What macOS lets the app show.
public enum NotificationPermission: Equatable, Sendable {
    case notAsked
    case refused
    /// The user allowed notifications, but turned off the alerts of the app, so a notification would not be seen.
    case hidden
    case allowed
}

/// A notification for one event, in the event's own words (Mac app spec 5.12).
public struct Notice: Equatable, Sendable {
    public struct Action: Equatable, Sendable {
        public var title: String
        public var target: OpenTarget
    }

    public var id: String
    public var kind: Event.Kind
    public var title: String
    public var body: String
    public var playsSound: Bool
    public var action: Action?

    public init(_ event: Event) {
        id = "event-\(event.id)"
        kind = event.kind
        title = event.title
        body = event.detail
        playsSound = event.kind.isSecurityProblem
        action = Self.target(of: event).map { Action(title: Self.actionTitle(event.kind) ?? "Show", target: $0) }
    }

    /// The title of the button for a kind of event, or nil when its notification has none.
    public static func actionTitle(_ kind: Event.Kind) -> String? {
        switch kind {
        case .fileSystemOff: "Open Settings"
        case .checkFailed, .epochChange, .folderProtected, .folderSkipped, .folderFilesNotProtected, .linksSettled: "Show"
        case .approvedForRetry, .fileSystemOn, .grantStarted, .grantEnded, .vaultOpened, .vaultClosed: nil
        }
    }

    private static func target(of event: Event) -> OpenTarget? {
        switch event.kind {
        case .fileSystemOff: event.data.check.flatMap { MacPlatformChecks().settingsPane(for: $0) }.map(OpenTarget.settings)
        case .checkFailed: .window(.overview, check: event.data.check?.knownID?.rawValue)
        case .epochChange: .window(.overview)
        case .folderProtected, .folderSkipped, .folderFilesNotProtected, .linksSettled: .window(.files)
        case .approvedForRetry, .fileSystemOn, .grantStarted, .grantEnded, .vaultOpened, .vaultClosed: nil
        }
    }
}

/// The notifications of macOS.
@MainActor
public protocol NoticePoster: AnyObject {
    func permission() async -> NotificationPermission
    /// Asks the user, when macOS did not ask before.
    func ask() async -> NotificationPermission
    /// True when macOS took the notification.
    func post(_ notice: Notice) async -> Bool
}

/// Shows the `attention` events and tells the daemon whether the user can see each one (Mac app spec 4).
@MainActor
public final class NoticeBoard {
    /// The daemon waits this long for an answer. It shows an older security problem itself, so the app must not show it again.
    static let freshness = AppPresenter.answerTimeout + 1

    private let poster: any NoticePoster
    private let answer: (Int, Bool) async -> Void
    private let clock: () -> Date
    private var atUnlock: [(event: Event, handled: () -> Void)] = []
    private var installation: UUID?
    public private(set) var screenLocked: Bool

    public init(poster: any NoticePoster, screenLocked: Bool = false, clock: @escaping () -> Date = { Date() }, answer: @escaping (Int, Bool) async -> Void) {
        self.poster = poster
        self.screenLocked = screenLocked
        self.clock = clock
        self.answer = answer
    }

    func setInstallation(_ installation: UUID) {
        guard self.installation != installation else { return }
        self.installation = installation
        atUnlock = []
    }

    public func handle(_ event: Event, handled: @escaping () -> Void = {}) async {
        if event.level == .attention {
            if event.present == .atUnlock && screenLocked {
                atUnlock.append((event, handled))
                return
            }
            if event.present == .atUnlock || clock().timeIntervalSince(event.time) <= Self.freshness {
                await show(event)
            }
        }
        handled()
    }

    public func screenLocked(_ locked: Bool) async {
        screenLocked = locked
        guard !locked else { return }
        let waiting = atUnlock
        atUnlock = []
        let scope = installation
        for (event, handled) in waiting where installation == scope {
            await show(event)
            if installation == scope { handled() }
        }
    }

    private func show(_ event: Event) async {
        let scope = installation
        let allowed = await poster.permission() == .allowed
        guard scope == installation else { return }
        let visible = allowed ? await poster.post(Notice(event)) : false
        if scope == installation { await answer(event.id, visible) }
    }
}
