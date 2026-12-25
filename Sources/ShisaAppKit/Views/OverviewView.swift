import ShisaClient
import ShisaCore
import SwiftUI

struct OverviewView: View {
    let core: AppCore

    private var state: AppState { core.model.state }

    var body: some View {
        ScrollViewReader { scroll in
            Form {
                status
                if !state.approvals.isEmpty { approvals }
                files
                updates
                checks
            }
            .formStyle(.grouped)
            .task {
                core.updates.refresh()
                await core.model.refresh()
            }
            .task { await core.checks.watchSystemActivity(in: core.model.client) }
            .onChange(of: core.highlightedCheck, initial: true) { show(scroll) }
            .onChange(of: core.checks.report) { show(scroll) }
        }
    }

    private func show(_ scroll: ScrollViewProxy) {
        if let check = core.highlightedCheck { withAnimation { scroll.scrollTo(CheckReference(check), anchor: .center) } }
    }

    private var status: some View {
        Section {
            HStack(spacing: 14) {
                Image(systemName: state.icon.symbolName)
                    .font(.system(size: 34))
                    .foregroundStyle(state.icon.color)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(state.line).font(.title3.weight(.semibold))
                    if state.icon != .problem { Text(subtitle).foregroundStyle(.secondary) }
                }
                Spacer()
                if !state.setupFinished { Button("Finish Setup…") { core.platform.openSetup() } }
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)
            if let problem = state.problem, state.icon == .problem {
                ProblemView(problem: problem, open: core.platform.openSettings)
            }
        }
    }

    private var subtitle: String {
        switch state.icon {
        case .open: "Any program of your user can read an open file until the approval ends."
        case .setup: "Shisa protects files when the setup is finished."
        case .ready, .problem: "Each file asks for Touch ID when a program opens it."
        }
    }

    private var approvals: some View {
        Section("Open now") {
            ForEach(state.approvals) { approval in
                LabeledContent(approval.name) { Text("until \(ClockText.time(approval.until))").monospacedDigit() }
            }
        }
    }

    private var files: some View {
        Section("Protected files") {
            LabeledContent("Files", value: count(state.activeItems.count))
            LabeledContent("Watched folders", value: count(state.folders.count))
            HStack {
                Button("Protect a File…") { Task { await core.files.protectFile() } }.disabled(!state.isOpen || core.actions.isBusy)
                Button("Show Files") { core.show(.files) }
            }
        }
    }

    private func count(_ number: Int) -> String { state.isOpen ? "\(number)" : "The vault is not open" }

    private var updates: some View {
        Section("Updates") {
            LabeledContent("Version", value: "\(core.version.version) (\(core.version.build))")
            LabeledContent("Last check", value: core.updates.lastCheck.map { ClockText.moment($0) } ?? "none yet")
            if let result = core.updates.result { LabeledContent("Result", value: result) }
            if let reason = core.updates.offReason { note("Shisa does not look for updates now: \(reason)") }
            if !core.updates.waitsFor.isEmpty { note("An update waits: \(core.updates.waitsFor.joined(separator: "; ")).") }
            Button("Check for Updates…") { core.platform.checkForUpdates() }
        }
    }

    private func note(_ text: String) -> some View {
        Label { DaemonText(text: text) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
    }

    @ViewBuilder private func section(_ title: String, _ checks: [DoctorCheck]) -> some View {
        if !checks.isEmpty {
            Section(title) {
                ForEach(checks, id: \.reference) { check in
                    CheckRow(check: check, isHighlighted: check.id != nil && check.id == core.highlightedCheck, open: core.platform.openSettings).id(check.reference)
                }
            }
        }
    }

    @ViewBuilder private var checks: some View {
        Section {
            HStack {
                if core.checks.isRunning {
                    ProgressView().controlSize(.small)
                    Text("The checks run…")
                } else if let report = core.checks.report {
                    Text(report.lines.last ?? "")
                } else {
                    Text("The checks did not run yet.")
                }
                Spacer()
                Button("Check Again") { Task { await core.checks.run() } }.disabled(core.checks.isRunning)
            }
        } header: {
            Text("Checks")
        } footer: {
            if let time = core.checks.time { Text("Last run \(ClockText.moment(time))").foregroundStyle(.secondary) }
        }
        if let report = core.checks.report {
            section("Needs attention", report.checks.filter { $0.status != .pass })
            ForEach(CheckGroup.allCases, id: \.self) { group in
                section(group.title, report.checks(in: group).filter { $0.status == .pass })
            }
        }
    }
}

enum Examples {
    static var protect: String {
        AppAction.protectFile.command?.line([.path: ["~/.ssh/id_ed25519"]]) ?? ""
    }
    static let ready: [(purpose: String, command: String)] = [
        ("Protect a file:", protect),
        ("See your protected files:", "\(tool) list"),
        ("Teach AI agents to use Shisa:", "\(tool) skill setup"),
    ]
    private static let tool = URL(filePath: InstallLayout().cliLink).lastPathComponent
}
