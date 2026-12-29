import ShisaClient
import SwiftUI

/// The status window (Mac app spec 5.5).
public struct MainWindowView: View {
    @Bindable var core: AppCore
    @State private var groupSearch = ""

    public init(core: AppCore) {
        self.core = core
    }

    public var body: some View {
        NavigationSplitView {
            PartList(core: core)
                .toolbar(removing: .sidebarToggle)
                .navigationSplitViewColumnWidth(min: 160, ideal: 180, max: 240)
        } detail: {
            VStack(spacing: 0) {
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
                OutcomeBar(actions: core.actions)
            }
            .navigationTitle(core.part.title)
            .toolbar {
                if let search {
                    ToolbarItem(placement: .principal) {
                        PathOrGroupSearchField(search: search)
                            .frame(width: 200)
                    }
                }
                ToolbarSpacer(.flexible)
                ToolbarItem {
                    Button("Lock Now", systemImage: "lock") { Task { await core.lockNow() } }
                        .labelStyle(.titleAndIcon)
                        .help("End all approvals (shisa lock)")
                        .keyboardShortcut("l")
                        .disabled(!core.model.state.isOpen)
                }
            }
        }
        .frame(minWidth: 760, minHeight: 480)
        .modifier(FilesDialogs(files: core.files, state: core.model.state))
        .sheet(isPresented: $core.showsUninstall, onDismiss: core.uninstall.startOver) { UninstallView(core: core) }
    }

    private var search: Binding<String>? {
        @Bindable var files = core.files
        @Bindable var activity = core.activity
        switch core.part {
        case .files: return $files.search
        case .groups: return $groupSearch
        case .activity: return $activity.search
        default: return nil
        }
    }

    @ViewBuilder private var content: some View {
        switch core.part {
        case .overview: OverviewView(core: core)
        case .files: FilesView(core: core)
        case .groups: GroupsView(core: core, search: groupSearch)
        case .activity: ActivityView(core: core)
        case .settings: SettingsView(core: core)
        case .about: AboutView(core: core)
        }
    }
}

struct PartList: View {
    let core: AppCore

    var body: some View {
        List(WindowPart.allCases, selection: Binding { core.part } set: { if let part = $0 { core.show(part) } }) { part in
            Label(part.title, systemImage: part.symbol).tag(part)
        }
    }
}
