import ShisaClient
import ShisaCore
import SwiftUI

struct GroupsView: View {
    let core: AppCore
    let search: String

    private var files: FilesModel { core.files }
    private var isOff: Bool { !core.model.state.isOpen || core.actions.isBusy }

    var body: some View {
        let groups = files.groupSections(matching: search)
        VStack(spacing: 0) {
            HStack {
                Button("New Group…", systemImage: "plus") { files.dialog = .fillGroup(nil) }
                    .disabled(isOff || files.candidates(for: nil).isEmpty)
                Spacer()
            }
            .padding(12)
            Divider()
            Form {
                ForEach(groups, content: section)
            }
            .formStyle(.grouped)
            .overlay { if groups.isEmpty { empty } }
        }
        .task { await core.model.refresh() }
    }

    private func section(_ section: FilesModel.GroupSection) -> some View {
        let group = section.group
        return Section {
            Toggle("Unlock all files in this group when I unlock one", isOn: Binding { group.unlockTogether } set: { together in
                Task { await files.setUnlockTogether(group.name, together) }
            })
            .toggleStyle(.switch)
            ForEach(section.members, id: \.entry.file.id) { item in
                let isOpen = item.isOpen(at: core.model.state.now)
                HStack {
                    Image(systemName: isOpen ? "lock.open" : "lock")
                        .foregroundStyle(isOpen ? Color.orange : .secondary)
                        .accessibilityLabel(isOpen ? "Open" : "Locked")
                    Text(item.entry.displayPath).lineLimit(1).truncationMode(.middle).help(item.entry.displayPath)
                    Spacer()
                    if let path = item.entry.links.first?.path {
                        Button("Remove from the group", systemImage: "minus.circle") { Task { await files.removeFromGroup(group.name, path: path) } }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help("Remove from the group \(GroupName.display(group.name))")
                            .accessibilityLabel("Remove \(item.entry.displayPath) from the group \(GroupName.display(group.name))")
                    }
                }
            }
            HStack {
                Button("Add Files…") { files.dialog = .fillGroup(group.name) }.disabled(files.candidates(for: group.name).isEmpty)
                Button("Approve for…") { files.dialog = .approve(.group(group.name)) }.disabled(section.members.isEmpty)
            }
        } header: {
            HStack(alignment: .firstTextBaseline) {
                Text(GroupName.display(group.name))
                Button("Delete group \(GroupName.display(group.name))", systemImage: "trash", role: .destructive) {
                    Task { await files.deleteGroup(group.name) }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Delete the group \(GroupName.display(group.name)). Its files stay protected.")
                Text(GroupText.fileCount(group.files)).font(.callout).foregroundStyle(.secondary)
            }
        }
        .disabled(isOff)
    }

    @ViewBuilder private var empty: some View {
        if core.model.state.isOpen && !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ContentUnavailableView.search(text: search)
        } else {
            ContentUnavailableView("No groups", systemImage: WindowPart.groups.symbol,
                                   description: Text(core.model.state.isOpen ? "Put files that you use together in a group." : core.model.state.line))
        }
    }
}
