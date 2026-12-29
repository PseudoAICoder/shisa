import Foundation
import Observation
import ShisaClient
import ShisaCore

struct BackupFolderStatus: Sendable {
    let report: BackupReport
    let newest: URL?
    let newestDate: Date?
    let upload: BackupUpload?

    init(_ report: BackupReport) {
        self.report = report
        newest = report.files.first.map { URL(filePath: $0) }
        upload = newest.flatMap(BackupUpload.check)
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
    private(set) var skippedManualBackup = false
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

    func clearActionFeedback() {
        actionFailure = nil
        skippedManualBackup = false
    }

    func enable(folder: URL, recoveryKey: String?, policy: BackupPolicy = .init()) async -> Bool {
        await perform("Making the first backup in this folder…") {
            let verification = try recoveryKey.map { try RecoveryKey.parse($0).publicKeys }
            return .enable(destination: folder.path, verification: verification, policy: policy)
        }
    }

    func configure(_ policy: BackupPolicy) async -> Bool {
        await perform("Saving backup settings…") { .configure(policy: policy) }
    }

    func saveNow() async {
        await perform("Checking for changes to back up…", reportsSkip: true) { .now }
    }

    func disable() async { _ = await perform("Turning off backups…") { .disable } }

    @discardableResult
    private func perform(_ label: String, reportsSkip: Bool = false,
                         action: @escaping @Sendable () throws -> BackupAction) async -> Bool {
        guard !isWorking else { return false }
        work = label
        clearActionFeedback()
        defer { work = nil }
        await reading?.value
        do {
            let result = try await request(action)
            status = result
            skippedManualBackup = reportsSkip && result.report.skipped
            statusFailure = nil
            return true
        } catch {
            actionFailure = (error as? RecoveryKeyError).map { $0.description } ?? ActionRunner.message(error)
            return false
        }
    }

    private func request(_ action: @escaping @Sendable () throws -> BackupAction) async throws -> BackupFolderStatus {
        try await OffMain.run { [client] in
            try BackupFolderStatus(client.backup(action()))
        }
    }
}

@MainActor
struct BackupCloudSuggestion {
    let parent: URL
    let displayPath: String
    var folder: URL { parent.appending(path: "Shisa Backups", directoryHint: .isDirectory) }

    init?(platform: any AppPlatform, documents: URL = .documentsDirectory) {
        if platform.isInICloudDrive(documents) {
            parent = documents
            displayPath = "Documents/Shisa Backups"
        } else if let root = platform.iCloudDriveFolder {
            parent = root
            displayPath = "iCloud Drive/Shisa Backups"
        } else {
            return nil
        }
    }

    func prepare(using platform: any AppPlatform) throws {
        guard platform.isInICloudDrive(parent) else { throw CocoaError(.fileNoSuchFile) }
        if FileManager.default.fileExists(atPath: folder.path) {
            let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { throw CocoaError(.fileWriteFileExists) }
        } else {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
    }
}
