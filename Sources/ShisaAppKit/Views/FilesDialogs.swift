import ShisaClient
import ShisaCore
import SwiftUI

/// The sheets and the question of the Files and the Groups part.
struct FilesDialogs: ViewModifier {
    @Bindable var files: FilesModel
    let state: AppState

    func body(content: Content) -> some View {
        content
            .sheet(item: $files.dialog) { FilesDialogView(dialog: $0, files: files, groups: state.groups.map(\.name).sorted()) }
            .sheet(isPresented: Binding { files.question != nil } set: { if !$0 { files.question = nil } }) {
                if let question = files.question { PurgeQuestionView(question: question, files: files) }
            }
    }
}

/// One dialog of the Files and the Groups part.
public struct FilesDialogView: View {
    let dialog: FilesDialog
    let files: FilesModel
    let groups: [String]

    public init(dialog: FilesDialog, files: FilesModel, groups: [String]) {
        self.dialog = dialog
        self.files = files
        self.groups = groups
    }

    public var body: some View {
        switch dialog {
        case .protect(let path, let isFolder): ProtectSheet(path: path, isFolder: isFolder, files: files, groups: groups)
        case .approve(let target): ApproveSheet(target: target, files: files)
        case .editGroups(let rows): EditGroupsSheet(rows: rows, files: files, groups: groups)
        case .fillGroup(let group): FillGroupSheet(group: group, files: files)
        }
    }
}

struct SheetFrame<Content: View>: View {
    let title: String
    let button: String
    let files: FilesModel
    var isReady = true
    var hasDefaultAction = true
    let confirm: () async -> Void
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline).fixedSize(horizontal: false, vertical: true)
            content
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { files.dialog = nil }.keyboardShortcut(.cancelAction)
                Button(button) { Task { await confirm() } }.keyboardShortcut(hasDefaultAction ? .defaultAction : nil).disabled(!isReady)
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(width: 440)
    }
}

/// A text field for a group name with the groups that exist.
private struct GroupField: View {
    let title: String
    @Binding var name: String
    let groups: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField(title, text: $name, prompt: Text(title)).textFieldStyle(.roundedBorder).labelsHidden()
                if !groups.isEmpty {
                    Menu("Groups") {
                        ForEach(groups, id: \.self) { group in Button(GroupName.display(group)) { name = group } }
                    }
                    .fixedSize()
                }
            }
            if !name.isEmpty, let error = FilesModel.groupError(name) {
                Text(error).font(.callout).foregroundStyle(.red)
            }
        }
    }
}

private struct ProtectSheet: View {
    let path: String
    let isFolder: Bool
    let files: FilesModel
    let groups: [String]
    @State private var group = ""

    var body: some View {
        SheetFrame(title: "Protect \(path)", button: "Protect", files: files, isReady: group.isEmpty || FilesModel.groupError(group) == nil) {
            await files.protect(path: path, isFolder: isFolder, group: group)
        } content: {
            Text(isFolder ? "Shisa protects each file directly in this folder, and each new file that comes into it. It does not look in the folders below."
                : "Shisa encrypts the file and puts a link in its place. Each program that opens it then needs your Touch ID.")
                .fixedSize(horizontal: false, vertical: true)
            GroupField(title: "Group (optional)", name: $group, groups: groups)
        }
    }
}

private struct ApproveSheet: View {
    let target: FilesDialog.Target
    let files: FilesModel
    @State private var choice = ApproveTime.standard.command
    @State private var other = ""

    private var isOther: Bool { choice.isEmpty }
    private var time: String { isOther ? other : choice }

    var body: some View {
        SheetFrame(title: "Approve \(target.name)", button: "Approve", files: files, isReady: FilesModel.timeError(time) == nil) {
            await files.approve(target, time: time)
        } content: {
            Text("Every program of your user can read it until the time ends, or until you click Lock Now.").fixedSize(horizontal: false, vertical: true)
            HStack {
                Picker("Time", selection: $choice) {
                    ForEach(ApproveTime.choices) { Text($0.title).tag($0.command) }
                    Divider()
                    Text("Other…").tag("")
                }
                .fixedSize()
                if isOther {
                    TextField("Time", text: $other, prompt: Text("90s, 10m or 1h30m")).textFieldStyle(.roundedBorder).labelsHidden()
                }
            }
            if isOther, !other.isEmpty, let error = FilesModel.timeError(other) { Text(error).font(.callout).foregroundStyle(.red) }
        }
    }
}

private struct FillGroupSheet: View {
    let group: String?
    let files: FilesModel
    @State private var name = ""
    @State private var chosen: Set<String> = []
    @State private var closed: Set<String> = []

    private var target: String { group ?? name }

    var body: some View {
        SheetFrame(title: group.map { "Add files to the group \(GroupName.display($0))" } ?? "New group", button: group == nil ? "Make Group" : "Add", files: files,
                   isReady: !chosen.isEmpty && FilesModel.groupError(target) == nil) {
            await files.addToGroup(target, paths: chosen.sorted())
        } content: {
            if group == nil { GroupField(title: "Name of the group", name: $name, groups: []) }
            ScrollView {
                let entries = files.candidates(for: group).map { PathRow($0) }
                LazyVStack(alignment: .leading, spacing: 7) {
                    ForEach(PathRow.tree(entries, closed: closed)) { row in
                        if row.expandable {
                            TreeLabel(row: row, closed: $closed)
                        } else {
                            Toggle(isOn: Binding { chosen.contains(row.path) } set: {
                                if $0 { chosen.insert(row.path) } else { chosen.remove(row.path) }
                            }) {
                                Text(row.title).lineLimit(1).truncationMode(.middle).help(row.path)
                            }
                            .padding(.leading, CGFloat(row.depth) * 18)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
            .frame(height: 250)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
        }
    }
}

/// The app's own question before something is removed for good. Touch ID comes after it.
public struct PurgeQuestionView: View {
    let question: PurgeQuestion
    let files: FilesModel

    public init(question: PurgeQuestion, files: FilesModel) {
        self.question = question
        self.files = files
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(question.title, systemImage: "exclamationmark.triangle.fill").font(.headline)
            if question.isEmpty {
                Text("There is nothing to remove.")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(question.lines.enumerated()), id: \.offset) { line in
                            Text(line.element).font(line.offset == 0 ? .body : .system(.callout, design: .monospaced)).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 220)
                .fixedSize(horizontal: false, vertical: true)
                Text("You cannot undo this. Shisa then asks for Touch ID.")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { files.question = nil }.keyboardShortcut(.defaultAction)
                Button("Remove for Good", role: .destructive) { Task { await files.purge(question) } }.disabled(question.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}
