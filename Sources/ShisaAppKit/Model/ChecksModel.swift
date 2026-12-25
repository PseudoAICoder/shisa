import Foundation
import Observation
import ShisaClient
import ShisaCore

/// The last result of `shisa doctor`.
@MainActor
@Observable
public final class ChecksModel {
    public private(set) var report: DoctorReport?
    public private(set) var time: Date?
    public private(set) var isRunning = false

    @ObservationIgnored private let read: @Sendable () -> DoctorReport
    @ObservationIgnored private var task: Task<Void, Never>?

    public init(read: @escaping @Sendable () -> DoctorReport) {
        self.read = read
    }

    /// Runs the checks. A call while they run waits for the same run.
    public func run() async {
        if let task { return await task.value }
        isRunning = true
        let task = Task {
            let read = read
            report = await OffMain.value(read)
            time = Date()
            isRunning = false
            self.task = nil
        }
        self.task = task
        await task.value
    }

    func watchSystemActivity(in client: VaultClient) async {
        var follower = await OffMain.value { client.followLog() }
        guard !Task.isCancelled else { return }
        await run()
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            let current = follower
            let (entries, next) = await OffMain.value {
                var next = current
                let entries = next.next()
                return (entries, next)
            }
            follower = next
            await refresh(after: entries)
        }
    }

    func refresh(after entries: [AuditEntry]) async {
        guard !Task.isCancelled, entries.contains(where: { Self.affectsChecks($0.event) }) else { return }
        if let task { await task.value }
        guard !Task.isCancelled else { return }
        await run()
    }

    private static func affectsChecks(_ event: String?) -> Bool {
        switch event.flatMap(AuditEvent.init(rawValue:)) {
        case .daemonStart, .daemonStop, .volumeMount, .volumeLost, .mountFailed,
             .moduleOff, .moduleWrongCopy, .moduleTurnedOff, .moduleTurnedOn,
             .updateHoldWait, .updateHoldTimeout, .initialize, .integrityFailure, .epochChange:
            true
        default:
            false
        }
    }
}
