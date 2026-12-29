import AppKit
import SwiftUI

struct BackupSettingsView: View {
    let model: BackupSettingsModel
    let platform: any AppPlatform

    @State private var iCloudDrive: URL?
    @State private var isEditing = false
    @State private var confirmsTurnOff = false

    var body: some View {
        Section("Vault backups") {
            if let status = model.status {
                if let folder = status.folder, !isEditing {
                    statusRows(status, folder: folder)
                } else {
                    BackupSetupView(model: model, platform: platform, iCloudDrive: iCloudDrive,
                                    folder: status.folder, protection: status.folder.map { _ in .init(encrypted: status.report.encrypted) }) {
                        model.clearActionFailure()
                        isEditing = false
                    }
                }
            } else if model.statusFailure == nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Loading backup settings…")
                }
            }

            if let work = model.work {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(work)
                }
            }
            if let failure = model.actionFailure ?? model.status?.report.failure {
                Text(failure).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let failure = model.statusFailure {
                Text(failure).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Refresh Backup Status") { Task { await model.refresh() } }
                    .disabled(model.isWorking)
            }
        }
        .task {
            iCloudDrive = platform.iCloudDriveFolder
            repeat {
                await model.refresh()
            } while (try? await Task.sleep(for: .seconds(30))) != nil
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            iCloudDrive = platform.iCloudDriveFolder
            Task { await model.refresh() }
        }
    }

    @ViewBuilder private func statusRows(_ status: BackupFolderStatus, folder: URL) -> some View {
        LabeledContent("Destination") { BackupPathText(folder: folder) }
        LabeledContent("Protection", value: BackupProtection(encrypted: status.report.encrypted).title)
        LabeledContent("Newest backup in this folder") {
            VStack(alignment: .trailing, spacing: 4) {
                if let date = status.newestDate {
                    Text(date.formatted(date: .abbreviated, time: .shortened))
                } else {
                    Text(status.newest == nil ? "No backup found" : "Date unavailable")
                }
                if let newest = status.newest, platform.isInICloudDrive(folder) {
                    Button("Check upload in Finder") { platform.reveal(newest) }
                }
            }
        }
        HStack {
            Button("Show in Finder") { platform.open(folder) }
            Spacer()
            Button("Back Up Now") { Task { await model.saveNow() } }
                .buttonStyle(.borderedProminent)
                .disabled(model.isWorking)
        }
        HStack {
            Button("Change Folder or Protection…") {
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
}

private enum BackupProtection: CaseIterable {
    case contents
    case entire

    init(encrypted: Bool) { self = encrypted ? .entire : .contents }

    var title: String {
        switch self {
        case .contents: "File contents only"
        case .entire: "Entire backup"
        }
    }

    var detail: String {
        switch self {
        case .contents:
            "Keeps the vault encryption. File names, paths, groups, and dates stay visible. You need the vault recovery key to recover files."
        case .entire:
            "Also hides file names, paths, groups, and dates inside the backup. The backup file’s name, size, and date stay visible. You need both the backup passphrase and the vault recovery key to recover files."
        }
    }
}

private struct BackupSetupView: View {
    let model: BackupSettingsModel
    let platform: any AppPlatform
    let iCloudDrive: URL?
    let isEditing: Bool
    let close: () -> Void

    @State private var folder: URL?
    @State private var protection: BackupProtection?
    @State private var passphrase = ""
    @State private var confirmation = ""

    init(model: BackupSettingsModel, platform: any AppPlatform, iCloudDrive: URL?, folder: URL?,
         protection: BackupProtection?, close: @escaping () -> Void) {
        self.model = model
        self.platform = platform
        self.iCloudDrive = iCloudDrive
        self.isEditing = folder != nil
        self.close = close
        _folder = State(initialValue: folder)
        _protection = State(initialValue: protection)
    }

    private var canSave: Bool {
        guard folder != nil, let protection else { return false }
        return protection == .contents || (!passphrase.isEmpty && passphrase == confirmation)
    }

    var body: some View {
        Group {
            LabeledContent("Destination") {
                if let folder { BackupPathText(folder: folder) }
                else { Text("Choose a folder").foregroundStyle(.secondary) }
            }
            HStack {
                if let iCloudDrive {
                    Button("iCloud Drive…") { choose(startingAt: iCloudDrive) }
                } else {
                    Button("Open iCloud Settings", action: platform.openICloudSettings)
                }
                Button("Choose Another Folder…") { choose(startingAt: folder) }
            }
            VStack(alignment: .leading, spacing: 10) {
                Text("Protection").font(.headline)
                ForEach(BackupProtection.allCases, id: \.self) { choice in
                    protectionChoice(choice)
                }
            }
            if protection == .entire {
                SecureField("Backup passphrase", text: $passphrase)
                SecureField("Confirm passphrase", text: $confirmation)
                if isEditing {
                    Text("Keep the passphrases for earlier backups.").foregroundStyle(.secondary)
                }
                if !confirmation.isEmpty, passphrase != confirmation {
                    Text("The passphrases must match.").foregroundStyle(.red)
                }
            }
            HStack {
                Spacer()
                if isEditing { Button("Cancel", action: close) }
                Button(saveTitle, action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
            }
        }
        .disabled(model.isWorking)
    }

    private var saveTitle: String {
        if model.actionFailure != nil { return "Try Again" }
        return isEditing ? "Save Changes and Back Up Now" : "Turn On and Back Up Now"
    }

    private func protectionChoice(_ choice: BackupProtection) -> some View {
        let selected = protection == choice
        return Button {
            protection = choice
            if choice == .contents { clearPassphrases() }
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(choice.title)
                    if choice == .entire, let folder, platform.isInICloudDrive(folder) {
                        Text("Recommended for iCloud Drive").font(.callout).foregroundStyle(.secondary)
                    }
                    Text(choice.detail).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func choose(startingAt start: URL?) {
        Task {
            if let selected = await platform.chooseBackupFolder(startingAt: start) { folder = selected }
        }
    }

    private func save() {
        guard canSave, let folder else { return }
        let secret = protection == .entire ? passphrase : nil
        clearPassphrases()
        Task {
            if await model.enable(folder: folder, passphrase: secret) { close() }
        }
    }

    private func clearPassphrases() {
        passphrase = ""
        confirmation = ""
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
