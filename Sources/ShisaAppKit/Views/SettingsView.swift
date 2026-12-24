import AppKit
import SwiftUI

struct SettingsView: View {
    let core: AppCore

    var body: some View {
        Form {
            Section("Menu bar") { MenuBarIconChoice(model: core.model) }
            Section("Notifications") { NotificationChoice(core: core) }
            Section("Shisa app") {
                LabeledContent {
                    Button("Quit Shisa") { core.platform.quit() }
                } label: {
                    Text("Quit the app")
                    Text("Your files stay protected. The app starts again at the next login, or when it must tell you something.")
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// The switch for the menu bar icon, in the Settings part and in the setup assistant.
struct MenuBarIconChoice: View {
    @Bindable var model: AppModel
    var showsHelp = true

    var body: some View {
        Toggle(isOn: $model.showsMenuBarIcon) {
            Text("Show the Shisa icon in the menu bar")
            Text("The icon shows when files are open and when there is a problem. Its menu has Lock Now.")
        }
        .toggleStyle(.switch)
        if showsHelp {
            Text("To hide the icon, use this setting and not the Shisa switch in Login Items. That switch also stops the daemon, and then no program can read your protected files.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct NotificationChoice: View {
    let core: AppCore

    var body: some View {
        HStack {
            if core.setup.isAskingForNotifications {
                ProgressView().controlSize(.small)
                Text("Choose Allow in the macOS notification prompt.")
            } else {
                switch core.setup.notificationPermission {
                case .notAsked:
                    Button("Allow Notifications") { Task { await core.setup.allowNotifications() } }
                case .refused, .hidden:
                    Button("Open Notifications") { core.platform.openSettings(.notifications) }
                    Text("Shisa alerts are off.").foregroundStyle(.secondary)
                case .allowed:
                    Text("Notifications are allowed.").foregroundStyle(.secondary)
                case nil:
                    ProgressView().controlSize(.small)
                }
            }
        }
        .task { await core.setup.refreshNotificationPermission() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await core.setup.refreshNotificationPermission() }
        }
    }
}
