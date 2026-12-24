import Foundation
import ShisaClient
import ShisaCore
import Synchronization
import Testing
@testable import ShisaAppKit

@MainActor
@Suite struct NoticeTests {
    final class Answers { var all: [String] = [] }

    func board(_ poster: FakePoster, locked: Bool = false, _ answers: Answers) -> NoticeBoard {
        NoticeBoard(poster: poster, screenLocked: locked) { answers.all.append("\($0) \($1)") }
    }

    @Test func aNoticeHasTheWordsOfTheEventAndItsAction() {
        let off = Notice(Sample.event(.fileSystemOff, id: 4))
        #expect((off.id, off.title, off.body) == ("event-4", "Title 4", "Detail 4"))
        #expect(off.action == Notice.Action(title: "Open Settings", target: .settings(.fileSystemExtensions)))
        #expect(off.playsSound)
        #expect(Notice(Sample.event(.checkFailed, check: StateTests.check)).action?.target == .window(.overview, check: "code_signature"))
        #expect(Notice(Sample.event(.folderProtected)).action?.target == .window(.files))
        #expect(Notice(Sample.event(.approvedForRetry)).action == nil)
    }

    @Test func macOSTakesTheNotificationAndTheDaemonHearsIt() async {
        let poster = FakePoster(), answers = Answers()
        await board(poster, answers).handle(Sample.event(.checkFailed, id: 7))
        #expect(poster.posted.map(\.id) == ["event-7"])
        #expect(answers.all == ["7 true"])
    }

    @Test(arguments: [NotificationPermission.notAsked, .refused, .hidden])
    func withoutPermissionTheAnswerIsNotShown(_ permission: NotificationPermission) async {
        let poster = FakePoster(permission), answers = Answers()
        await board(poster, answers).handle(Sample.event(.checkFailed, id: 7))
        #expect(poster.posted.isEmpty)
        #expect(answers.all == ["7 false"])
    }

    @Test func stateEventsAndOldEventsShowNothing() async {
        let poster = FakePoster(), answers = Answers()
        let board = board(poster, answers)
        await board.handle(Sample.event(.grantStarted))
        await board.handle(Sample.event(.checkFailed, at: Date().addingTimeInterval(-60)))
        #expect(poster.posted.isEmpty && answers.all.isEmpty)
    }

    @Test func anEventForTheUnlockWaitsForIt() async {
        let poster = FakePoster(), answers = Answers()
        let board = board(poster, locked: true, answers)
        await board.handle(Sample.event(.linksSettled, id: 3, present: .atUnlock))
        #expect(poster.posted.isEmpty)
        await board.screenLocked(false)
        await board.screenLocked(false)
        #expect(poster.posted.map(\.id) == ["event-3"])
    }
}

@MainActor
@Suite struct EventFeedTests {
    private let installation = UUID()

    private func start(_ fixture: Fixture, installation: @escaping @Sendable () -> UUID?) -> (EventFeed, Task<Void, Never>) {
        let feed = EventFeed(client: fixture.daemon.client(), installation: installation,
                             pause: { _ in try? await Task.sleep(for: .milliseconds(5)) })
        let board = NoticeBoard(poster: fixture.poster) { await feed.answer($0, visible: $1) }
        let loop = EventLoop(model: fixture.core.model, board: board)
        return (feed, Task { await loop.run(feed) })
    }

    private func run(_ fixture: Fixture, until done: @escaping @MainActor () -> Bool) async {
        let (feed, task) = start(fixture, installation: { [installation] in installation })
        await wait(done)
        feed.stop()
        await task.value
    }

    func subscriptions(_ daemon: FakeDaemon) -> [Int] {
        daemon.requests.compactMap { if case .subscribe(let after) = $0 { after } else { nil } }
    }

    @Test func wokenWithNoStoredIDShowsTheBufferedEvent() async {
        let fixture = Fixture()
        fixture.defaults.set(999, forKey: "LastEvent")
        fixture.daemon.change { $0.events = [Sample.event(.checkFailed, id: 5)] }
        await run(fixture) { fixture.preferences.lastEvent(for: installation) == 5 && subscriptions(fixture.daemon).count > 2 }
        #expect(subscriptions(fixture.daemon).first == 0)
        #expect(fixture.poster.posted.map(\.id) == ["event-5"])
        let requests = fixture.daemon.requests
        let subscription = requests.firstIndex(of: .subscribe(after: 0))
        #expect(subscription.map { requests[..<$0].contains(.status) && requests[($0 + 1)...].contains(.status) } == true)
    }

    @Test func theNextStartAsksForTheEventsAfterTheLastOne() async {
        let fixture = Fixture()
        fixture.preferences.saveLastEvent(5, for: installation)
        fixture.daemon.change { $0.events = [Sample.event(.checkFailed, id: 5), Sample.event(.epochChange, id: 6)] }
        await run(fixture) { fixture.preferences.lastEvent(for: installation) == 6 }
        #expect(subscriptions(fixture.daemon).first == 5)
        #expect(fixture.poster.posted.map(\.id) == ["event-6"])
    }

    @Test func aNewInstallationGetsItsOwnCursor() async {
        let fixture = Fixture()
        let identity = Mutex(installation)
        fixture.daemon.change { $0.events = [Sample.event(.checkFailed, id: 5)] }
        let (feed, task) = start(fixture, installation: { identity.withLock { $0 } })
        await wait { fixture.preferences.lastEvent(for: installation) == 5 }
        let new = UUID()
        fixture.daemon.change { $0.events = [Sample.event(.fileSystemOff, id: 2)] }
        identity.withLock { $0 = new }
        await wait { fixture.preferences.lastEvent(for: new) == 2 }
        feed.stop()
        await task.value
        #expect(fixture.preferences.lastEvent(for: new) == 2)
        #expect(fixture.poster.posted.map(\.id) == ["event-5", "event-2"])
        #expect(subscriptions(fixture.daemon).filter { $0 == 0 }.count == 2)
    }

    @Test func theFeedSavesAnIdOnlyAfterTheHandlerReturns() async {
        let fixture = Fixture()
        let gate = Gate()
        var inHandler = false
        fixture.poster.beforePost = {
            inHandler = true
            await gate.pass()
        }
        fixture.daemon.change { $0.events = [Sample.event(.checkFailed, id: 5)] }
        let (feed, task) = start(fixture, installation: { [installation] in installation })
        await wait { inHandler }
        #expect(fixture.preferences.lastEvent(for: installation) == 0)
        #expect(subscriptions(fixture.daemon) == [0])
        await gate.open()
        await wait { subscriptions(fixture.daemon).contains(5) }
        feed.stop()
        await task.value
        #expect(fixture.preferences.lastEvent(for: installation) == 5)
        #expect(fixture.daemon.answers == ["5 true"])
    }

    @Test func aMissingVisibilityReplyReconnectsAfterTheHandledEvent() async {
        let fixture = Fixture()
        fixture.daemon.change {
            $0.events = [Sample.event(.checkFailed, id: 2), Sample.event(.grantStarted, id: 3)]
            $0.rejectAnswers = true
        }
        await run(fixture) { fixture.preferences.lastEvent(for: installation) == 3 }
        #expect(subscriptions(fixture.daemon).prefix(2) == [0, 2])
        #expect(fixture.poster.posted.map(\.id) == ["event-2"])
    }

    @Test(arguments: [false, true])
    func unlockNoticesHoldTheCursorAcrossReconnectsAndRestarts(restart: Bool) async {
        let fixture = Fixture()
        fixture.daemon.change {
            $0.events = [Sample.event(.grantStarted, id: 1), Sample.event(.linksSettled, id: 3, present: .atUnlock),
                         Sample.event(.grantEnded, id: 6)]
        }
        let feed = EventFeed(client: fixture.daemon.client(), installation: { [installation] in installation },
                             pause: { _ in try? await Task.sleep(for: .milliseconds(5)) })
        let board = NoticeBoard(poster: fixture.poster, screenLocked: true) { _, _ in }
        let loop = EventLoop(model: fixture.core.model, board: board)
        let task = Task { await loop.run(feed) }
        await wait { subscriptions(fixture.daemon).count > 2 }
        #expect(fixture.preferences.lastEvent(for: installation) == 1)
        #expect(fixture.poster.posted.isEmpty)
        if !restart { await board.screenLocked(false) }
        feed.stop()
        await task.value
        if restart {
            await run(fixture) { fixture.preferences.lastEvent(for: installation) == 6 }
        }
        #expect(fixture.preferences.lastEvent(for: installation) == 6)
        #expect(fixture.poster.posted.map(\.id) == ["event-3"])
    }

    @Test func theFeedComesBackAfterTheDaemonWasAway() async {
        let fixture = Fixture()
        fixture.daemon.change { $0.unreachable = true }
        let (feed, task) = start(fixture, installation: { [installation] in installation })
        await wait { fixture.core.model.state.unreachable != nil }
        fixture.daemon.change {
            $0.unreachable = false
            $0.events = [Sample.event(.fileSystemOff, id: 1)]
        }
        await wait { fixture.preferences.lastEvent(for: installation) == 1 }
        feed.stop()
        await task.value
        #expect(fixture.preferences.lastEvent(for: installation) == 1)
        #expect(subscriptions(fixture.daemon).first == 0)
    }

    @Test func theFeedStopsAfterAnUnsupportedVersion() async {
        let fixture = Fixture()
        let attempts = Mutex(0)
        let client = VaultClient(connect: {
            attempts.withLock { $0 += 1 }
            throw ClientError.unsupportedVersion("Unsupported protocol version.")
        })
        let feed = EventFeed(client: client, installation: { [installation] in installation },
                             pause: { _ in try? await Task.sleep(for: .milliseconds(5)) })
        let model = AppModel(client: client, preferences: fixture.preferences)
        let loop = EventLoop(model: model, board: NoticeBoard(poster: fixture.poster) { _, _ in })
        let task = Task { await loop.run(feed) }
        await wait { model.protocolIncompatible }
        try? await Task.sleep(for: .milliseconds(20))
        feed.stop()
        await task.value
        #expect(model.protocolIncompatible)
        #expect(attempts.withLock { $0 } == 1)
    }

    @Test func aReplayedEventDoesNotReplaceCurrentFileSystemStatus() async {
        let fixture = Fixture(FakeDaemon(.sample()))
        fixture.preferences.setupFinished = true
        fixture.daemon.change { $0.events = [Sample.event(.fileSystemOff, id: 1)] }
        await run(fixture) { fixture.preferences.lastEvent(for: installation) == 1 }
        #expect(fixture.core.model.state.icon == .ready)
    }

    @Test func theFileSystemStatusUsesTheCheckFromTheCurrentReport() async {
        let fixture = Fixture(FakeDaemon(.sample(off: true)))
        fixture.preferences.setupFinished = true
        let model = fixture.core.model
        await model.refresh()
        #expect(model.state.icon == .problem)
        #expect(model.state.problem?.detail == CheckResult.fileSystemOff(mounted: true).detail)
        fixture.daemon.change { $0.report = .sample() }
        await model.refresh()
        #expect(model.state.icon == .ready)
    }
}
