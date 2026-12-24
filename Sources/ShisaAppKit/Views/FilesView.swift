import AppKit
import ShisaClient
import ShisaCore
import SwiftUI

struct FilesView: View {
    let core: AppCore
    @State private var closed: Set<String> = []
    @State private var selection: Set<FileRow.ID> = []
    @State private var sortOrder: [KeyPathComparator<FileRow>] = []

    private var files: FilesModel { core.files }
    private var isOff: Bool { !core.model.state.isOpen || core.actions.isBusy }
    private var rows: [FileRow] {
        let rows = files.rows
        guard !sortOrder.isEmpty else { return rows }
        return rows.sorted(using: sortOrder).map { row in
            var row = row
            row.children.sort(using: sortOrder)
            return row
        }
    }

    var body: some View {
        @Bindable var files = core.files
        VStack(spacing: 0) {
            HStack {
                Button("Protect a File…", systemImage: "plus") { Task { await files.protectFile() } }
                Button("Protect a Folder…", systemImage: "folder.badge.plus") { Task { await files.protectFolder() } }
                Spacer()
                Toggle("Show deleted files", isOn: $files.showsDeleted)
            }
            .disabled(isOff)
            .padding(12)
            Divider()
            table
        }
        .task { await core.model.refresh() }
    }

    private var table: some View {
        Table(of: FileRow.self, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Path", value: \.name) { row in
                Label {
                    Text(row.name).truncationMode(.middle)
                } icon: {
                    Image(systemName: row.symbol).foregroundStyle(row.isOpen ? .orange : .secondary)
                }
                .help(row.name)
            }
            .width(min: 180, ideal: 215)
            TableColumn("Groups", value: \.groupNames) { row in Text(row.groupNames).foregroundStyle(.secondary) }
                .width(min: 60, ideal: 75)
            TableColumn("State", value: \.state) { row in Text(row.state).monospacedDigit().help(FolderSkipText.help(row)) }
                .width(min: 90, ideal: 115)
            TableColumn("Old versions") { row in
                if row.oldVersionCount > 0 {
                    Text(row.oldVersionCount, format: .number).monospacedDigit()
                }
            }
            .width(min: 90, ideal: 90)
        } rows: {
            ForEach(rows) { row in
                if case .folder = row.kind {
                    DisclosureTableRow(row, isExpanded: expansion(row)) {
                        ForEach(row.children) { child in tableRow(child) }
                    }
                    .contextMenu { RowMenuContent(row: row, core: core).disabled(isOff) }
                } else {
                    tableRow(row)
                }
            }
        }
        .lineLimit(1)
        .overlay { if files.rows.isEmpty { empty } }
    }

    private func tableRow(_ row: FileRow) -> some TableRowContent<FileRow> {
        TableRow(row).contextMenu { RowMenuContent(row: row, core: core).disabled(isOff) }
    }

    private func expansion(_ row: FileRow) -> Binding<Bool> {
        Binding { !closed.contains(row.id) } set: { if $0 { closed.remove(row.id) } else { closed.insert(row.id) } }
    }

    @ViewBuilder private var empty: some View {
        if !core.model.state.isOpen {
            ContentUnavailableView("The vault is not open", systemImage: "lock.shield", description: Text(core.model.state.line))
        } else if !files.search.isEmpty {
            ContentUnavailableView.search(text: files.search)
        } else {
            ContentUnavailableView {
                Label("No protected files", systemImage: "lock.shield")
            } description: {
                Text("Protect a credential file, for example a private SSH key or ~/.netrc.")
            } actions: {
                Button("Protect a File…") { Task { await files.protectFile() } }.buttonStyle(.borderedProminent).disabled(isOff)
            }
        }
    }
}

struct PathOrGroupSearchField: NSViewRepresentable {
    @Binding var search: String

    func makeNSView(context: Context) -> NSSearchField {
        let field = SearchField()
        field.placeholderString = "Path or group"
        field.setAccessibilityLabel("Path or group")
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.search = $search
        if field.stringValue != search { field.stringValue = search }
    }

    func makeCoordinator() -> Coordinator { Coordinator(search: $search) }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var search: Binding<String>

        init(search: Binding<String>) { self.search = search }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            search.wrappedValue = field.stringValue
        }
    }

    private final class SearchField: NSSearchField {
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
               event.charactersIgnoringModifiers == "f", window?.makeFirstResponder(self) == true {
                selectText(nil)
                return true
            }
            return super.performKeyEquivalent(with: event)
        }
    }
}

private enum FolderSkipText {
    static func help(_ row: FileRow) -> String {
        guard case .folder(_, _, let skipped) = row.kind, !skipped.isEmpty else { return row.state }
        return skipped.map { "\($0.path): \($0.detail)" }.joined(separator: "\n")
    }
}

private struct RowMenuContent: View {
    let row: FileRow
    let core: AppCore

    var body: some View {
        ForEach(Array(RowMenu.sections(row).enumerated()), id: \.offset) { section in
            Section {
                ForEach(section.element) { item in
                    if item.action == .copyCLICommand && item.isEnabled { commands(item) } else { button(item) }
                }
            }
        }
    }

    private func commands(_ item: RowMenuItem) -> some View {
        Menu(item.title) {
            ForEach(RowMenu.commands(row), id: \.self) { command in
                Button(command) { core.platform.copy(command) }
            }
        }
    }

    private func button(_ item: RowMenuItem) -> some View {
        Button { Task { await core.files.choose(item, row) } } label: {
            Text(item.title)
            if let reason = item.reason { Text(reason) }
        }
        .disabled(!item.isEnabled)
    }
}
