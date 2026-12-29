import ShisaCore
import SwiftUI

struct EditGroupsSheet: View {
    let rows: [FileRow]
    let files: FilesModel
    let groups: [String]
    @State private var draft: GroupMembershipDraft
    @State private var query = ""
    @FocusState private var isFieldFocused: Bool

    init(rows: [FileRow], files: FilesModel, groups: [String]) {
        self.rows = rows
        self.files = files
        self.groups = groups
        _draft = State(initialValue: GroupMembershipDraft(rows: rows))
    }

    private var suggestions: [String] {
        guard !query.isEmpty else { return groups }
        return groups.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    private var canCreate: Bool {
        GroupName.isValid(query) && !groups.contains(query) && !draft.groups.contains(query)
    }

    var body: some View {
        SheetFrame(title: "Edit Groups", button: "Save", files: files,
                   isReady: draft.hasChanges && query.isEmpty, hasDefaultAction: query.isEmpty) {
            await files.saveGroups(draft)
        } content: {
            Text(rows.count == 1 ? rows.first?.name ?? "" : "\(rows.count) files")
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(.secondary)
            chips
                .overlay(alignment: .topLeading) {
                    if draft.groups.isEmpty { Text("No groups selected").foregroundStyle(.secondary) }
                }
            VStack(alignment: .leading, spacing: 6) {
                TextField("Group name", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .focused($isFieldFocused)
                    .onSubmit { stage(query) }
                suggestionList
            }
        }
        .onAppear { isFieldFocused = true }
    }

    private var chips: some View {
        ScrollView {
            GroupChipLayout {
                ForEach(draft.groups, id: \.self) { group in
                    let label = GroupName.display(group)
                    let partial = !draft.containsAllFiles(group)
                    HStack(spacing: 5) {
                        if partial {
                            Image(systemName: "circle.lefthalf.filled")
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Some selected files")
                                .help("Some selected files are in this group")
                        }
                        Text(label).lineLimit(1).truncationMode(.middle).help(label)
                        Button("Remove \(label)", systemImage: "xmark.circle.fill") { draft.remove(group) }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help("Remove \(label)")
                    }
                    .font(.callout)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.quaternary, in: .capsule)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: 82)
    }

    private var suggestionList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if !query.isEmpty, let error = FilesModel.groupError(query) {
                    Text(error).font(.callout).foregroundStyle(.red)
                } else if query.isEmpty && groups.isEmpty {
                    Text("Type a name and press Return to create a group.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(4)
                }
                ForEach(suggestions, id: \.self) { group in
                    let isSelected = draft.containsAllFiles(group)
                    suggestion(GroupName.display(group), image: isSelected ? "checkmark" : "plus") { stage(group) }
                        .disabled(isSelected)
                }
                if canCreate {
                    suggestion("Create “\(GroupName.display(query))”", image: "plus.circle") { stage(query) }
                }
            }
            .padding(4)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: 160)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
    }

    private func suggestion(_ title: String, image: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: image)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
        }
        .buttonStyle(.borderless)
        .help(title)
    }

    private func stage(_ group: String) {
        guard GroupName.isValid(group) else { return }
        draft.add(group)
        query = ""
        isFieldFocused = true
    }
}

private struct GroupChipLayout: Layout {
    private let spacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = frames(in: proposal.width ?? .infinity, for: subviews)
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames(in: bounds.width, for: subviews)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), anchor: .topLeading,
                       proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(in width: CGFloat, for subviews: Subviews) -> [CGRect] {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var height: CGFloat = 0
        return subviews.map { view in
            let size = view.sizeThatFits(ProposedViewSize(width: width.isFinite ? width : nil, height: nil))
            if x > 0, x + size.width > width {
                x = 0
                y += height + spacing
                height = 0
            }
            let frame = CGRect(x: x, y: y, width: size.width, height: size.height)
            x += size.width + spacing
            height = max(height, size.height)
            return frame
        }
    }
}
