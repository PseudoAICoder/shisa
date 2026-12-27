import AppKit
import SwiftUI

struct SettingsDial: NSViewRepresentable {
    let title: String
    let seconds: Int
    let maximum: Int
    let revision: UInt
    let begin: () -> UInt
    let change: (Int) -> Void
    @Environment(\.isEnabled) private var enabled

    func makeNSView(context: Context) -> DialView {
        DialView()
    }

    func updateNSView(_ view: DialView, context: Context) {
        view.configure(title: title, seconds: seconds, maximum: maximum, revision: revision,
                       enabled: enabled, begin: begin, change: change)
    }

    static func dismantleNSView(_ view: DialView, coordinator: ()) {
        view.stop()
    }

    final class DialView: NSView {
        private var motion = SettingsDialMotion()
        private var seconds = 1
        private var maximum = 1
        private var revision: UInt = 0
        private var enabled = false
        private var dragging = false
        private var pointerDisassociated = false
        private var trackingScroll = false
        private var coastingTimer: Timer?
        private var lastFrame: TimeInterval = 0
        private var begin: () -> UInt = { 0 }
        private var change: (Int) -> Void = { _ in }

        override var acceptsFirstResponder: Bool { enabled }
        override var focusRingMaskBounds: NSRect { bounds.insetBy(dx: 1, dy: 2) }

        func configure(title: String, seconds: Int, maximum: Int, revision: UInt, enabled: Bool,
                       begin: @escaping () -> UInt, change: @escaping (Int) -> Void) {
            if revision != self.revision || seconds != self.seconds || !enabled { stop() }
            let cursorChanged = self.enabled != enabled
            self.revision = revision
            self.seconds = seconds
            self.maximum = maximum
            self.enabled = enabled
            self.begin = begin
            self.change = change
            if cursorChanged { window?.invalidateCursorRects(for: self) }

            setAccessibilityElement(true)
            setAccessibilityRole(.slider)
            setAccessibilityLabel(title + " dial")
            setAccessibilityValue(seconds)
            setAccessibilityMinValue(1)
            setAccessibilityMaxValue(maximum)
            setAccessibilityEnabled(enabled)
            needsDisplay = true
        }

        override func resetCursorRects() {
            if enabled { addCursorRect(bounds, cursor: .openHand) }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            stop()
            NotificationCenter.default.removeObserver(self)
            if let newWindow {
                for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
                    NotificationCenter.default.addObserver(self, selector: #selector(interrupted(_:)),
                                                           name: name, object: newWindow)
                }
                NotificationCenter.default.addObserver(self, selector: #selector(interrupted(_:)),
                                                       name: NSApplication.didResignActiveNotification, object: nil)
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidHide() {
            stop()
            super.viewDidHide()
        }

        override func mouseDown(with event: NSEvent) {
            guard enabled else { return }
            startInput()
            window?.makeFirstResponder(self)
            dragging = true
            if CGAssociateMouseAndMouseCursorPosition(0) == .success {
                pointerDisassociated = true
                NSCursor.hide()
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard dragging else { return }
            let next = motion.drag(event.deltaX, at: event.timestamp, seconds: seconds, maximum: maximum)
            update(next)
        }

        override func mouseUp(with event: NSEvent) {
            guard dragging else { return }
            restorePointer()
            motion.release(at: event.timestamp)
            if motion.isCoasting {
                lastFrame = ProcessInfo.processInfo.systemUptime
                let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
                    guard let self else {
                        timer.invalidate()
                        return
                    }
                    MainActor.assumeIsolated { self.coast() }
                }
                coastingTimer = timer
                RunLoop.main.add(timer, forMode: .common)
            }
            needsDisplay = true
        }

        override func scrollWheel(with event: NSEvent) {
            let momentum = !event.momentumPhase.isEmpty
            let delta = event.scrollingDeltaX
            let horizontal = delta != 0 && abs(delta) >= abs(event.scrollingDeltaY)
            let phaseOnly = trackingScroll && delta == 0 && event.scrollingDeltaY == 0
            guard enabled, horizontal || phaseOnly else {
                if trackingScroll && !momentum { stop() }
                super.scrollWheel(with: event)
                return
            }
            if momentum {
                guard trackingScroll else { return }
            } else if !trackingScroll || event.phase.contains(.began) {
                startInput()
                trackingScroll = true
            }

            let next = motion.scroll(-delta, at: event.timestamp, seconds: seconds, maximum: maximum)
            update(next)
            let atBound = (delta > 0 && next == 1) || (delta < 0 && next == maximum)
            if (momentum && atBound)
                || event.phase.contains(.cancelled) || event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) {
                stop()
            }
        }

        override func keyDown(with event: NSEvent) {
            switch event.specialKey {
            case .leftArrow: adjust(increasing: false)
            case .rightArrow: adjust(increasing: true)
            default:
                if event.charactersIgnoringModifiers == "\u{1b}" { cancelOperation(nil) }
                else { super.keyDown(with: event) }
            }
        }

        override func cancelOperation(_ sender: Any?) {
            if dragging || motion.isCoasting || trackingScroll { stop() }
            else { super.cancelOperation(sender) }
        }

        override func accessibilityPerformIncrement() -> Bool {
            adjust(increasing: true)
        }

        override func accessibilityPerformDecrement() -> Bool {
            adjust(increasing: false)
        }

        override func drawFocusRingMask() {
            NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 4, yRadius: 4).fill()
        }

        override func draw(_ dirtyRect: NSRect) {
            let frame = focusRingMaskBounds
            let bezel = NSBezierPath(roundedRect: frame, xRadius: 4, yRadius: 4)
            NSColor.controlBackgroundColor.setFill()
            bezel.fill()
            NSColor.separatorColor.setStroke()
            bezel.stroke()

            NSGraphicsContext.saveGraphicsState()
            bezel.addClip()
            let center = frame.midX
            let spacing: CGFloat = 5
            let whole = seconds % 5
            let offset = (CGFloat(whole) + motion.remainder) * spacing
            let visibleTicks = Int(frame.width / (2 * spacing)) + 5
            for tick in -visibleTicks...visibleTicks {
                let x = center + CGFloat(tick) * spacing - offset
                let delta = tick - whole
                let inRange = delta >= 1 - seconds && delta <= maximum - seconds
                let color = inRange && enabled ? NSColor.secondaryLabelColor : NSColor.quaternaryLabelColor
                color.setStroke()
                let height: CGFloat = tick.isMultiple(of: 5) ? 11 : 5
                drawLine(x: x, y: frame.midY - height / 2, height: height, width: 1)
            }
            (enabled ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor).setStroke()
            drawLine(x: center, y: frame.minY + 2, height: frame.height - 4, width: 1.5)
            NSGraphicsContext.restoreGraphicsState()
            if window?.firstResponder === self {
                NSGraphicsContext.saveGraphicsState()
                NSFocusRingPlacement.only.set()
                drawFocusRingMask()
                NSGraphicsContext.restoreGraphicsState()
            }
        }

        private func drawLine(x: CGFloat, y: CGFloat, height: CGFloat, width: CGFloat) {
            let line = NSBezierPath()
            line.move(to: NSPoint(x: x, y: y))
            line.line(to: NSPoint(x: x, y: y + height))
            line.lineWidth = width
            line.stroke()
        }

        @discardableResult
        private func adjust(increasing: Bool) -> Bool {
            guard enabled else { return false }
            startInput()
            if increasing && seconds < maximum { update(seconds + 1) }
            if !increasing && seconds > 1 { update(seconds - 1) }
            return true
        }

        private func startInput() {
            stop()
            revision = begin()
        }

        private func coast() {
            let now = ProcessInfo.processInfo.systemUptime
            let next = motion.coast(for: now - lastFrame, seconds: seconds, maximum: maximum)
            lastFrame = now
            update(next)
            if !motion.isCoasting { stop() }
        }

        private func update(_ value: Int) {
            needsDisplay = true
            guard seconds != value else { return }
            seconds = value
            setAccessibilityValue(value)
            NSAccessibility.post(element: self, notification: .valueChanged)
            change(value)
        }

        private func restorePointer() {
            dragging = false
            if pointerDisassociated {
                CGAssociateMouseAndMouseCursorPosition(1)
                NSCursor.unhide()
                pointerDisassociated = false
            }
        }

        @objc private func interrupted(_ notification: Notification) { stop() }

        func stop() {
            restorePointer()
            coastingTimer?.invalidate()
            coastingTimer = nil
            trackingScroll = false
            motion = SettingsDialMotion()
            needsDisplay = true
        }
    }
}
