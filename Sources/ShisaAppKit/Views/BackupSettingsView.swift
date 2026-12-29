import AppKit
import SwiftUI

struct BackupSettingsView: View {
    let model: BackupSettingsModel
    let platform: any AppPlatform

    @State private var isEditing = false
    @State private var confirmsTurnOff = false

    var body: some View {
        Section("Vault backups") {
            if let status = model.status, let folder = status.folder, !isEditing {
                statusRows(status, folder: folder)
            } else if model.status != nil {
                BackupSetupView(model: model, platform: platform, folder: model.status?.folder,
                                cancelTitle: isEditing ? "Cancel" : nil, cancel: closeEditor, saved: closeEditor)
            } else if model.statusFailure == nil {
                BackupProgress(text: "Loading backup settings…")
            }
            BackupFeedback(model: model)
            BackupRecoveryInstructions()
        }
        .task {
            repeat {
                await model.refresh()
            } while (try? await Task.sleep(for: .seconds(30))) != nil
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refresh() }
        }
    }

    @ViewBuilder private func statusRows(_ status: BackupFolderStatus, folder: URL) -> some View {
        let usesICloudDrive = status.upload != nil || platform.isInICloudDrive(folder)
        LabeledContent("Destination") { BackupPathText(folder: folder) }
        LabeledContent("Protection", value: "Entire backup encrypted")
        LabeledContent("Newest backup in this folder") {
            VStack(alignment: .trailing, spacing: 4) {
                if let date = status.newestDate {
                    Text(date.formatted(date: .abbreviated, time: .shortened))
                } else {
                    Text(status.newest == nil ? "No backup found" : "Date unavailable")
                }
                if usesICloudDrive, let newest = status.newest {
                    Button("Check Upload in Finder") { platform.reveal(newest) }
                }
            }
        }
        if usesICloudDrive {
            Text(status.upload?.rawValue ?? "This date is for the copy on this Mac. Check the upload status in Finder.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        Text("Keep the vault recovery key separate from the backups. You need it to restore your files.")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        HStack {
            Button("Show in Finder") { platform.open(folder) }
            Spacer()
            Button("Back Up Now") { Task { await model.saveNow() } }
                .buttonStyle(.borderedProminent)
                .disabled(model.isWorking)
        }
        HStack {
            Button("Change Folder…") {
                model.clearActionFailure()
                isEditing = true
            }
            Spacer()
            Button("Turn Off Backups…") { confirmsTurnOff = true }
                .confirmationDialog("Turn off vault backups?", isPresented: $confirmsTurnOff, titleVisibility: .visible) {
                    Button("Turn Off Backups", role: .destructive) { Task { await model.disable() } }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Shisa keeps existing backup files.")
                }
        }
        .disabled(model.isWorking)
    }

    private func closeEditor() {
        model.clearActionFailure()
        isEditing = false
    }
}

struct BackupWizardStep: View {
    let model: BackupSettingsModel
    let platform: any AppPlatform
    let complete: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let folder = model.status?.folder {
                    Text("Automatic vault backups are on.")
                    LabeledContent("Destination") { BackupPathText(folder: folder) }
                    Button("Continue", action: complete).keyboardShortcut(.defaultAction)
                } else {
                    BackupSetupView(model: model, platform: platform, folder: nil, offersKeyCheck: false, cancelTitle: "Set Up Later",
                                    cancel: complete, saved: complete)
                }
                BackupFeedback(model: model)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await model.refresh() }
    }
}

private struct BackupSetupView: View {
    let model: BackupSettingsModel
    let platform: any AppPlatform
    let offersKeyCheck: Bool
    let isEditing: Bool
    let cancelTitle: String?
    let cancel: () -> Void
    let saved: () -> Void

    @State private var folder: URL?
    @State private var iCloudDrive: URL?
    @State private var recoveryKey = ""
    @State private var verifiesRecoveryKey = false
    @State private var isChoosingFolder = false

    init(model: BackupSettingsModel, platform: any AppPlatform, folder: URL?, offersKeyCheck: Bool = true, cancelTitle: String?,
         cancel: @escaping () -> Void, saved: @escaping () -> Void) {
        self.model = model
        self.platform = platform
        self.offersKeyCheck = offersKeyCheck
        self.isEditing = folder != nil
        self.cancelTitle = cancelTitle
        self.cancel = cancel
        self.saved = saved
        _folder = State(initialValue: folder)
    }

    var body: some View {
        Group {
            Text("Shisa encrypts the entire backup. Keep your vault recovery key in a separate place. You need it to restore your files.")
                .fixedSize(horizontal: false, vertical: true)
            LabeledContent("Destination") {
                if let folder { BackupPathText(folder: folder) }
                else { Text("Choose a folder").foregroundStyle(.secondary) }
            }
            HStack {
                if let iCloudDrive {
                    Button("Choose iCloud Drive Folder…") { choose(startingAt: iCloudDrive) }
                } else {
                    Button("Open iCloud Settings", action: platform.openICloudSettings)
                }
                Button("Choose Another Folder…") { choose(startingAt: folder) }
            }
            Text(iCloudDrive == nil
                 ? "To use iCloud Drive, turn on Sync this Mac in iCloud settings. You can also choose a folder on an external drive."
                 : "In iCloud Drive, select or create a folder such as Shisa Backups. macOS uploads the backup files.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if offersKeyCheck {
                Toggle("Check that my recovery key matches this vault", isOn: $verifiesRecoveryKey)
                    .onChange(of: verifiesRecoveryKey) { _, verifies in
                        if !verifies { recoveryKey = "" }
                    }
                if verifiesRecoveryKey {
                    SecureField("Recovery key", text: $recoveryKey)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .writingToolsBehavior(.disabled)
                }
            }
            HStack {
                Spacer()
                if let cancelTitle {
                    Button(cancelTitle) {
                        model.clearActionFailure()
                        cancel()
                    }
                }
                Button(isEditing ? "Save and Back Up Now" : "Turn On and Back Up Now", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(folder == nil || (verifiesRecoveryKey && recoveryKey.isEmpty))
            }
        }
        .disabled(model.isWorking || isChoosingFolder)
        .onAppear { iCloudDrive = platform.iCloudDriveFolder }
        .onDisappear { recoveryKey = "" }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            iCloudDrive = platform.iCloudDriveFolder
        }
    }

    private func choose(startingAt start: URL?) {
        isChoosingFolder = true
        Task {
            defer { isChoosingFolder = false }
            if let selected = await platform.chooseBackupFolder(startingAt: start) {
                model.clearActionFailure()
                folder = selected
            }
        }
    }

    private func save() {
        guard let folder, !model.isWorking else { return }
        let secret = verifiesRecoveryKey ? recoveryKey : nil
        recoveryKey = ""
        Task {
            if await model.enable(folder: folder, recoveryKey: secret) { saved() }
        }
    }
}

private struct BackupFeedback: View {
    let model: BackupSettingsModel

    var body: some View {
        if let work = model.work { BackupProgress(text: work) }
        if let failure = model.actionFailure ?? model.status?.report.failure {
            Text(failure).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        if let failure = model.statusFailure {
            Text(failure).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Refresh Backup Status") { Task { await model.refresh() } }
                .disabled(model.isWorking)
        }
    }
}

private struct BackupProgress: View {
    let text: String

    var body: some View {
        HStack {
            ProgressView().controlSize(.small)
            Text(text)
        }
    }
}

private struct BackupPathText: View {
    let folder: URL

    var body: some View {
        Text((folder.path as NSString).abbreviatingWithTildeInPath)
            .multilineTextAlignment(.trailing)
            .textSelection(.enabled)
    }
}

struct BackupRecoveryInstructions: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("To restore a backup, run this command in Terminal. Replace FILE with the backup path. Shisa writes unencrypted files to a new folder outside the vault.")
                .fixedSize(horizontal: false, vertical: true)
            Text("shisa backup restore FILE --output ~/Recovered")
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }
}
