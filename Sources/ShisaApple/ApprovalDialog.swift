import AppKit
import LocalAuthentication
import ShisaCore
import SwiftUI

@MainActor
final class ApprovalDialog {
    private let authentication: AuthenticationContext
    private let countdown = TimedUnlock.countdown
    private let presentation: ApprovalPresentation
    private var panel: NSPanel?
    private var reply: CheckedContinuation<ApprovalResult, Never>?
    private var attempt = 0
    private var lockObserver: (any NSObjectProtocol)?

    init(authentication: AuthenticationContext, presentation: ApprovalPresentation) {
        self.authentication = authentication
        self.presentation = presentation
        authentication.selectedSeconds = presentation.accessSeconds
    }

    func begin(_ reply: CheckedContinuation<ApprovalResult, Never>, onStart: @Sendable () -> Void) {
        self.reply = reply
        guard !Task.isCancelled else { return cancel() }
        if authentication.allowsInteraction {
            lockObserver = DistributedNotificationCenter.default().addObserver(
                forName: ScreenSession.lockedNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.screenLocked() }
            }
            let context = authentication.embeddedContext()
            guard !ScreenSession.isLocked else { return screenLocked() }
            show(context)
            if context != nil { evaluate(embedded: true) }
        } else {
            evaluate(embedded: false)
        }
        onStart()
    }

    private func show(_ context: LAContext?) {
        let view = ApprovalView(presentation: presentation, countdown: countdown, context: context, fallback: { [weak self] in
            self?.useSystemDialog()
        }, cancel: { [weak self] in
            self?.cancel()
        }, changeSeconds: { [weak self] seconds in
            self?.authentication.selectedSeconds = seconds
        }, selection: authentication.selectedSeconds)
        let host = NSHostingView(rootView: view)
        host.safeAreaRegions = []
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                            styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Shisa"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.contentView = host
        panel.center()
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
    }

    private func useSystemDialog() {
        guard reply != nil, panel != nil else { return }
        dismiss()
        authentication.useSystemDialog()
        evaluate(embedded: false)
    }

    private func evaluate(embedded: Bool) {
        attempt += 1
        let current = attempt
        authentication.evaluate { [weak self] result in
            Task { @MainActor in
                guard let self, self.reply != nil, current == self.attempt else { return }
                if embedded, case .failed = result {
                    self.dismiss()
                    self.show(nil)
                    return
                }
                self.finish(result == .approved && ScreenSession.isLocked ? .screenLocked : result)
            }
        }
    }

    private func screenLocked() {
        guard reply != nil else { return }
        authentication.invalidate()
        finish(.screenLocked)
    }

    func cancel() {
        guard reply != nil else { return }
        authentication.invalidate()
        finish(.cancelled)
    }

    private func dismiss() {
        panel?.close()
        panel = nil
    }

    private func finish(_ result: ApprovalResult) {
        dismiss()
        if let lockObserver {
            DistributedNotificationCenter.default().removeObserver(lockObserver)
            self.lockObserver = nil
        }
        reply?.resume(returning: result)
        reply = nil
    }
}
