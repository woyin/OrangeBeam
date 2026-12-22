import AppKit
import Foundation

/// Reusable, non-activating reminder shown at the top-right of the primary
/// screen. The panel is created lazily and hides itself after five seconds.
final class ToastPresenter {
    private var panel: OverlayPanel?
    private var label: NSTextField?
    private var until = Date.distantPast

    var text: String { label?.stringValue ?? "" }
    var isShowing: Bool { panel?.isVisible ?? false }
    var expiresAt: Date { until }

    func show(_ text: String, now: Date = Date()) {
        // The primary display (with the menu bar) is usually the presenter's
        // laptop in extended mode; in mirrored mode the audience sees it too.
        guard let screen = NSScreen.screens.first else { return }
        let size = NSSize(width: 360.0, height: 64.0)
        let frame = screen.frame
        let origin = NSPoint(
            x: frame.origin.x + frame.size.width - size.width - 24.0,
            y: frame.origin.y + frame.size.height - size.height - 24.0
        )
        if panel == nil {
            let created = OverlayPanel(
                contentRect: NSRect(origin: origin, size: size),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: true
            )
            created.isReleasedWhenClosed = false
            created.isOpaque = false
            created.backgroundColor = NSColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 0.85)
            created.hasShadow = true
            created.ignoresMouseEvents = true
            created.hidesOnDeactivate = false
            // Above the black screen too, so a reminder is never hidden.
            created.level = overlayAboveScreenSaverLevel
            created.collectionBehavior = [
                .canJoinAllSpaces,
                .fullScreenAuxiliary,
                .stationary,
                .ignoresCycle,
            ]
            created.animationBehavior = .none
            let label = NSTextField(labelWithString: "")
            label.font = NSFont.boldSystemFont(ofSize: 22.0)
            label.textColor = .white
            label.alignment = .center
            label.frame = NSRect(x: 12.0, y: 16.0, width: size.width - 24.0, height: 32.0)
            created.contentView?.addSubview(label)
            panel = created
            self.label = label
        }
        if let panel, let label {
            label.stringValue = text
            panel.setFrameOrigin(origin)
            panel.orderFrontRegardless()
        }
        until = now.addingTimeInterval(5.0)
    }

    func expireIfNeeded(now: Date = Date()) {
        guard let panel, panel.isVisible, now >= until else { return }
        panel.orderOut(nil)
    }

    func retire() {
        panel?.orderOut(nil)
    }
}
