import AppKit
import SwiftUI
import ShisaRelease

struct SettingsView: View {
    private enum Page { case general, configurations }

    let core: AppCore
    @State private var page: Page = .general

    var body: some View {
        Form {
            switch page {
            case .general: general
            case .configurations: VaultSettingsView(model: core.settings)
            }
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Settings", selection: $page) {
                    Text("General").tag(Page.general)
                    Text("Configurations").tag(Page.configurations)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
        }
    }

    @ViewBuilder private var general: some View {
        Section("Menu bar") { MenuBarIconChoice(model: core.model) }
        Section("Notifications") { NotificationChoice(core: core) }
        if let status = core.updates.channels {
            Section("Update channel") { UpdateChannelChoice(model: core.updates, status: status) }
        }
        BackupSettingsView(model: core.backups, platform: core.platform)
        Section("Shisa app") {
            LabeledContent {
                Button("Quit Shisa") { core.platform.quit() }
                    .disabled(core.settings.isBusy || core.backups.isWorking)
            } label: {
                Text("Quit the app")
                Text("Your files stay protected. The app starts again at the next login, or when it must tell you something.")
            }
        }
    }
}

struct UpdateChannelChoice: View {
    let model: UpdateModel
    let status: TrustStore.SwitchStatus
    @State private var destination: ReleaseChannel?

    var body: some View {
        LabeledContent("Installed channel", value: status.installed.channel.name)
        if let request = status.request {
            LabeledContent("Requested channel", value: request.destination.channel.name)
            VStack(alignment: .leading, spacing: 8) {
                Text(reason(request))
                Text("\(status.installed.channel.name) updates are paused.")
                HStack {
                    Button("Retry", action: model.retrySwitch).disabled(model.checkingChannel || status.updateInProgress)
                    Button("Cancel Switch", action: model.cancelSwitch).disabled(status.updateInProgress)
                }
            }
        } else {
            Picker("Select update channel", selection: Binding(
                get: { status.installed.channel },
                set: { channel in
                    if channel != status.installed.channel { destination = channel }
                }
            )) {
                ForEach(ReleaseChannel.allCases, id: \.self) { channel in
                    Text(channel.name).tag(channel)
                }
            }
            .pickerStyle(.menu)
            .disabled(status.updateInProgress)
            .confirmationDialog("Change the update channel?", isPresented: Binding(
                get: { destination != nil }, set: { if !$0 { destination = nil } }
            ), titleVisibility: .visible, presenting: destination) { channel in
                Button("Switch to \(channel.name)") { model.switchTo(channel) }
                Button("Cancel", role: .cancel) {}
            } message: { channel in
                Text("\(status.installed.channel.name) updates will pause. Shisa will check for a newer \(channel.rawValue) build.")
            }
        }
        if let error = model.channelError {
            Text(error).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func reason(_ request: TrustStore.SwitchRequest) -> String {
        if status.updateInProgress { return "A \(request.destination.channel.rawValue) update is in progress." }
        if model.checkingChannel { return "Checking for a newer \(request.destination.channel.rawValue) build." }
        return status.reason ?? "Waiting for a newer \(request.destination.channel.rawValue) build."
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
