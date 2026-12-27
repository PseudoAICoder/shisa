import AppKit
import ShisaClient
import ShisaCore
import SwiftUI

struct AboutView: View {
    let core: AppCore

    var body: some View {
        Form {
            Section {
                HStack(spacing: 16) {
                    Image(nsImage: NSApplication.shared.applicationIconImage)
                        .resizable()
                        .frame(width: 72, height: 72)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(BuildIdentity.productName).font(.title.weight(.semibold))
                        Text("Shisa encrypts credential files and asks for Touch ID when a program opens one.")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 4)
            }
            Section {
                LabeledContent("Version", value: core.version.version)
                LabeledContent("Build", value: core.version.build)
                LabeledContent("Security epoch", value: core.version.epoch)
                LabeledContent("Signer", value: AppVersion.signer)
            }
            .textSelection(.enabled)
            Section("Documents") {
                Button("Open the User Guide") { core.platform.openGuide() }
                Button("Open the Project Page") { core.platform.open(AppVersion.project) }
            }
            .buttonStyle(.link)
            Section {
                Button("Uninstall Shisa…", role: .destructive) { core.showsUninstall = true }
            } footer: {
                Text("Your files become normal files again. The vault folder stays.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

/// The steps of the uninstall, as a sheet of the status window.
public struct UninstallView: View {
    let core: AppCore

    public init(core: AppCore) {
        self.core = core
    }

    private var model: UninstallModel { core.uninstall }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Uninstall Shisa").font(.title2.weight(.semibold))
            content
            Spacer(minLength: 0)
            HStack {
                if model.phase == .restoring || model.phase == .removing {
                    ProgressView().controlSize(.small)
                    Text(model.phase == .restoring ? "Review the request in the Shisa approval window." : "Enter the administrator password when macOS asks for it.")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(model.phase == .readyForRoot ? "Later" : "Cancel", role: .cancel) { core.showsUninstall = false }
                    .keyboardShortcut(.cancelAction)
                    .disabled(!model.canClose)
                action
            }
        }
        .padding(22)
        .frame(width: 520)
        .frame(minHeight: 340)
        .interactiveDismissDisabled(!model.canClose)
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .explain:
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(UninstallModel.explanation.enumerated()), id: \.offset) { step in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: "\(step.offset + 1).circle.fill").foregroundStyle(.secondary).accessibilityHidden(true)
                        DaemonText(text: step.element)
                    }
                }
                DaemonText(text: model.vaultStays).foregroundStyle(.secondary).padding(.top, 4)
            }
        case .restoring:
            output
        case .stopped(let message):
            output
            warning("The uninstall stopped, and Shisa is still on this Mac. \(message)")
        case .readyForRoot, .removing:
            output
            DaemonText(text: UninstallModel.lastText)
            DaemonText(text: model.vaultStays).foregroundStyle(.secondary)
        case .rootFailed(let message):
            output
            warning(message)
        case .finished:
            output
            Text("Shisa is removed.")
        }
    }

    private func warning(_ text: String) -> some View {
        Label { DaemonText(text: text) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
    }

    private var output: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(model.lines.enumerated()), id: \.offset) { DaemonText(text: $0.element) }
            }
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
        .frame(height: 130)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
    }

    @ViewBuilder private var action: some View {
        switch model.phase {
        case .explain, .restoring, .stopped:
            Button(isStopped ? "Try Again" : "Uninstall", role: .destructive) { Task { await model.removeProtection() } }
                .disabled(model.phase == .restoring)
        case .readyForRoot, .removing, .rootFailed:
            Button("Remove the App…") { Task { await model.removeApp() } }
                .keyboardShortcut(.defaultAction)
                .disabled(model.phase == .removing)
        case .finished:
            EmptyView()
        }
    }

    private var isStopped: Bool { if case .stopped = model.phase { true } else { false } }
}
