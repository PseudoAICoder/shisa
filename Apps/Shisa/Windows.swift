import AppKit
import ShisaAppKit
import ShisaCore
import SwiftUI

/// The status window and the setup assistant. The app has a Dock icon and a menu only while one of them is open.
@MainActor
final class Windows: NSObject {
    private let core: AppCore
    private var main: NSWindow?
    private var setup: NSWindow?
    private var mainFrame: NSRect?

    init(core: AppCore) {
        self.core = core
    }

    func showMain(_ part: WindowPart, check: String?) {
        core.show(part, check: check)
        let window = main ?? makeWindow(MainWindowView(core: core), title: BuildIdentity.productName, resizable: true)
        if main == nil {
            if let mainFrame {
                window.setFrame(mainFrame, display: false)
            } else {
                window.setContentSize(NSSize(width: 860, height: 600))
                window.center()
            }
        }
        main = window
        bringToFront(window)
    }

    func showSetup() {
        let window = setup ?? makeWindow(SetupView(core: core), title: "Set Up \(BuildIdentity.productName)", resizable: false)
        if setup == nil {
            window.contentView?.layoutSubtreeIfNeeded()
            window.setContentSize(window.contentView?.fittingSize ?? window.frame.size)
            window.center()
        }
        setup = window
        protectKey()
        bringToFront(window)
    }

    func closeSetup() {
        setup?.performClose(nil)
    }

    /// The state of the recovery key changed. A key always gets a window, also when the user closed the assistant while
    /// the daemon made the vault.
    func keyChanged() {
        protectKey()
        if setup == nil, core.setup.keyFlow.key != nil { showSetup() }
    }

    /// Keeps the recovery key out of screen captures that honor the sharing type of a window.
    private func protectKey() {
        setup?.sharingType = core.setup.keyFlow.holdsKey ? .none : .readOnly
    }

    var mainWindow: NSWindow? { main?.isVisible == true ? main : nil }

    var isSetupOpen: Bool { setup != nil }

    var hasOpenWindow: Bool { [main, setup].contains { $0?.isVisible == true || $0?.isMiniaturized == true } }

    private func makeWindow(_ view: some View, title: String, resizable: Bool) -> NSWindow {
        let window = HostedWindow.make(view, title: title, resizable: resizable)
        window.delegate = self
        return window
    }

    private func bringToFront(_ window: NSWindow) {
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        Self.activate()
    }

    /// Directly after a start, macOS can ignore the first requests of an app to come to the front.
    static func activate(attempts: Int = 5) {
        guard attempts > 0, !NSApp.isActive else { return }
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { activate(attempts: attempts - 1) }
    }
}

extension Windows: NSWindowDelegate {
    func windowShouldClose(_ window: NSWindow) -> Bool {
        guard window === setup, core.setup.keyFlow.key != nil else { return true }
        return KeyWarning.confirm("Close without the recovery key?", button: "Close Anyway")
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === setup {
            setup = nil
            core.setup.endRun()
            if core.setup.keyFlow.key != nil { Task { await core.setup.abandonKey() } }
        }
        if window === main {
            mainFrame = window.frame
            main = nil
        }
        DispatchQueue.main.async {
            withExtendedLifetime(window) { if !self.hasOpenWindow { NSApp.setActivationPolicy(.accessory) } }
        }
    }
}

@MainActor
enum KeyWarning {
    static func confirm(_ question: String, button: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = question
        alert.informativeText = "Shisa cannot show this key again. If you did not store it, you must create the vault again."
        alert.addButton(withTitle: "Go Back")
        alert.addButton(withTitle: button).hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
}
