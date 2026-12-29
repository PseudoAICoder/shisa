import AppKit
import ShisaClient
import ShisaCore
import SwiftUI

struct RestoreBackupButton: View {
    let platform: any AppPlatform
    @State private var showing = false

    var body: some View {
        Button("Restore from Backup…") { showing = true }
            .sheet(isPresented: $showing) { RestoreBackupView(platform: platform) }
    }
}

private struct RestoreBackupView: View {
    let platform: any AppPlatform
    @Environment(\.dismiss) private var dismiss
    @State private var candidates: [URL] = []
    @State private var selected: URL?
    @State private var text = ""
    @State private var key: RecoveryKey?
    @State private var preview: [RecoverableFile] = []
    @State private var busy = false
    @State private var failure: String?
    @State private var restored: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Restore from Backup").font(.title2.bold())
            if let restored {
                Text("Shisa recovered the files and versions in a new folder. These files are not encrypted.")
                Text(restored.path).textSelection(.enabled)
                Button("Show in Finder") { platform.open(restored) }
            } else if let key, let selected {
                Text("Review the files before you restore them.").font(.headline)
                List(preview, id: \.file.id) { entry in
                    VStack(alignment: .leading) {
                        Text(entry.links.first?.path ?? entry.file.name)
                        Text("\(entry.versions.count) earlier versions" + (entry.file.state == .deleted ? " · Deleted" : ""))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.frame(height: 160)
                Text("Shisa writes unencrypted files to a new folder. Choose a private location. Existing files and the active vault stay unchanged.")
                HStack {
                    Button("Back") { self.key = nil; preview = []; failure = nil }
                    Spacer()
                    Button("Restore to New Folder…") { chooseOutput(selected, key) }
                        .buttonStyle(.borderedProminent).disabled(preview.isEmpty)
                }
            } else {
                Text("Select a backup file or a folder that contains backups. You need the recovery key for the original vault.")
                Button("Choose File or Folder…") { chooseSource() }
                if let selected {
                    Picker("Backup", selection: $selected) {
                        ForEach(candidates, id: \.self) { item in
                            Text(item.lastPathComponent).tag(Optional(item))
                        }
                    }
                    SecureField("Vault recovery key", text: $text)
                        .autocorrectionDisabled().writingToolsBehavior(.disabled)
                    Button("Preview Files") { unlock(selected) }
                        .disabled(text.isEmpty).keyboardShortcut(.defaultAction)
                }
            }
            if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(restored == nil ? "Cancel" : "Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24).frame(width: 530)
        .disabled(busy).interactiveDismissDisabled(busy)
    }

    private func chooseSource() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let source = panel.url else { return }
        failure = nil
        busy = true
        candidates = []
        selected = nil
        Task {
            defer { busy = false }
            do {
                candidates = try await OffMain.run {
                    guard try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { return [source] }
                    return try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isRegularFileKey])
                        .filter { ["sqlite", "shisabackup"].contains($0.pathExtension)
                            && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
                        .sorted { $0.lastPathComponent > $1.lastPathComponent }
                }
                selected = candidates.first
                if selected == nil { failure = "This folder has no backups." }
            } catch { failure = error.localizedDescription }
        }
    }

    private func unlock(_ source: URL) {
        let entered = text
        text = ""
        failure = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                let result = try await OffMain.run {
                    let parsed = try RecoveryKey.parse(entered)
                    return (parsed, try BackupRestore.preview(from: source, key: parsed))
                }
                key = result.0
                preview = result.1
                if preview.isEmpty { failure = "This backup contains no files." }
            } catch {
                failure = (error as? RecoveryKeyError)?.description ?? ActionRunner.message(error)
            }
        }
    }

    private func chooseOutput(_ source: URL, _ recovery: RecoveryKey) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Recovered Shisa Files"
        panel.prompt = "Restore"
        panel.message = "Choose a new folder name. Shisa will not replace an existing folder."
        guard panel.runModal() == .OK, let output = panel.url else { return }
        busy = true
        failure = nil
        Task {
            defer { busy = false }
            do {
                _ = try await OffMain.run { try BackupRestore.extract(from: source, to: output, recoveryKey: { recovery }) }
                restored = output
                key = nil
                preview = []
            } catch { failure = ActionRunner.message(error) }
        }
    }
}
