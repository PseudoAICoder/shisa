import Foundation
import Testing
@testable import ShisaCore

@Suite struct IntakeQueueTests {
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    func file(_ name: String, folder: String = "~/.aws", size: Int64 = 1) -> IntakeFile {
        IntakeFile(path: "\(folder)/\(name)", folder: folder, stamp: FileStamp(size: size, modified: 1, inode: 7))
    }

    func later(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    @Test func aBurstIsOneBatchAfterTheGatherTime() {
        var queue = IntakeQueue()
        #expect(queue.nextAsk() == nil && queue.startBatch(now: start) == nil)
        queue.offer(file("a"), now: start)
        queue.offer(file("b"), now: later(1))
        #expect(queue.nextAsk() == later(IntakeLimit.gatherSeconds))
        #expect(queue.startBatch(now: later(1)) == nil, "the burst is still gathered")
        #expect(queue.startBatch(now: later(2))?.map(\.path) == ["~/.aws/a", "~/.aws/b"])
        #expect(queue.skips.map(\.reason) == [.awaitingApproval, .awaitingApproval])
    }

    @Test func onePromptAtATimeAndOneFolderPerPrompt() {
        var queue = IntakeQueue()
        queue.offer(file("a"), now: start)
        queue.offer(file("k", folder: "~/.kube"), now: later(1))
        #expect(queue.startBatch(now: later(10))?.map(\.path) == ["~/.aws/a"])
        queue.offer(file("b"), now: later(11))
        #expect(queue.nextAsk() == nil && queue.startBatch(now: later(20)) == nil, "a prompt is on screen")
        #expect(queue.offer(file("a"), now: later(11)) == .asking)
        queue.approved()
        #expect(queue.startBatch(now: later(20))?.map(\.path) == ["~/.kube/k"])
        queue.approved()
        #expect(queue.startBatch(now: later(20))?.map(\.path) == ["~/.aws/b"])
    }

    @Test func aRefusedContentIsNotAskedAgainUntilItChanges() {
        var queue = IntakeQueue()
        queue.offer(file("a"), now: start)
        _ = queue.startBatch(now: later(5))
        queue.refused(now: later(5))
        #expect(queue.offer(file("a"), now: later(500)) == .refused)
        #expect(queue.nextAsk() == nil)
        #expect(queue.skips == [FolderSkip(path: "~/.aws/a", reason: .refused, detail: "")])
        #expect(queue.offer(file("a", size: 2), now: later(500)) == .queued)
    }

    @Test func refusalsInARowDoubleTheFoldersWaitUpToTheLimit() {
        var queue = IntakeQueue()
        var now = start
        var waits: [TimeInterval] = []
        for round in 1...7 {
            queue.offer(file("f\(round)"), now: now)
            let ask = queue.nextAsk()!
            waits.append(ask.timeIntervalSince(now))
            now = ask
            #expect(queue.startBatch(now: now)?.count == 1)
            queue.refused(now: now)
        }
        #expect(waits == [2, 60, 120, 240, 480, 900, 900])
        queue.offer(file("k", folder: "~/.kube"), now: now)
        #expect(queue.nextAsk() == now.addingTimeInterval(2), "another folder does not wait")
    }

    @Test func newFilesDuringTheWaitGetOnePromptAfterIt() {
        var queue = IntakeQueue()
        queue.offer(file("a"), now: start)
        _ = queue.startBatch(now: later(2))
        queue.refused(now: later(2))
        for (index, name) in ["b", "c", "d"].enumerated() { queue.offer(file(name), now: later(10 + Double(index))) }
        #expect(queue.startBatch(now: later(61)) == nil)
        #expect(queue.startBatch(now: later(62))?.map(\.path) == ["~/.aws/b", "~/.aws/c", "~/.aws/d"])
        queue.approved()
        queue.offer(file("e"), now: later(100))
        #expect(queue.nextAsk() == later(102), "an approval ends the wait")
    }

    @Test func forgettingAndDroppingClearTheQueue() {
        var queue = IntakeQueue()
        queue.offer(file("a"), now: start)
        queue.offer(file("b"), now: start)
        queue.forget { $0 == "~/.aws/a" }
        #expect(queue.startBatch(now: later(2))?.map(\.path) == ["~/.aws/b"])
        queue.dropped()
        #expect(queue.nextAsk() == nil && queue.skips.isEmpty)
    }

    @Test func coolOffTimes() {
        #expect(IntakeLimit.coolOff(refusals: 0) == 0)
        #expect(IntakeLimit.coolOff(refusals: 1) == 60)
        #expect(IntakeLimit.coolOff(refusals: 100) == 900)
    }
}
