import AppKit
import ShisaCore

let layout = InstallLayout()

@MainActor func showAlert(_ title: String, _ text: String) {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = title
    alert.informativeText = text
    NSApp.activate()
    alert.runModal()
}

@MainActor
final class Launcher: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        guard FileManager.default.isExecutableFile(atPath: layout.appExecutable) else {
            showAlert("Shisa is not installed", "There is no Shisa app at \(layout.appPath). Install Shisa again with its pkg.")
            NSApp.terminate(nil)
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = [AppArguments.openWindow]
        configuration.createsNewApplicationInstance = true
        configuration.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: URL(filePath: layout.appPath), configuration: configuration) { _, error in
            let problem = error?.localizedDescription
            Task { @MainActor in
                if let problem { showAlert("Shisa did not open", problem) }
                NSApp.terminate(nil)
            }
        }
    }
}

let launcher = Launcher()
NSApplication.shared.delegate = launcher
NSApplication.shared.setActivationPolicy(.accessory)
NSApplication.shared.run()
