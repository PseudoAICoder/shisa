import ShisaDial
import ShisaCore
import SwiftUI

struct VaultSettingsView: View {
    @Bindable var model: SettingsModel
    @State private var confirmReload = false
    @FocusState private var focusedField: SettingsDuration?

    var body: some View {
        Group {
            if model.hasSettings {
                Section("File access") {
                    Picker(selection: Binding(get: { model.gateMode }, set: {
                        model.dials.stop()
                        model.gateMode = $0
                    })) {
                        Text("Wait for approval").tag(GateMode.hold)
                        Text("Open again after approval").tag(GateMode.retry)
                    } label: {
                        Text("When a program opens a locked file")
                        Text(modeHelp)
                    }
                    .pickerStyle(.menu)
                    duration(.window, "Default access time", "Access time after approval when you do not set a duration.")
                    duration(.hold, "Time to answer an approval prompt", "How long Shisa waits for your answer after the prompt opens.")
                    duration(.openQueue, "Wait for an approval prompt", "How long an approval request can wait for its prompt.")
                    duration(.denyCooloff, "Pause after a refusal", "How long Shisa waits before it asks again for the same file.")
                }
                .disabled(model.isBusy)

                Section("Access limits") {
                    duration(.maxApprove, "Maximum approval time", "The longest time you can approve access to a file or group.")
                    duration(.maxLease, "Maximum command access time", "The longest time a command started with shisa run can read protected files.")
                }
                .disabled(model.isBusy)

                Section("Link checks") {
                    duration(.linkCheck, "Time between checks", "How often Shisa checks for missing or replaced links between macOS notifications.")
                }
                .disabled(model.isBusy)
            }

            Section {
                if model.hasSettings {
                    HStack {
                        Button("Restore Defaults", action: model.restoreDefaults)
                        Spacer()
                        if model.hasEdits {
                            Button("Discard Changes", action: model.discardEdits)
                        }
                        Button("Save") { Task { await model.save() } }
                            .buttonStyle(.borderedProminent)
                            .disabled(!model.canSave)
                    }
                    .disabled(model.isBusy)
                }
                if model.isBusy || (!model.hasSettings && model.issue == nil) {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(model.hasSettings ? "Saving or applying settings…" : "Loading settings…")
                    }
                } else if let issue = model.issue {
                    Text(issue.message).foregroundStyle(.secondary)
                    switch issue {
                    case .read:
                        Button("Try Again") { Task { await model.load() } }
                    case .changedOnDisk:
                        Button("Load Current Settings…") { confirmReload = true }
                            .confirmationDialog("Load the current settings?", isPresented: $confirmReload,
                                                titleVisibility: .visible) {
                                Button("Load Settings", role: .destructive) { Task { await model.load() } }
                                Button("Cancel", role: .cancel) {}
                            } message: {
                                Text("This replaces your unsaved changes with the settings from the file.")
                            }
                    case .apply:
                        Button("Apply Again") { Task { await model.retryApply() } }
                            .disabled(model.hasEdits)
                    case .save:
                        EmptyView()
                    }
                } else if model.didApply && !model.hasEdits {
                    Text("Settings saved and applied.").foregroundStyle(.secondary)
                }
            }
        }
        .task { await model.loadIfNeeded() }
        .onChange(of: focusedField) { _, field in
            if field != nil { model.dials.stop() }
        }
        .onDisappear { model.dials.stop() }
    }

    private var modeHelp: String {
        switch model.gateMode {
        case .hold: "The program waits for approval before it can open the file."
        case .retry: "The first open fails while Shisa asks for approval. Open the file again after you approve."
        }
    }

    private func duration(_ setting: SettingsDuration, _ title: String, _ help: String) -> some View {
        let text = Binding(
            get: { model.durations[setting, default: ""] },
            set: {
                model.dials.stop()
                model.durations[setting] = $0
            }
        )
        let defaultSeconds = Config()[keyPath: setting.field]
        let savedSeconds = model.savedSeconds(for: setting)
        let tooShort = setting == .maxApprove && model.approvalTimeTooShort
        let range = "Enter a whole number from 1 to \(setting.maximum.formatted())."
        return LabeledContent {
            HStack {
                VStack(alignment: .trailing, spacing: 2) {
                    HStack {
                        TextField("Seconds", text: text)
                            .labelsHidden()
                            .foregroundStyle(tooShort ? Color.red : Color.primary)
                            .multilineTextAlignment(.trailing)
                            .monospacedDigit()
                            .frame(width: 72)
                            .focused($focusedField, equals: setting)
                            .accessibilityLabel("\(title) in seconds")
                        Text("seconds").foregroundStyle(.secondary)
                    }
                    if let breakdown = setting.timeBreakdown(text.wrappedValue) {
                        Text(breakdown)
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                SettingsDial(title: title, unit: .seconds, value: setting.seconds(text.wrappedValue) ?? 1,
                             defaultValue: defaultSeconds, savedValue: savedSeconds,
                             maximum: setting.maximum, group: model.dials) { seconds in
                    model.durations[setting] = String(seconds)
                }
                .frame(width: 120, height: 28)
                .help("Drag left or right to change the time. Green shows the default (\(defaultSeconds) s). Yellow shows the saved value (\(savedSeconds) s).")
            }
        } label: {
            Text(title)
            Text(help)
            if setting.seconds(text.wrappedValue) == nil {
                Text(range).foregroundStyle(.red)
            } else if tooShort {
                Text("Maximum approval time must be at least as long as default access time.").foregroundStyle(.red)
            }
        }
    }
}
