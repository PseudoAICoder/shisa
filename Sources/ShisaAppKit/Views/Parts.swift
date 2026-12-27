import ShisaClient
import ShisaCore
import SwiftUI

/// A command for a terminal, with a button that copies it.
struct CommandText: View {
    let command: String
    let copy: (String) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(command)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Copy", systemImage: "doc.on.doc") { copy(command) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Copy the command")
                .accessibilityLabel("Copy the command \(command)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
    }
}

/// Text of the daemon or of the CLI. Commands between backticks use the code font.
struct DaemonText: View {
    let text: String

    var body: some View {
        Text(Self.styled(text))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    static func styled(_ text: String) -> AttributedString {
        let parts = text.split(separator: "`", omittingEmptySubsequences: false)
        guard parts.count % 2 == 1 else { return AttributedString(text) }
        return parts.enumerated().reduce(into: AttributedString()) { result, part in
            var piece = AttributedString(String(part.element))
            if part.offset % 2 == 1 { piece.font = .system(.callout, design: .monospaced) }
            result += piece
        }
    }
}

/// The result of the last action, at the bottom of the window. A good result closes by itself.
struct OutcomeBar: View {
    @Bindable var actions: ActionRunner

    var body: some View {
        if let running = actions.running {
            bar {
                ProgressView().controlSize(.small)
                Text(running.action.asksForTouchID ? "\(running.title) — Review the request in the Shisa approval window." : "\(running.title)…")
                Spacer()
            }
            .accessibilityElement(children: .combine)
        } else if let outcome = actions.outcome {
            bar {
                Image(systemName: outcome.failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(outcome.failed ? .orange : .green)
                    .accessibilityLabel(outcome.failed ? "Failed" : "Done")
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(outcome.title).font(.headline)
                        ForEach(Array(outcome.lines.enumerated()), id: \.offset) { DaemonText(text: $0.element) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 110)
                .fixedSize(horizontal: false, vertical: true)
                Button("Close", systemImage: "xmark") { actions.outcome = nil }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .keyboardShortcut(.cancelAction)
                    .help("Close this message")
            }
            .onHover { actions.isOutcomePointedAt = $0 }
            .onDisappear { actions.isOutcomePointedAt = false }
        }
    }

    private func bar(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(alignment: .top, spacing: 10, content: content)
                .font(.callout)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(.bar)
    }
}

extension SettingsPane {
    var buttonTitle: String {
        switch self {
        case .loginItems: "Open Login Items"
        case .fileSystemExtensions: "Open File System Extensions"
        case .notifications: "Open Notifications"
        }
    }
}

struct ProblemView: View {
    let problem: Problem
    let open: (SettingsPane) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DaemonText(text: problem.detail)
            if let fix = problem.fix {
                DaemonText(text: "To fix it: \(fix)").foregroundStyle(.secondary)
            }
            if let pane = problem.pane {
                Button(pane.buttonTitle) { open(pane) }.padding(.top, 2)
            }
        }
    }
}

extension CheckGroup {
    var title: String {
        switch self {
        case .platform: "Checks of this Mac"
        case .vault: "Checks of the vault"
        }
    }
}

struct CheckRow: View {
    let check: DoctorCheck
    let isHighlighted: Bool
    let open: (SettingsPane) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(color).accessibilityLabel(statusText)
            VStack(alignment: .leading, spacing: 3) {
                Text(check.name.prefix(1).uppercased() + check.name.dropFirst())
                DaemonText(text: check.detail).font(.callout).foregroundStyle(.secondary)
                if check.status != .pass, let fix = check.fix {
                    DaemonText(text: "To fix it: \(fix)").font(.callout)
                }
                if let pane = check.settingsPane {
                    Button(pane.buttonTitle) { open(pane) }.padding(.top, 2)
                }
            }
        }
        .padding(.vertical, 1)
        .listRowBackground(isHighlighted ? Color.accentColor.opacity(0.15) : nil)
    }

    private var symbol: String {
        switch check.status {
        case .pass: "checkmark.circle.fill"
        case .warn: "exclamationmark.triangle.fill"
        case .fail: "xmark.octagon.fill"
        }
    }

    private var color: Color {
        switch check.status {
        case .pass: .green
        case .warn: .orange
        case .fail: .red
        }
    }

    private var statusText: String {
        switch check.status {
        case .pass: "Passed"
        case .warn: "Warning"
        case .fail: "Failed"
        }
    }
}
