import AppKit
import ShisaClient
import ShisaCore
import SwiftUI

/// The setup assistant (Mac app spec 5.6).
public struct SetupView: View {
    let core: AppCore

    public init(core: AppCore) {
        self.core = core
    }

    private var setup: SetupModel { core.setup }
    private var facts: SetupFacts { setup.facts }

    public var body: some View {
        HStack(spacing: 0) {
            steps
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                Text(facts.current.title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                StepContent(core: core)
                Spacer(minLength: 0)
            }
            .padding(28)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(width: 760, height: 500)
        .task {
            while !Task.isCancelled {
                await setup.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Image(nsImage: NSApplication.shared.applicationIconImage).resizable().frame(width: 44, height: 44).accessibilityHidden(true)
                Text("Set Up Shisa").font(.headline)
            }
            .padding(.bottom, 14)
            ForEach(SetupStep.allCases.filter { $0 != .ready }) { step in
                row(step)
            }
            Spacer()
        }
        .padding(20)
        .frame(width: 250, alignment: .leading)
        .frame(maxHeight: .infinity)
        .background(.quaternary.opacity(0.4))
    }

    private func row(_ step: SetupStep) -> some View {
        let isDone = facts.isDone(step), isCurrent = facts.current == step
        return HStack(spacing: 10) {
            Image(systemName: isDone ? "checkmark.circle.fill" : "\(step.rawValue).circle\(isCurrent ? ".fill" : "")")
                .foregroundStyle(isDone ? Color.green : isCurrent ? .accentColor : .secondary)
            Text(step.title)
                .fontWeight(isCurrent ? .semibold : .regular)
                .foregroundStyle(isDone || isCurrent ? .primary : .secondary)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityValue(isDone ? "Done" : isCurrent ? "This step" : "Not done")
    }
}

private struct StepContent: View {
    let core: AppCore

    private var setup: SetupModel { core.setup }
    private var facts: SetupFacts { setup.facts }

    var body: some View {
        switch facts.current {
        case .background: background
        case .fileSystem: fileSystem
        case .vault: VaultStepView(core: core)
        case .backups:
            BackupWizardStep(model: core.backups, platform: core.platform, complete: setup.continueFromBackups)
        case .notifications: notifications
        case .ready: ready
        }
    }

    private func paragraph(_ text: String) -> some View {
        Text(text).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var problem: some View {
        if let problem = facts.state.problem { ProblemView(problem: problem, open: core.platform.openSettings) }
    }

    @ViewBuilder private var background: some View {
        paragraph("Shisa has two background items: its daemon, which keeps the keys and asks for Touch ID, and this app, which shows the notifications and this window.")
        if facts.backgroundNeedsApproval {
            paragraph("Open Login Items. Under App Background Activity, turn on Shisa.")
            Button("Open Login Items") { core.platform.openSettings(.loginItems) }.keyboardShortcut(.defaultAction)
        } else if let problem = setup.backgroundProblem {
            paragraph(problem)
            Button("Try Again") { Task { await setup.retryBackground() } }.keyboardShortcut(.defaultAction)
        } else if facts.backgroundNeedsRegistration {
            paragraph("Shisa could not start its background items.")
            Button("Try Again") { Task { await setup.retryBackground() } }.keyboardShortcut(.defaultAction)
        } else {
            HStack {
                ProgressView().controlSize(.small)
                Text("Shisa waits for its daemon.").foregroundStyle(.secondary)
            }
        }
        lines(setup.registrationLines)
    }

    @ViewBuilder private var fileSystem: some View {
        let name = BuildIdentity.current.fileSystemDisplayName
        paragraph("\(name) is the file system that shows your protected files to programs. Without it no program can read them.")
        paragraph("macOS lets only you turn it on: \(FileSystemModuleState.settingsPath).")
        Button("Open File System Extensions") { core.platform.openSettings(.fileSystemExtensions) }.keyboardShortcut(.defaultAction)
        if !facts.state.fileSystemOff, case .unknown(let text) = facts.fileSystemProbe {
            ScrollView {
                DaemonText(text: text).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
        } else {
            HStack {
                ProgressView().controlSize(.small)
                Text("Shisa waits until \(name) is on…").foregroundStyle(.secondary)
            }
        }
        problem
    }

    @ViewBuilder private var notifications: some View {
        paragraph("Shisa can show alerts about your protected files. You can continue with alerts off and change this choice later in Settings.")
        NotificationChoice(core: core)
        Button("Continue") { setup.continueFromNotifications() }
            .keyboardShortcut(.defaultAction)
            .disabled(setup.isAskingForNotifications)
    }

    @ViewBuilder private var ready: some View {
        paragraph("Shisa is ready. Protect your files here in the app, or in a terminal:")
        ForEach(Examples.ready, id: \.command) { example in
            VStack(alignment: .leading, spacing: 4) {
                paragraph(example.purpose)
                CommandText(command: example.command, copy: core.platform.copy)
            }
        }
        MenuBarIconChoice(model: core.model, showsHelp: false)
        HStack {
            Button("Done") { core.platform.closeSetup() }.keyboardShortcut(.defaultAction)
            Button("Open Files") {
                core.platform.openWindow(.files)
                core.platform.closeSetup()
            }
            Button("Open the User Guide") { core.platform.openGuide() }
        }
        .padding(.top, 6)
    }

    @ViewBuilder private func lines(_ lines: [String]) -> some View {
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(lines.enumerated()), id: \.offset) { DaemonText(text: $0.element) }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }
}

private struct VaultStepView: View {
    let core: AppCore
    @State private var asksForNewVault = false

    private var setup: SetupModel { core.setup }
    private var flow: RecoveryKeyFlow { core.setup.keyFlow }

    var body: some View {
        if flow.key != nil {
            RecoveryKeyView(flow: flow) { group in Task { await setup.confirmKey(lastGroup: group) } }
        } else if setup.isPreparingVault {
            HStack {
                ProgressView().controlSize(.small)
                Text("Shisa checks the file system…")
            }
        } else if flow.isCreating {
            HStack {
                ProgressView().controlSize(.small)
                Text("The daemon makes the vault…")
            }
        } else {
            step
            if let failure = flow.failure {
                Label { DaemonText(text: failure) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            }
        }
    }

    @ViewBuilder private var step: some View {
        switch setup.facts.vaultStep {
        case .waiting(let text):
            HStack {
                ProgressView().controlSize(.small)
                Text(text)
            }
        case .blocked(let problem):
            ProblemView(problem: problem, open: core.platform.openSettings)
        case .create, .working:
            paragraph("The vault keeps the encrypted copies of your files. The Secure Enclave of this Mac keeps its key.")
            paragraph("Shisa shows you a recovery key one time. With it you can read the vault when this Mac or its Secure Enclave key is lost. Have your password manager ready.")
            Button("Create Vault") { Task { await setup.createVault() } }.keyboardShortcut(.defaultAction)
            RestoreBackupButton(platform: core.platform)
        case .checking:
            check
        case .unconfirmedKey(let madeHere, let canMakeNew):
            unconfirmed(madeHere: madeHere, canMakeNew: canMakeNew)
        }
    }

    @ViewBuilder private var check: some View {
        if setup.checks.isRunning {
            HStack {
                ProgressView().controlSize(.small)
                Text("The checks run…")
            }
        } else if !setup.facts.state.isMounted {
            if let problem = setup.facts.state.problem {
                ProblemView(problem: problem, open: core.platform.openSettings)
            } else {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Shisa mounts the vault…")
                }
            }
        } else if let report = setup.facts.doctor {
            Text(report.lines.last ?? "")
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(report.checks.filter { $0.status == .fail }, id: \.id) {
                        CheckRow(check: $0, isHighlighted: false, open: core.platform.openSettings)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        Button("Check Again") { Task { await setup.check() } }
            .keyboardShortcut(.defaultAction)
            .disabled(setup.checks.isRunning)
    }

    @ViewBuilder private func unconfirmed(madeHere: Bool, canMakeNew: Bool) -> some View {
        paragraph(madeHere ? "The vault exists, but you did not confirm its recovery key. Shisa cannot show the key again."
            : "This Mac has a vault already. Did you store its recovery key?")
        HStack {
            Button(madeHere ? "I Stored the Key" : "Yes, I Stored It") { Task { await setup.keyIsStored() } }
            if canMakeNew {
                Button("Create the Vault Again…") { asksForNewVault = true }.keyboardShortcut(.defaultAction)
            }
        }
        if canMakeNew {
            paragraph("The vault is empty, so a new vault loses nothing. Shisa asks for Touch ID, makes new keys and shows a new recovery key. The earlier recovery key then opens nothing.")
                .foregroundStyle(.secondary)
                .confirmationDialog("Create the vault again?", isPresented: $asksForNewVault) {
                    Button("Create the Vault Again") { Task { await setup.createVault(again: true) } }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Shisa asks for Touch ID and then replaces the keys of the empty vault.")
                }
        } else {
            paragraph(VaultStep.hasFilesText).foregroundStyle(.secondary)
        }
    }

    private func paragraph(_ text: String) -> some View {
        Text(text).fixedSize(horizontal: false, vertical: true)
    }
}

/// Shows the recovery key one time. The text cannot be selected, so only the Copy button, which marks it as concealed,
/// puts it on the pasteboard.
private struct RecoveryKeyView: View {
    let flow: RecoveryKeyFlow
    let confirm: (String) -> Void
    @State private var typed = ""
    @FocusState private var isTyping: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("This is your recovery key. Store it in your password manager now. Shisa shows it only this time.")
                .fixedSize(horizontal: false, vertical: true)
            if let key = flow.key { keyText(key) }
            HStack {
                Button("Copy", systemImage: "doc.on.doc") { flow.copy() }
                if flow.isOnPasteboard {
                    Text("Copied. Shisa clears the clipboard in 60 seconds.").font(.callout).foregroundStyle(.secondary)
                }
            }
            Text("Then type the last group of the key, to show that you have it:").padding(.top, 4)
            HStack {
                TextField("Last group", text: $typed)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .autocorrectionDisabled()
                    .writingToolsBehavior(.disabled)
                    .frame(width: 120)
                    .focused($isTyping)
                    .onSubmit(submit)
                Button("Continue", action: submit).keyboardShortcut(.defaultAction).disabled(typed.isEmpty)
            }
            if flow.confirmationFailed {
                Text("That is not the last group of the key. Compare it with the key above.").font(.callout).foregroundStyle(.red)
            }
        }
        .onAppear { isTyping = true }
    }

    private func submit() {
        confirm(typed)
        typed = ""
    }

    private func keyText(_ key: RecoveryKeyText) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 5), alignment: .leading, spacing: 8) {
            ForEach(Array(key.groups.enumerated()), id: \.offset) { group in
                Text(group.element).font(.system(size: 15, weight: .medium, design: .monospaced))
            }
        }
        .textSelection(.disabled)
        .padding(14)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Recovery key")
        .accessibilityValue(key.groups.map { $0.map(String.init).joined(separator: " ") }.joined(separator: ", "))
    }
}
