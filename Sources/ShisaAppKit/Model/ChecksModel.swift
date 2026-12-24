import Foundation
import Observation
import ShisaClient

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
}
