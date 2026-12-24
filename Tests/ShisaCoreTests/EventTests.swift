import Foundation
import Synchronization
import Testing
@testable import ShisaCore

private final class Collector: Sendable {
    private let state = Mutex<(opened: Bool, events: [Event])>((false, []))

    var opened: Bool { state.withLock { $0.opened } }
    var ids: [Int] { state.withLock { $0.events.map(\.id) } }

    func subscribe(to hub: EventHub, after: Int? = nil, role: CallerRole = .cli) -> UUID? {
        hub.subscribe(after: after, role: role, opened: {
            self.state.withLock { $0.opened = true }
            return true
        }, deliver: { event in
            self.state.withLock {
                if $0.opened { $0.events.append(event) }
            }
        })
    }

}

private final class Recorder: EventPresenter {
    let answer: Bool
    private let seen = Mutex<[Event]>([])

    init(answer: Bool = true) { self.answer = answer }

    var kinds: [Event.Kind] { seen.withLock { $0.map(\.kind) } }

    func present(_ event: Event) async -> EventPresentation {
        seen.withLock { $0.append(event) }
        return answer ? .shown : .unavailable
    }
}

private func eventually(_ seconds: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
        guard Date() < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

private let opened = EventDraft.vaultOpened(.start)
private let off = EventDraft.fileSystemOff()
private let folder = EventDraft.folderProtected(path: "~/.aws/key")

@Suite struct EventTextTests {
    @Test func checkEventsCarryNeutralTextAndStableReferences() {
        #expect(off.title == "File access is off")
        #expect(off.detail == "Protected files cannot open.")
        #expect(off.data.check == CheckReference(.fileSystemOff))
        #expect(EventDraft.vaultClosed(.locked).data.reason == "locked")
        let check = RuntimeCheck(id: .installLocation, outcome: .doNotMount, detail: "not in /Applications", fix: nil)
        #expect(EventDraft.checkFailed(check).title == "install location")
        #expect(EventDraft.checkFailed(check).detail == "The installation location or its permissions are incorrect.")
        #expect(EventDraft.checkFailed(check).data.check?.id == "install_location")
        #expect(EventDraft.epochChange("text", from: 1, to: 2).title == "security update")
        #expect(folder.title == "~/.aws/key" && folder.detail == FolderNotice.protected("~/.aws/key"))
        #expect(folder.data.folder == "~/.aws" && folder.data.files == ["~/.aws/key"])
        let skip = FolderSkip(path: "~/.aws/big", reason: .tooLarge, detail: "x")
        #expect(EventDraft.folderSkipped(skip).detail == FolderNotice.skipped(skip))
        #expect(EventDraft.folderFilesNotProtected(["~/a/b"], in: "~/a").detail == FolderNotice.notProtected(["~/a/b"], in: "~/a"))
    }

    @Test func onlyTheStateKindsAreNotForTheUser() {
        let state = Event.Kind.allCases.filter { $0.level == .state }
        #expect(state == [.fileSystemOn, .grantStarted, .grantEnded, .vaultOpened, .vaultClosed])
        #expect(Event.Kind.allCases.filter(\.isSecurityProblem) == [.epochChange, .fileSystemOff, .checkFailed])
    }

    @Test func theWireNamesAreThoseOfTheContract() throws {
        let event = Event(id: 3, time: Date(timeIntervalSince1970: 1_796_466_660.9), .epochChange("text", from: 1, to: 2))
        let object = try #require(JSONSerialization.jsonObject(with: ControlCoding.encode(event)) as? [String: Any])
        #expect(Set(object.keys) == ["id", "time", "kind", "level", "present", "title", "detail", "data"])
        #expect(object["kind"] as? String == "epoch_change" && object["level"] as? String == "attention" && object["present"] as? String == "now")
        #expect((object["data"] as? [String: Any])?["from_epoch"] as? Int == 1)
        #expect(try ControlCoding.decode(Event.self, from: ControlCoding.encode(event)) == event)
    }

    @Test func theDecoderRejectsFieldsFromAnotherEventKind() throws {
        var on = EventDraft.fileSystemOn()
        on.data.until = Date()
        var grant = EventDraft.grantEnded(["~/a"], reason: .expired)
        grant.data.reason = VaultOpenReason.start.rawValue
        var failure = off
        failure.data.files = ["~/a"]
        for draft in [on, grant, failure] {
            let data = try ControlCoding.encode(Event(id: 1, time: Date(), draft))
            #expect(throws: DecodingError.self) { try ControlCoding.decode(Event.self, from: data) }
        }
    }

    @Test func oneApprovalIsOneEventAndEndsAreGroupedByReason() throws {
        let reporter = RecordingReporter()
        let grants = GrantTable(coolOffSeconds: 0)
        grants.observeStarts { reporter.report(started: $0) { "~/\($0)" } }
        grants.observeEnds { reporter.report(ended: $0) { "~/\($0)" } }
        let until = Date().addingTimeInterval(60)
        let new = try ["a", "b"].map { NewGrant(fileID: $0, plaintext: try SecureBytes(count: 1), source: .approve, expiry: .at(until)) }
        grants.add(new)
        grants.endAll(reason: .lock)
        #expect(reporter.drafts.map(\.kind) == [.grantStarted, .grantEnded])
        #expect(reporter.drafts[0].data.files == ["~/a", "~/b"] && reporter.drafts[0].data.until == until)
        #expect(reporter.drafts[0].data.reason == "approve")
        #expect(Set(reporter.drafts[1].data.files) == ["~/a", "~/b"] && reporter.drafts[1].data.reason == GrantEndReason.lock.rawValue)
    }
}

@Suite struct EventHubTests {
    @Test func aSubscriberWithAfterGetsEachEventOnceAndInOrder() {
        let hub = EventHub()
        let before = (0..<5).compactMap { _ in hub.post(opened)?.id }
        #expect(before == before.sorted() && Set(before).count == 5)
        let late = Collector()
        _ = late.subscribe(to: hub, after: before[1])
        let after = (0..<3).compactMap { _ in hub.post(opened)?.id }
        hub.flush()
        #expect(late.opened)
        #expect(late.ids == Array(before[2...]) + after)
    }

    @Test func noEventIsLostOrDoubledWhileEventsComeFromManyThreads() async {
        let hub = EventHub()
        let first = Collector()
        let id = first.subscribe(to: hub)
        await withTaskGroup { group in
            for _ in 0..<4 { group.addTask { for _ in 0..<10 { hub.report(opened) } } }
            group.addTask { if let id { hub.unsubscribe(id) } }
        }
        hub.flush()
        let second = Collector()
        _ = second.subscribe(to: hub, after: first.ids.last ?? 0)
        hub.flush()
        let all = first.ids + second.ids
        #expect(all.count == 40 && all == all.sorted() && Set(all).count == 40)
    }

    @Test func withoutAfterOnlyNewEventsCome() {
        let hub = EventHub()
        hub.report(opened)
        let collector = Collector()
        _ = collector.subscribe(to: hub)
        let new = hub.post(opened)?.id
        hub.flush()
        #expect(collector.ids == new.map { [$0] })
    }

    @Test func theHubKeepsTheLatestHundred() {
        let hub = EventHub()
        let ids = (0..<130).compactMap { _ in hub.post(opened)?.id }
        let collector = Collector()
        _ = collector.subscribe(to: hub, after: 0)
        hub.flush()
        #expect(collector.ids == Array(ids[30...]))
    }

    @Test func anIdOfAnotherDaemonGivesAllKeptEvents() throws {
        let hub = EventHub()
        let id = try #require(hub.post(opened)?.id)
        let collector = Collector()
        _ = collector.subscribe(to: hub, after: id + 1_000_000)
        hub.flush()
        #expect(collector.ids == [id])
    }

    private struct Start: TimeSource {
        let date: Date
        func now() -> Date { date }
    }

    @Test(arguments: [0.001, -3600]) func afterADaemonRestartAnOldIdMissesNoEvent(_ seconds: TimeInterval) async throws {
        let paths = VaultPaths(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.home) }
        let start = Date()
        let (oldIDs, installation) = try {
            let store = try EventIDStore(paths: paths)
            let old = EventHub(clock: Start(date: start), reserve: store.reserve)
            let ids = (0..<40).compactMap { _ in old.post(off)?.id }
            let installation = try EventIDStore.installation(paths: paths)
            return (ids, try #require(installation))
        }()
        let store = try EventIDStore(paths: paths)
        let new = EventHub(clock: Start(date: start.addingTimeInterval(seconds)), reserve: store.reserve)
        let presenter = Recorder()
        new.setPresenters([AppPresenter(app: new.app, timeout: 0.3, wake: {}), presenter])
        let newIDs = [try #require(new.post(off)?.id), try #require(new.post(opened)?.id)]
        #expect(oldIDs == Array(1...40))
        #expect(newIDs[0] == EventIDStore.blockSize + 1)
        #expect(try EventIDStore.installation(paths: paths) == installation)
        let collector = Collector()
        _ = collector.subscribe(to: new, after: oldIDs.last, role: .app)
        new.flush()
        #expect(collector.ids == newIDs)
        for id in oldIDs { new.app.answer(id, visible: true) }
        #expect(await eventually { presenter.kinds == [.fileSystemOff] }, "an answer to an event of the old daemon is no answer")
    }

    @Test func exhaustedReservationsCloseStreamsAndRecoverWithoutReusingIds() async throws {
        enum DiskFailure: Error { case outOfSpace }
        let diskAvailable = Mutex(false)
        let ended = Mutex(false)
        let hub = EventHub(reserve: { prior in
            guard let prior else { return 1..<3 }
            if diskAvailable.withLock({ $0 }) { return prior..<(prior + 10) }
            throw DiskFailure.outOfSpace
        }, retryDelay: .milliseconds(2))
        let collected = Mutex<[Int]>([])
        let subscription = hub.subscribe(after: 0, role: .app, opened: { true },
                                         deliver: { event in collected.withLock { $0.append(event.id) } },
                                         closed: { ended.withLock { $0 = true } })
        #expect(subscription != nil)
        #expect(hub.post(opened)?.id == 1)
        #expect(hub.post(opened)?.id == 2)
        hub.flush()
        #expect(collected.withLock { $0 } == [1, 2])
        #expect(ended.withLock { $0 })
        #expect(!hub.app.isSubscribed)
        #expect(hub.post(opened) == nil)
        #expect(Collector().subscribe(to: hub) == nil)
        diskAvailable.withLock { $0 = true }
        let collector = Collector()
        #expect(await eventually { collector.subscribe(to: hub, after: 2) != nil })
        #expect(hub.post(opened)?.id == 3)
        hub.flush()
        #expect(collector.ids == [3])
    }

    @Test func deliveryRecoversWhenTheCounterDirectoryBecomesAvailable() async throws {
        let paths = VaultPaths(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.home) }
        try FileManager.default.createDirectory(at: paths.supportDirectory, withIntermediateDirectories: true)
        let blocked = paths.eventIDDirectory
        try Data().write(to: blocked)
        let failed = Mutex(false)
        let hub = try EventHub(paths: paths, reservationFailed: { failed.withLock { $0 = true } }, notShown: { _ in })
        #expect(failed.withLock { $0 })
        #expect(hub.post(opened) == nil)
        let collector = Collector()
        #expect(collector.subscribe(to: hub) == nil)
        try FileManager.default.removeItem(at: blocked)
        #expect(await eventually { collector.subscribe(to: hub) != nil })
        #expect(hub.post(opened)?.id == 1)
        hub.flush()
        #expect(collector.ids == [1])
        #expect(throws: EventIDStore.Failure.alreadyOwned) {
            try EventHub(paths: paths, reservationFailed: {}, notShown: { _ in })
        }
    }

    @Test func replacingTheVaultKeepsTheInstallationAndReservedIDs() throws {
        let paths = VaultPaths(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.home) }
        try FileManager.default.createDirectory(at: paths.supportDirectory, withIntermediateDirectories: true)
        let original = try EventIDStore(paths: paths).reserve(after: nil)
        let identity = try #require(try EventIDStore.installation(paths: paths))
        try FileManager.default.removeItem(at: paths.supportDirectory)
        try FileManager.default.createDirectory(at: paths.supportDirectory, withIntermediateDirectories: true)
        let next = try EventIDStore(paths: paths).reserve(after: nil)
        #expect(next.lowerBound == original.upperBound)
        #expect(try EventIDStore.installation(paths: paths) == identity)
        let other = VaultPaths(home: paths.home, flavor: paths.flavor == .debug ? .release : .debug)
        #expect(try EventIDStore.installation(paths: other) == nil)
    }

    @Test func aCounterHasOneOwnerAndMissingOrDamagedStateRefusesToRestart() throws {
        let paths = VaultPaths(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.home) }
        try {
            let store = try EventIDStore(paths: paths)
            #expect(try store.reserve(after: nil).lowerBound == 1)
            #expect(throws: EventIDStore.Failure.alreadyOwned) { try EventIDStore(paths: paths) }
        }()
        let counter = paths.eventIDDirectory.appending(path: "counter.json")
        let installation = try EventIDStore.installation(paths: paths)
        let original = try #require(installation)
        try Data("invalid".utf8).write(to: counter)
        try {
            let store = try EventIDStore(paths: paths)
            #expect(throws: EventIDStore.Failure.invalidCounter) { try store.reserve(after: nil) }
            try FileManager.default.removeItem(at: counter)
            #expect(throws: EventIDStore.Failure.invalidCounter) { try store.reserve(after: nil) }
        }()
        try FileManager.default.removeItem(at: counter.deletingLastPathComponent())
        let fresh = try EventIDStore(paths: paths)
        #expect(try fresh.reserve(after: nil).lowerBound == 1)
        #expect(try EventIDStore.installation(paths: paths) != original)
    }

    @Test func stateEventsNeverReachAPresenter() async {
        let hub = EventHub()
        let presenter = Recorder()
        hub.setPresenters([presenter])
        hub.report(opened)
        hub.report(off)
        #expect(await eventually { !presenter.kinds.isEmpty })
        #expect(presenter.kinds == [.fileSystemOff])
    }

    @Test func thePresentersAreAskedInOrderUntilOneShowsTheEvent() async {
        let unseen = Mutex<[Event.Kind]>([])
        let hub = EventHub { event in unseen.withLock { $0.append(event.kind) } }
        let (first, second) = (Recorder(answer: false), Recorder(answer: true))
        hub.setPresenters([first, second, Recorder()])
        hub.report(off)
        #expect(await eventually { second.kinds == [.fileSystemOff] })
        #expect(first.kinds == [.fileSystemOff])
        hub.setPresenters([first])
        hub.report(folder)
        #expect(await eventually { unseen.withLock { $0 } == [.folderProtected] })
    }

    @Test func anEventForTheUnlockWaitsForIt() async {
        let hub = EventHub()
        let presenter = Recorder()
        hub.setPresenters([presenter])
        var later = off
        later.present = .atUnlock
        hub.screenLocked(true)
        hub.report(later)
        hub.report(folder)
        #expect(await eventually { presenter.kinds == [.folderProtected] })
        hub.screenLocked(false)
        #expect(await eventually { presenter.kinds == [.folderProtected, .fileSystemOff] })
        hub.report(later)
        #expect(await eventually { presenter.kinds.count == 3 })
    }

    @Test func aSlowPresenterOrSubscriberDoesNotHoldTheReporter() {
        struct Slow: EventPresenter {
            func present(_ event: Event) async -> EventPresentation {
                try? await Task.sleep(for: .seconds(2))
                return .shown
            }
        }
        let hub = EventHub()
        hub.setPresenters([Slow()])
        _ = hub.subscribe(after: nil, role: .cli, opened: { true }, deliver: { _ in Thread.sleep(forTimeInterval: 0.5) })
        let start = Date()
        for _ in 0..<3 { hub.report(off) }
        #expect(Date().timeIntervalSince(start) < 0.4)
    }
}

@Suite struct MacPresenterTests {
    private final class Rig: Sendable {
        let hub: EventHub
        let wakes = Mutex(0)
        let osascript = Mutex<[Event.Kind]>([])

        init(timeout: TimeInterval, onWake: @escaping @Sendable (EventHub) -> Void = { _ in }) {
            hub = EventHub()
            let hub = hub
            hub.setPresenters([
                AppPresenter(app: hub.app, timeout: timeout, wake: { [weak self] in
                    self?.wakes.withLock { $0 += 1 }
                    onWake(hub)
                }),
                SecurityProblemPresenter { [weak self] event in
                    self?.osascript.withLock { $0.append(event.kind) }
                    return true
                },
            ])
        }

        var fallback: [Event.Kind] { osascript.withLock { $0 } }
        var wakeCount: Int { wakes.withLock { $0 } }
    }

    private static func subscribeApp(_ hub: EventHub, after: Int? = nil, visible: Bool?) {
        _ = hub.subscribe(after: after, role: .app, opened: { true }, deliver: { event in
            if let visible { hub.app.answer(event.id, visible: visible) }
        })
    }

    @Test func withNoAppTheSecurityProblemsGoToTheFallbackAfterTheWaitAndTheRestIsDropped() async {
        #expect(AppPresenter.answerTimeout == 5)
        let rig = Rig(timeout: 0.3)
        let check = RuntimeCheck(id: .installLocation, outcome: .doNotMount, detail: "y", fix: nil)
        let start = Date()
        for draft in [folder, off, .checkFailed(check), .epochChange("z", from: 1, to: 2)] { rig.hub.report(draft) }
        #expect(await eventually { rig.fallback.count == 3 })
        #expect(Date().timeIntervalSince(start) >= 0.3)
        #expect(Set(rig.fallback) == [.fileSystemOff, .checkFailed, .epochChange])
        #expect(rig.wakeCount == 4)
        rig.hub.report(opened)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(rig.wakeCount == 4, "a state event never wakes the app")
    }

    @Test func anAppThatShowsTheEventNeedsNoFallbackAndNoWake() async {
        let rig = Rig(timeout: 0.3)
        Self.subscribeApp(rig.hub, visible: true)
        rig.hub.report(off)
        try? await Task.sleep(for: .milliseconds(600))
        #expect(rig.fallback.isEmpty && rig.wakeCount == 0)
    }

    @Test func anAppThatCannotShowItGivesTheFallbackAtOnce() async {
        let rig = Rig(timeout: 30)
        Self.subscribeApp(rig.hub, visible: false)
        rig.hub.report(off)
        #expect(await eventually { rig.fallback == [.fileSystemOff] })
    }

    @Test func aSilentAppGetsTheFallbackAfterTheWait() async {
        let rig = Rig(timeout: 0.2)
        Self.subscribeApp(rig.hub, visible: nil)
        rig.hub.report(off)
        #expect(await eventually { rig.fallback == [.fileSystemOff] })
        #expect(rig.wakeCount == 0)
    }

    @Test func aWokenAppGetsTheEventWithAfter() async {
        let rig = Rig(timeout: 5) { hub in Self.subscribeApp(hub, after: 0, visible: true) }
        rig.hub.report(off)
        #expect(await eventually { rig.wakeCount == 1 && rig.hub.app.isSubscribed })
        try? await Task.sleep(for: .milliseconds(200))
        #expect(rig.fallback.isEmpty)
    }

    @Test func aSubscribedCLIIsNotTheApp() async {
        let rig = Rig(timeout: 0.1)
        let id = Collector().subscribe(to: rig.hub, role: .cli)
        #expect(!rig.hub.app.isSubscribed)
        if let id { rig.hub.unsubscribe(id) }
        Self.subscribeApp(rig.hub, visible: true)
        #expect(rig.hub.app.isSubscribed)
    }

    @Test func aLateOrUnknownAnswerDoesNothing() async {
        let rig = Rig(timeout: 0.1)
        rig.hub.app.answer(12345, visible: true)
        rig.hub.report(off)
        #expect(await eventually { rig.fallback == [.fileSystemOff] })
        rig.hub.app.answer(1, visible: false)
        #expect(rig.fallback == [.fileSystemOff])
    }
}
