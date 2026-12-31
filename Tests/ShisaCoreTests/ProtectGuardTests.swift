import Darwin
import Foundation
import Testing
@testable import ShisaCore

@Suite struct ProtectGuardTests {
    @Test func protectRefusesAFileWithAnotherHardLinkAndLeavesItsContent() throws {
        let fixture = try VaultFixture()
        let other = fixture.home.url.appending(path: "other")
        #expect(link(fixture.target.path(percentEncoded: false), other.path(percentEncoded: false)) == 0)
        #expect(throws: VaultStoreError.hardLinked("~/.aws/credentials")) { try fixture.store().protect(fixture.target) }
        #expect(throws: VaultStoreError.hardLinked("~/.aws/credentials")) { try fixture.store().checkProtectable(fixture.target) }
        #expect(try Data(contentsOf: other) == fixture.content)
    }

    @Test func protectWithAnExpectedStampRefusesAFileThatChangedSince() throws {
        let fixture = try VaultFixture()
        let stamp = try #require(FileStamp.of(fixture.target))
        var changed = stamp
        changed.changed += 1
        #expect(throws: VaultStoreError.fileChanged("~/.aws/credentials")) { try fixture.store().protect(fixture.target, expected: changed) }
        #expect(try Data(contentsOf: fixture.target) == fixture.content)
        #expect(try fixture.store().protect(fixture.target, expected: stamp).file.size == fixture.content.count)
    }

    @Test func checkProtectableRefusesAMissingOrLargeFile() throws {
        let fixture = try VaultFixture()
        #expect(throws: (any Error).self) { try fixture.store().checkProtectable(fixture.home.url.appending(path: "missing")) }
        let big = fixture.home.url.appending(path: "big")
        try writeFile(fakeContent(VaultStore.maxFileSize + 1), at: big)
        #expect(throws: VaultStoreError.tooLarge("~/big")) { try fixture.store().checkProtectable(big) }
        try fixture.store().checkProtectable(fixture.target)
    }
}

@Suite struct TimedUnlockTests {
    final class SlowUnlocker: Unlocker {
        let seconds: Double
        init(seconds: Double) { self.seconds = seconds }
        func unlock(_ request: ApprovalRequest) async -> UnlockOutcome {
            try? await Task.sleep(for: .seconds(seconds))
            return .refused(Task.isCancelled ? .cancelled : .denied)
        }
    }

    static let request = ApprovalRequest(files: [], reason: .update, requestedSeconds: 0, created: Date())

    @Test func countdownStartsWithThePromptAndStopsAtZero() throws {
        let timer = PromptCountdown(timeout: 10)
        #expect(timer.remaining(at: .now + .seconds(60)) == 10)
        timer.mark()
        let start = try #require(timer.time)
        #expect(timer.remaining(at: start + .milliseconds(2500)) == 7.5)
        #expect(timer.remaining(at: start + .seconds(11)) == 0)
    }

    @Test func timeInTheQueueDoesNotCountAgainstThePromptLimit() async {
        let serial = SerialUnlocker(SlowUnlocker(seconds: 0.3))
        let start = Date()
        async let first = TimedUnlock.run(serial, Self.request, timeout: 0.5, poll: .milliseconds(10))
        try? await Task.sleep(for: .milliseconds(50))
        async let second = TimedUnlock.run(serial, Self.request, timeout: 0.5, poll: .milliseconds(10))
        let results = await [first, second]
        #expect(Date().timeIntervalSince(start) >= 0.55, "the second request waited behind the first")
        for result in results {
            guard case .refused(.denied) = result else {
                Issue.record("expected the answer of the prompt, got \(result)")
                continue
            }
        }
    }

    @Test func aLateAnswerBeforeTheFirstPollStillTimesOut() async {
        let outcome = await TimedUnlock.run(SlowUnlocker(seconds: 0.05), Self.request, timeout: 0.01, poll: .seconds(1))
        guard case .refused(.timedOut) = outcome else {
            Issue.record("expected a timeout, got \(outcome)")
            return
        }
    }

    @Test func aPromptThatOutlastsItsLimitTimesOut() async {
        let outcome = await TimedUnlock.run(SerialUnlocker(SlowUnlocker(seconds: 5)), Self.request, timeout: 0.1, poll: .milliseconds(10))
        guard case .refused(.timedOut) = outcome else {
            Issue.record("expected a timeout, got \(outcome)")
            return
        }
    }
}
