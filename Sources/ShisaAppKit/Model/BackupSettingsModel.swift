import Foundation
import Observation
import ShisaClient
import ShisaCore

struct BackupFolderStatus: Sendable {
    let report: BackupReport
    let newest: URL?
    let newestDate: Date?

    init(_ report: BackupReport) {
        self.report = report
        newest = report.files.first.map { URL(filePath: $0) }
        newestDate = try? newest?.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    var folder: URL? { report.destination.map { URL(filePath: $0, directoryHint: .isDirectory) } }
}

@MainActor
@Observable
final class BackupSettingsModel {
    private(set) var status: BackupFolderStatus?
    private(set) var statusFailure: String?
    private(set) var actionFailure: String?
    private(set) var work: String?
    @ObservationIgnored private var reading: Task<Void, Never>?
    private let client: VaultClient

    init(client: VaultClient) { self.client = client }

    var isWorking: Bool { work != nil }

    func refresh() async {
        if let reading { return await reading.value }
        guard !isWorking else { return }
        let task = Task {
            defer { reading = nil }
            do {
                status = try await request { .status }
                statusFailure = nil
            } catch {
                statusFailure = ActionRunner.message(error)
            }
        }
        reading = task
        await task.value
    }

    func clearActionFailure() { actionFailure = nil }

    func enable(folder: URL, passphrase: String?) async -> Bool {
        await perform("Saving backup settings and making a backup…") {
            let encryption = try passphrase.map { try BackupEncryption.create(passphrase: $0) }
            return .enable(destination: folder.path, encryption: encryption)
        }
    }

    func saveNow() async { _ = await perform("Making a backup…") { .now } }

    func disable() async { _ = await perform("Turning off backups…") { .disable } }

    private func perform(_ label: String, action: @escaping @Sendable () throws -> BackupAction) async -> Bool {
        guard !isWorking else { return false }
        work = label
        actionFailure = nil
        defer { work = nil }
        await reading?.value
        do {
            status = try await request(action)
            statusFailure = nil
            return true
        } catch {
            actionFailure = ActionRunner.message(error)
            return false
        }
    }

    private func request(_ action: @escaping @Sendable () throws -> BackupAction) async throws -> BackupFolderStatus {
        try await OffMain.run { [client] in
            try BackupFolderStatus(client.backup(action()))
        }
    }
}
