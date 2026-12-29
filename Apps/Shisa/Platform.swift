import AppKit
import FSKit
import ServiceManagement
import ShisaAppKit
import ShisaClient
import ShisaCore

/// The pasteboard for the recovery key: marked as concealed for clipboard managers, and only on this Mac.
@MainActor
final class ConcealedPasteboard: KeyPasteboard {
    private static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    private let pasteboard = NSPasteboard.general

    var changeCount: Int { pasteboard.changeCount }

    func copyConcealed(_ text: String) -> Int {
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        pasteboard.setString(text, forType: .string)
        pasteboard.setString("", forType: Self.concealed)
        return pasteboard.changeCount
    }

    func clear() { pasteboard.clearContents() }
}

@MainActor
final class Platform: AppPlatform {
    var windows: Windows?
    var checkUpdates: () -> Void = {}
    private let agents: BackgroundAgents

    init(agents: BackgroundAgents) {
        self.agents = agents
    }

    var daemonAgent: AgentState { agents.daemon.state }
    var appAgent: AgentState { agents.app.state }

    func registerMissingAgents() -> [String] {
        agents.registerMissing().all.map(registrationLine)
    }

    func restartDaemonAgent() -> String {
        registrationLine(agents.restartDaemon())
    }

    private func registrationLine(_ outcome: BackgroundAgents.Outcome) -> String {
        "\(outcome.label): \(outcome.failure ?? outcome.state.name)"
    }

    func probeFileSystem() async -> FileSystemProbe.Result {
        await OffMain.value { FileSystemProbe().probe() }
    }

    func openSettings(_ pane: SettingsPane) {
        switch pane {
        case .loginItems: SMAppService.openSystemSettingsLoginItems()
        case .fileSystemExtensions:
            if !FSClient.shared.openFileSystemExtensionsSettings() {
                openLink("x-apple.systempreferences:com.apple.ExtensionsPreferences?extensionPointIdentifier=com.apple.fskit.fsmodule")
            }
        case .notifications:
            openLink("x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(BuildIdentity.current.app)")
        }
    }

    private func openLink(_ text: String) {
        if let url = URL(string: text) { NSWorkspace.shared.open(url) }
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func openGuide() {
        if let guide = Bundle.main.url(forResource: "user-guide", withExtension: "html") { open(guide) }
    }

    func open(_ url: URL) { NSWorkspace.shared.open(url) }
    func openWindow(_ part: WindowPart) { windows?.showMain(part, check: nil) }
    func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }

    func chooseFile(title: String, button: String, folders: Bool) async -> URL? {
        let panel = NSOpenPanel()
        panel.message = title
        panel.prompt = button
        panel.canChooseFiles = !folders
        panel.canChooseDirectories = folders
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.resolvesAliases = false
        panel.treatsFilePackagesAsDirectories = true
        panel.directoryURL = URL(filePath: NSHomeDirectory())
        return await choose(in: panel, attachedTo: windows?.mainWindow)
    }

    private static var iCloudDriveRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Mobile Documents/com~apple~CloudDocs", directoryHint: .isDirectory)
    }

    var iCloudDriveFolder: URL? {
        let root = Self.iCloudDriveRoot
        let values = try? root.resourceValues(forKeys: [.isDirectoryKey, .isUbiquitousItemKey, .ubiquitousItemIsExcludedFromSyncKey])
        guard values?.isDirectory == true, values?.ubiquitousItemIsExcludedFromSync != true,
              FileManager.default.ubiquityIdentityToken != nil || values?.isUbiquitousItem == true else { return nil }
        return root
    }

    func isInICloudDrive(_ folder: URL) -> Bool {
        let resolved = folder.resolvingSymlinksInPath().standardizedFileURL
        guard let values = try? resolved.resourceValues(forKeys: [.isDirectoryKey, .isUbiquitousItemKey, .ubiquitousItemIsExcludedFromSyncKey]),
              values.isDirectory == true, values.ubiquitousItemIsExcludedFromSync != true else { return false }
        if values.isUbiquitousItem == true { return true }
        guard let root = iCloudDriveFolder else { return false }
        return resolved.pathComponents.starts(with: root.resolvingSymlinksInPath().standardizedFileURL.pathComponents)
    }

    func chooseBackupFolder(startingAt folder: URL?) async -> URL? {
        let panel = NSOpenPanel()
        panel.message = "Choose or create a folder for your encrypted vault backups."
        panel.prompt = "Choose Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = folder ?? FileManager.default.homeDirectoryForCurrentUser
        return await choose(in: panel, attachedTo: NSApp.keyWindow)
    }

    private func choose(in panel: NSOpenPanel, attachedTo window: NSWindow?) async -> URL? {
        let answer = if let window { await panel.beginSheetModal(for: window) } else { await panel.begin() }
        return answer == .OK ? panel.url : nil
    }

    func openSetup() { windows?.showSetup() }
    func closeSetup() { windows?.closeSetup() }
    func checkForUpdates() { checkUpdates() }
    func quit() { NSApp.terminate(nil) }
}
