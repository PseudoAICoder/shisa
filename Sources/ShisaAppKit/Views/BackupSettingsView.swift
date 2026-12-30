import ShisaDial
import AppKit
import ShisaCore
import SwiftUI

struct BackupSettingsView: View {
    let model: BackupSettingsModel
    let platform: any AppPlatform

    @State private var showsDialog = false
    @State private var isEditing = false
    @State private var confirmsTurnOff = false
    @State private var policyDraft: BackupPolicy?

    var body: some View {
        Section("Backup") {
            if let status = model.status {
                let enabled = status.folder != nil
                LabeledContent {
                    Button(enabled ? "Manage backup…" : "Turn on backup") {
                        model.clearActionFeedback()
                        showsDialog = true
                    }
                } label: {
                    Text(enabled ? "Backup is enabled." : "Backup is not enabled.")
                    if model.statusFailure != nil || status.report.failure != nil {
                        Text("Check backup status.").foregroundStyle(.orange)
                    }
                }
            } else if model.statusFailure == nil {
                BackupProgress(text: "Loading backup settings…")
            } else {
                BackupFeedback(model: model)
            }
        }
        .sheet(isPresented: $showsDialog, onDismiss: {
            isEditing = false
            policyDraft = nil
            model.clearActionFeedback()
        }) {
            VStack(alignment: .leading, spacing: 14) {
                if let status = model.status, let folder = status.folder, !isEditing {
                    Text("Manage backup").font(.title2.bold())
                    BackupSheetContent {
                        statusRows(status, folder: folder)
                        BackupFeedback(model: model)
                        Divider()
                        policyEditor(savedPolicy: status.report.policy)
                        Divider()
                        BackupRecoveryInstructions()
                    }
                    HStack {
                        turnOffButton
                        Spacer()
                        let changes = policyDraft.flatMap { $0 == status.report.policy ? nil : $0 }
                        Button(changes == nil ? "Done" : "Save") {
                            guard let changes else {
                                showsDialog = false
                                return
                            }
                            Task {
                                if await model.configure(changes) {
                                    policyDraft = nil
                                    if model.status?.report.failure == nil { showsDialog = false }
                                }
                            }
                        }
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.isWorking)
                    }
                } else {
                    Text(isEditing ? "Change backup folder" : "Set up backup").font(.title2.bold())
                    BackupSheetContent {
                        BackupSetupView(model: model, platform: platform, folder: model.status?.folder,
                                        initialPolicy: model.status?.report.policy ?? .init(),
                                        cancelTitle: "Cancel", cancel: closeEditor, saved: closeEditor)
                        BackupFeedback(model: model)
                    }
                }
            }
            .padding(24)
            .frame(width: 510)
            .interactiveDismissDisabled(model.isWorking)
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
        BackupPanel {
            HStack {
                Text("Destination")
                Spacer()
                BackupPathText(folder: folder)
            }
            HStack {
                Button("Show in Finder") { platform.open(folder) }
                Spacer()
                Button("Change Folder…") {
                    model.clearActionFeedback()
                    isEditing = true
                }
                .disabled(model.isWorking)
            }
        }
        BackupPanel {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Newest backup in this folder")
                    Group {
                        if let date = status.newestDate {
                            Text(date.formatted(date: .abbreviated, time: .shortened))
                        } else {
                            Text(status.newest == nil ? "No backup found" : "Date unavailable")
                        }
                    }
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Back Up Now") { Task { await model.saveNow() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isWorking)
            }
            if usesICloudDrive {
                Text(status.upload?.rawValue ?? "This date is for the copy on this Mac. Check the upload status in Finder.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let newest = status.newest {
                    Button("Check Upload in Finder") { platform.reveal(newest) }
                }
            }
        }
        Text("Keep the vault recovery key separate from the backups. You need it to restore your files.")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var turnOffButton: some View {
        Button("Turn Off Backups…") { confirmsTurnOff = true }
            .confirmationDialog("Turn off vault backups?", isPresented: $confirmsTurnOff, titleVisibility: .visible) {
                Button("Turn Off Backups", role: .destructive) {
                    Task {
                        await model.disable()
                        if model.status?.folder == nil { showsDialog = false }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Shisa keeps existing backup files.")
            }
            .disabled(model.isWorking)
    }

    private func policyEditor(savedPolicy: BackupPolicy) -> some View {
        BackupPolicyControls(policy: Binding(
            get: { policyDraft ?? savedPolicy },
            set: { policyDraft = $0 == savedPolicy ? nil : $0 }
        ), savedPolicy: savedPolicy)
        .disabled(model.isWorking)
    }

    private func closeEditor() {
        model.clearActionFeedback()
        if isEditing { isEditing = false } else { showsDialog = false }
    }
}

private struct BackupPanel<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10, content: content)
            .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
            .padding(12)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
    }
}

private struct BackupSheetContent<Content: View>: View {
    private let focusInset: CGFloat = 6
    @State private var contentHeight: CGFloat = 360
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10, content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 3)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                .padding(focusInset)
        }
        .frame(height: min(contentHeight, 360) + 2 * focusInset)
        .padding(-focusInset)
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
    let cancelTitle: String
    let cancel: () -> Void
    let saved: () -> Void
    let initialPolicy: BackupPolicy

    @State private var policy: BackupPolicy
    @State private var folder: URL?
    @State private var cloudSuggestion: BackupCloudSuggestion?
    private enum Destination { case suggested, browseCloud, local }
    @State private var destination: Destination = .local
    @State private var folderError: String?
    @State private var recoveryKey = ""
    @State private var verifiesRecoveryKey = false
    @State private var isChoosingFolder = false

    init(model: BackupSettingsModel, platform: any AppPlatform, folder: URL?,
         initialPolicy: BackupPolicy = .init(), offersKeyCheck: Bool = true, cancelTitle: String,
         cancel: @escaping () -> Void, saved: @escaping () -> Void) {
        self.model = model
        self.platform = platform
        self.offersKeyCheck = offersKeyCheck
        self.isEditing = folder != nil
        self.cancelTitle = cancelTitle
        self.cancel = cancel
        self.saved = saved
        self.initialPolicy = initialPolicy
        _policy = State(initialValue: initialPolicy)
        _folder = State(initialValue: folder)
    }

    var body: some View {
        Group {
            Text("Shisa encrypts the entire backup. Keep your vault recovery key in a separate place. You need it to restore your files.")
                .fixedSize(horizontal: false, vertical: true)
            BackupPanel {
                HStack {
                    if let folder {
                        let path = cloudSuggestion?.displayPath ?? (folder.path as NSString).abbreviatingWithTildeInPath
                        Text(path)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(path)
                            .textSelection(.enabled)
                    } else {
                        Text("Destination")
                    }
                    Spacer()
                    Menu(folder == nil ? "Choose a folder" : "Change folder") {
                        Button("Use suggested iCloud Drive folder") { select(.suggested) }
                        Button("Choose another folder in iCloud Drive…") { select(.browseCloud) }
                        Divider()
                        Button("Choose a folder…") { select(.local) }
                    }
                    .fixedSize()
                }
                if folder == nil && destination != .local {
                    Text("Shisa can’t confirm that iCloud Drive is available. In System Settings, sign in to your Apple Account, open iCloud, select Drive, and turn on Sync this Mac.")
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Check again") { select(destination) }
                }
                if let folderError {
                    Text(folderError).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
            if offersKeyCheck {
                BackupPanel {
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
            }
            if !isEditing {
                BackupPolicyControls(policy: $policy, savedPolicy: nil)
            }
            HStack {
                Spacer()
                Button(cancelTitle) {
                    model.clearActionFeedback()
                    cancel()
                }
                .keyboardShortcut(offersKeyCheck ? .cancelAction : nil)
                Button(isEditing ? "Save and Back Up Now" : "Turn On and Back Up Now", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(folder == nil || folderError != nil || (verifiesRecoveryKey && recoveryKey.isEmpty))
            }
        }
        .disabled(model.isWorking || isChoosingFolder)
        .onDisappear { recoveryKey = "" }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if destination != .local && folder == nil && !isChoosingFolder { select(destination) }
        }
    }

    private func select(_ choice: Destination) {
        model.clearActionFeedback()
        folderError = nil
        let start: URL?
        switch choice {
        case .suggested:
            destination = choice
            cloudSuggestion = BackupCloudSuggestion(platform: platform)
            folder = cloudSuggestion?.folder
            return
        case .browseCloud:
            guard let root = platform.iCloudDriveFolder else {
                destination = choice
                cloudSuggestion = nil
                folder = nil
                return
            }
            start = root
        case .local:
            start = destination == .local ? folder : nil
        }
        isChoosingFolder = true
        Task {
            defer { isChoosingFolder = false }
            if let selected = await platform.chooseBackupFolder(startingAt: start) {
                model.clearActionFeedback()
                if choice == .browseCloud && !platform.isInICloudDrive(selected) {
                    folderError = "Shisa can’t confirm that this folder syncs with iCloud Drive. Choose another folder or use the regular folder picker."
                    return
                }
                destination = choice
                folderError = nil
                cloudSuggestion = nil
                folder = selected
            }
        }
    }

    private func save() {
        guard let folder, !model.isWorking else { return }
        if destination != .local {
            do {
                try cloudSuggestion?.prepare(using: platform)
                guard platform.isInICloudDrive(folder) else {
                    folderError = "Shisa can’t confirm iCloud Drive sync for this folder. Choose the folder again."
                    return
                }
            } catch {
                folderError = error.localizedDescription
                return
            }
        }
        let secret = verifiesRecoveryKey ? recoveryKey : nil
        let selectedPolicy = isEditing ? initialPolicy : policy
        recoveryKey = ""
        Task {
            if await model.enable(folder: folder, recoveryKey: secret, policy: selectedPolicy) { saved() }
        }
    }
}

private struct BackupPolicyControls: View {
    @Binding var policy: BackupPolicy
    let savedPolicy: BackupPolicy?
    @State private var dials = SettingsDialGroup()

    private let defaults = BackupPolicy()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            dial("Backup interval", unit: .hours, value: policy.intervalHours, defaultValue: defaults.intervalHours,
                 savedValue: savedPolicy?.intervalHours, maximum: BackupPolicy.intervalHoursRange.upperBound) { interval in
                policy = BackupPolicy(intervalHours: interval, retentionCount: policy.retentionCount)
            }
            dial("Backups to keep", unit: .backups, value: policy.retentionCount, defaultValue: defaults.retentionCount,
                 savedValue: savedPolicy?.retentionCount, maximum: BackupPolicy.retentionCountRange.upperBound) { count in
                policy = BackupPolicy(intervalHours: policy.intervalHours, retentionCount: count)
            }
            Text("Shisa skips a backup when this vault version is already in the folder, even when you click Back Up Now.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let savedPolicy {
                if policy.retentionCount < savedPolicy.retentionCount {
                    Text("If you approve this change, Shisa removes the oldest backups it manages in this folder until the count is within the new limit.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button("Restore Defaults") {
                    dials.restore()
                    policy = defaults
                }
                .disabled(policy == defaults)
                .padding(.top, 4)
            }
        }
    }

    private func dial(_ title: String, unit: SettingsDial.Unit, value: Int, defaultValue: Int,
                      savedValue: Int?, maximum: Int, change: @escaping (Int) -> Void) -> some View {
        HStack {
            Text(title).accessibilityHidden(true)
            Spacer()
            Text(unit.description(value))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            SettingsDial(title: title, unit: unit, value: value, defaultValue: defaultValue, savedValue: savedValue,
                         maximum: maximum, group: dials, change: change)
                .frame(width: 120, height: 28)
                .help(savedValue == nil ? "Drag left or right. Green shows the default."
                                        : "Drag left or right. Green shows the default. Yellow shows the saved value.")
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
        if model.skippedManualBackup {
            Text("This vault version is already in the backup folder.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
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
            .lineLimit(1)
            .truncationMode(.middle)
            .help(folder.path)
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
