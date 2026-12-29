import AppKit
import ShisaClient
import ShisaCore
import SwiftUI

struct FilesView: View {
    let core: AppCore
    @AppStorage("files.treeView") private var treeView = true
    @State private var closed: Set<String> = []
    @State private var selection: Set<FileRow.ID> = []
    @State private var sortOrder: [KeyPathComparator<PathRow>] = []

    private var files: FilesModel { core.files }
    private var isOff: Bool { !core.model.state.isOpen || core.actions.isBusy }
    var body: some View {
        let rows = PathRow.files(files.rows, sort: sortOrder.first, closed: closed, treeView: treeView)
        let selected = rows.filter { selection.contains($0.id) }.compactMap(\.editable)
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    HStack { fileActions(selected) }.fixedSize()
                    Spacer(minLength: 16)
                    displayOptions
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack { fileActions(selected) }
                    displayOptions
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .disabled(isOff)
            .padding(12)
            Divider()
            table(rows, selected: selected)
                .onChange(of: rows.map(\.id)) { _, ids in selection.formIntersection(ids) }
        }
        .task { await core.model.refresh() }
    }

    private var displayOptions: some View {
        @Bindable var files = core.files
        return HStack(spacing: 16) {
            Toggle("Tree view", isOn: $treeView)
            Toggle("Show deleted", isOn: $files.showsDeleted)
        }
        .toggleStyle(.switch)
        .controlSize(.mini)
        .font(.body)
        .fixedSize()
    }

    @ViewBuilder private func fileActions(_ selected: [FileRow]) -> some View {
        Button("Protect a File…", systemImage: "plus") { Task { await files.protectFile() } }
        Button("Protect a Folder…", systemImage: "folder.badge.plus") { Task { await files.protectFolder() } }
        Button("Edit Groups…", systemImage: WindowPart.groups.symbol) { files.editGroups(selected) }
            .disabled(selected.isEmpty)
    }

    private func table(_ rows: [PathRow], selected: [FileRow]) -> some View {
        Table(of: PathRow.self, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Path", value: \.path) { row in
                TreeLabel(row: row, closed: $closed)
            }
            .width(min: 180, ideal: 215)
            TableColumn("Groups", value: \.groups) { row in
                let label = row.groups.label
                Text(label).foregroundStyle(.secondary).help(label)
            }
            .width(min: 60, ideal: 100)
            TableColumn("State", value: \.state) { row in
                if let file = row.file {
                    Text(file.isOpen ? "Open" : row.state)
                        .accessibilityLabel(row.state)
                        .help(FolderSkipText.help(file))
                }
            }
            .width(60)
            TableColumn("Old versions", value: \.versions) { row in
                if row.versions > 0 { Text(row.versions, format: .number).monospacedDigit() }
            }
            .width(84)
        } rows: {
            ForEach(rows) { row in
                TableRow(row).contextMenu {
                    if let file = row.file {
                        RowMenuContent(row: file, core: core, selected: selection.contains(row.id) ? selected : [file])
                            .disabled(isOff)
                    }
                }
            }
        }
        .lineLimit(1)
        .overlay { if rows.isEmpty { empty } }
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
    let selected: [FileRow]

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
        Button {
            if item.action == .editGroups { core.files.editGroups(selected) }
            else { Task { await core.files.choose(item, row) } }
        } label: {
            Text(item.title)
            if let reason = item.reason { Text(reason) }
        }
        .disabled(!item.isEnabled)
    }
}

struct TreeLabel: View {
    let row: PathRow
    @Binding var closed: Set<String>

    var body: some View {
        HStack(spacing: 5) {
            if row.expandable {
                let collapsed = closed.contains(row.id)
                Button {
                    if collapsed { closed.remove(row.id) } else { closed.insert(row.id) }
                } label: {
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                        .font(.caption.bold()).frame(width: 14, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(collapsed ? "Expand \(row.path)" : "Collapse \(row.path)")
            }
            Image(systemName: row.file?.symbol ?? (row.expandable ? "folder" : "lock"))
                .foregroundStyle(row.file?.isOpen == true ? Color.orange : .secondary)
            Text(row.title).lineLimit(1).truncationMode(.middle)
        }
        .padding(.leading, CGFloat(row.depth) * 18)
        .help(row.path)
    }
}
