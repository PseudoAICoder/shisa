import Foundation
import ShisaClient
import ShisaCore
import Synchronization
import Testing
@testable import ShisaAppKit

@MainActor
@Suite struct ActionTests {
    @Test func lockNowSendsTheCommandOfTheCLI() async {
        let fixture = Fixture()
        await fixture.core.lockNow()
        #expect(fixture.daemon.changes == [.lock])
        #expect(fixture.core.actions.outcome?.failed == false)
    }

    @Test func anErrorIsShownInTheWordsOfTheDaemon() async {
        let runner = ActionRunner()
        await runner.run(.lockNow, "Lock Now") { throw ClientError.failure("the vault is closed") }
        #expect(runner.outcome == ActionOutcome(action: .lockNow, title: "Lock Now", lines: ["the vault is closed"], failed: true))
    }

    @Test func aGoodResultClosesByItselfAndAFailureStays() async {
        let waits = Mutex([Duration]())
        let runner = ActionRunner(wait: { time in waits.withLock { $0.append(time) } })
        #expect(await runner.run(.lockNow, "Lock Now") { ["All approvals ended."] })
        await wait { runner.outcome == nil }
        #expect(runner.outcome == nil)
        #expect(waits.withLock { $0 } == [.seconds(5)])
        await runner.run(.lockNow, "Lock Now") { throw ClientError.failure("the vault is closed") }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(runner.outcome?.failed == true)
        #expect(waits.withLock { $0.count } == 1)
    }

    @Test func aResultStaysWhileThePointerIsOnIt() async {
        let runner = ActionRunner(wait: { _ in try await Task.sleep(for: .milliseconds(30)) })
        await runner.run(.lockNow, "Lock Now") { ["done", "more"] }
        runner.isOutcomePointedAt = true
        #expect(runner.outcome?.showTime == .seconds(7))
        try? await Task.sleep(for: .milliseconds(150))
        #expect(runner.outcome != nil)
        runner.isOutcomePointedAt = false
        await wait { runner.outcome == nil }
        #expect(runner.outcome == nil)
    }

    @Test func onlyOneActionRunsAtATime() async {
        let runner = ActionRunner(), started = DispatchSemaphore(value: 0), end = DispatchSemaphore(value: 0)
        let first = Task {
            await runner.run(.deleteFile, "Delete") {
                started.signal()
                end.wait()
                return ["done"]
            }
        }
        await wait { runner.isBusy }
        #expect(await !runner.run(.deleteFile, "Second") { [] })
        end.signal()
        #expect(await first.value)
        #expect(runner.outcome?.lines == ["done"])
    }

    @Test func theAppKeepsItsPlaceDuringAnAction() async {
        let fixture = Fixture(), end = DispatchSemaphore(value: 0)
        let core = fixture.core
        #expect(core.canGiveItsPlace)
        let action = Task { await core.actions.run(.deleteFile, "Delete") { end.wait(); return [] } }
        await wait { core.actions.isBusy }
        #expect(!core.canGiveItsPlace)
        end.signal()
        _ = await action.value
        #expect(core.canGiveItsPlace)
        await core.uninstall.removeProtection()
        #expect(!core.canGiveItsPlace)
        core.uninstall.startOver()
        #expect(core.canGiveItsPlace)
    }

    @Test func theAppKeepsItsPlaceWhileItHasTheRecoveryKey() async {
        let fixture = Fixture(FakeDaemon { _ in .initialized(recoveryKey: Sample.key) })
        await fixture.setup.keyFlow.create(again: false)
        #expect(!fixture.core.canGiveItsPlace)
        fixture.setup.keyFlow.abandon()
        #expect(fixture.core.canGiveItsPlace)
    }

    @Test func targetsThatWaitAreNotLost() {
        let click = OpenTarget.window(.overview, check: "mount")
        var queue = OpenTargetQueue()
        queue.add(click)
        queue.addFirst(.window(.overview))
        queue.add(click)
        #expect(queue.takeAll() == [.window(.overview), click])
        #expect(queue.targets.isEmpty)
        queue.add(click)
        queue.addFirst(click)
        #expect(queue.targets == [click])
    }

    @Test func aFailedCheckIsHighlighted() {
        let fixture = Fixture()
        fixture.core.show(.overview, check: "mount")
        #expect(fixture.core.highlightedCheck == .mount)
        fixture.core.show(.activity)
        #expect(fixture.core.highlightedCheck == nil)
    }
}

@MainActor
@Suite struct UpdateModelTests {
    @Test func anUpdateWaitsWhileThereIsAReason() async {
        let fixture = Fixture()
        let reasons = Mutex([["a file is open"], ["a file is open"], []]), pauses = Mutex(0)
        let updates = UpdateModel(preferences: fixture.preferences, readLastCheck: { nil }, readHoldReasons: { reasons.withLock { $0.removeFirst() } },
                                  wait: { _ in pauses.withLock { $0 += 1 } })
        await updates.waitUntilFree()
        #expect(pauses.withLock { $0 } == 2)
        #expect(updates.waitsFor.isEmpty)
    }

    @Test func cancelingAnInstallClearsTheWaitReason() async {
        let fixture = Fixture()
        let reads = Mutex(0)
        let updates = UpdateModel(preferences: fixture.preferences, readLastCheck: { nil }, readHoldReasons: {
            reads.withLock {
                $0 += 1
                return $0 == 1 ? ["a file is open"] : []
            }
        }, wait: { _ in withUnsafeCurrentTask { $0?.cancel() } })
        await Task { await updates.waitUntilFree() }.value
        #expect(reads.withLock { $0 } == 1)
        #expect(updates.waitsFor.isEmpty)
    }

    @Test func theRecoveryKeyAndTheDaemonHoldAnUpdate() {
        let fixture = Fixture()
        var holds = true
        let updates = UpdateModel(preferences: fixture.preferences, holdsKey: { holds }, readLastCheck: { nil }, readHoldReasons: { [] })
        let state = AppState(report: .sample(hold: ["a file is open"]))
        #expect(updates.reasonsToWait(state).count == 2)
        holds = false
        #expect(updates.reasonsToWait(state) == ["a file is open"])
    }

    @Test func theLastResultStays() {
        let fixture = Fixture()
        fixture.core.updates.finishedCheck("Shisa is up to date")
        #expect(UpdateModel(preferences: fixture.preferences, readLastCheck: { nil }).result == "Shisa is up to date")
    }
}

@MainActor
@Suite struct UninstallModelTests {
    let client = FakeDaemon().client()

    @Test func theRootPartComesOnlyAfterTheUserPart() async {
        let rootRuns = Mutex(0)
        let model = UninstallModel(client: client, userPart: { _ in throw ClientError.failure("cancelled") }, rootPart: {
            rootRuns.withLock { $0 += 1 }
            return .finished
        })
        await model.removeApp()
        await model.removeProtection()
        #expect(model.phase == .stopped("cancelled"))
        await model.removeApp()
        #expect(rootRuns.withLock { $0 } == 0)
    }

    @Test func aClosedPasswordDialogCanBeTriedAgain() async {
        var results: [RootPartResult] = [.cancelled, .finished]
        let model = UninstallModel(client: client, userPart: { $0("Unprotected ~/a") }, rootPart: { results.removeFirst() })
        await model.removeProtection()
        #expect(model.lines == ["Unprotected ~/a"])
        #expect(model.phase == .readyForRoot)
        await model.removeApp()
        #expect(model.canClose)
        await model.removeApp()
        #expect(model.phase == .finished)
    }

    @Test func aVaultThatChangedAfterTheFirstStepKeepsTheApp() async {
        let isRestored = Mutex(true), rootRuns = Mutex(0)
        let model = UninstallModel(client: client, userPart: { _ in }, nothingNeedsTheApp: { isRestored.withLock { $0 } }, rootPart: {
            rootRuns.withLock { $0 += 1 }
            return .finished
        })
        await model.removeProtection()
        isRestored.withLock { $0 = false }
        await model.removeApp()
        #expect(model.phase == .stopped(UninstallModel.changedText))
        #expect(rootRuns.withLock { $0 } == 0)
        isRestored.withLock { $0 = true }
        await model.removeProtection()
        await model.removeApp()
        #expect(model.phase == .finished)
    }

    @Test func laterStartsWithTheFirstStepAgain() async {
        let userRuns = Mutex(0)
        let model = UninstallModel(client: client, userPart: { _ in userRuns.withLock { $0 += 1 } }, rootPart: { .cancelled })
        await model.removeProtection()
        model.startOver()
        #expect(model.phase == .explain && model.lines.isEmpty)
        await model.removeApp()
        #expect(model.phase == .explain)
        await model.removeProtection()
        #expect(model.phase == .readyForRoot)
        #expect(userRuns.withLock { $0 } == 2)
    }
}

@MainActor
@Suite struct ChecksModelTests {
    @Test func systemActivityRefreshesTheReportOncePerBatch() async {
        let reads = Mutex(0)
        let checks = ChecksModel {
            let count = reads.withLock { count in
                count += 1
                return count
            }
            return DoctorReport(checks: [DoctorCheck(.mount, status: count == 1 ? .fail : .pass, detail: "test")])
        }
        func entry(_ event: AuditEvent) -> AuditEntry {
            AuditEntry(line: Data("{\"event\":\"\(event.rawValue)\"}".utf8))
        }

        await checks.run()
        #expect(checks.report?.checks.first?.status == .fail)
        await checks.refresh(after: [entry(.openServed), entry(.approved)])
        #expect(reads.withLock { $0 } == 1)

        await checks.refresh(after: [entry(.volumeMount), entry(.moduleTurnedOn), entry(.openServed)])
        #expect(reads.withLock { $0 } == 2)
        #expect(checks.report?.checks.first?.status == .pass)
    }
}

@MainActor
@Suite struct ActivityModelTests {
    @Test func backupFailuresAppearInTheFailedFilter() {
        let entry = AuditEntry(line: Data(#"{"event":"backup_failed","source":"scheduled"}"#.utf8))
        let row = ActivityRow(id: 0, entry: entry)
        #expect(row.event == "Backup failed")
        #expect(row.symbol != nil)
        #expect(AuditFilter(result: .failed).accepts(entry))
    }

    func write(_ lines: [String], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old = (try? Data(contentsOf: url)) ?? Data()
        try (old + Data((lines.joined(separator: "\n") + "\n").utf8)).write(to: url)
    }

    @Test func itShowsTheNewestFirstAndFollowsTheLog() async throws {
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "shisa-activity-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: home) }
        let log = VaultPaths(home: home).auditLog
        try write([#"{"ts":"2026-12-19T08:00:00Z","event":"daemon_start"}"#, #"{"ts":"2026-12-19T08:01:00Z","event":"denied","file":"~/a","result":"refused"}"#], to: log)
        let activity = ActivityModel(client: FakeDaemon().client(home: home))
        await activity.load()
        #expect(activity.rows.map(\.event) == ["Denied", "Daemon start"])
        let handle = try FileHandle(forWritingTo: log)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((#"{"ts":"2026-12-19T08:02:00Z","event":"open_served","file":"~/a"}"# + "\n").utf8))
        try handle.close()
        await activity.follow()
        await activity.follow()
        #expect(activity.rows.map(\.event) == ["Open served", "Denied", "Daemon start"])
        activity.result = .refused
        await activity.load()
        #expect(activity.rows.map(\.event) == ["Denied"])
    }

    @Test func searchReadsBeyondTheRowLimitAndFiltersNewEntries() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "shisa-activity-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: home) }
        let log = VaultPaths(home: home).auditLog
        try write([
            #"{"event":"prompt","file":"~/keys/token"}"#,
            #"{"event":"lease_start","file":"~/keys/token"}"#,
            #"{"event":"grant_end","file":"~/opaque"}"#,
            #"{"event":"group_delete","group":"Production-old"}"#,
            #"{"event":"folder_watch","file":"~/former-folder","groups":["Production-old"]}"#,
        ] + Array(repeating: #"{"event":"lock"}"#, count: ActivityModel.limit), to: log)

        let activity = ActivityModel(client: FakeDaemon().client(home: home)) {
            AppState(items: [Sample.item("~/opaque", id: "opaque", groups: ["Production"])])
        }
        await activity.load()
        #expect(activity.rows.count == ActivityModel.limit)

        activity.search = "TOKEN"
        await activity.load()
        #expect(activity.rows.map(\.event) == ["Lease start", "Prompt"])
        #expect(activity.rows.map(\.symbol) == ["lock.open", "touchid"])

        activity.search = " production "
        await activity.load()
        #expect(activity.rows.map(\.event) == ["Folder watch", "Group delete", "Grant end"])
        #expect(activity.rows.last?.symbol == "lock")

        try write([#"{"event":"approved","file":"~/opaque"}"#, #"{"event":"approved","file":"~/unrelated"}"#], to: log)
        await activity.follow()
        #expect(activity.rows.map(\.event) == ["Approved", "Folder watch", "Group delete", "Grant end"])

        activity.result = .approved
        await activity.load()
        #expect(activity.rows.map(\.entry.file) == ["~/opaque"])
    }
}
