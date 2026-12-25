import AppKit
import CoreGraphics
import Foundation

/// One screen as seen by the countdown layout logic. Kept value-typed so the
/// role selection can be tested without real displays.
struct CountdownScreenSpec: Equatable {
    let id: UInt32
    let name: String
    let frame: NSRect
    let isPrimary: Bool
}

enum CountdownScreenLayout {
    /// With multiple screens, the default presentation screen is the first
    /// non-primary display. With one screen there is no separate audience
    /// overlay; the presenter HUD itself can be expanded fullscreen.
    static func presentationScreenID(specs: [CountdownScreenSpec], preferredID: UInt32?) -> UInt32? {
        guard specs.count > 1 else { return nil }
        if let preferredID, specs.contains(where: { $0.id == preferredID }) {
            return preferredID
        }
        return specs.first(where: { !$0.isPrimary })?.id
    }

    /// The presenter controls stay on the primary display by default. If the
    /// user explicitly chose the primary display as the presentation screen,
    /// the presenter HUD moves to another display so the two roles never
    /// overlap.
    static func presenterScreenID(specs: [CountdownScreenSpec], presentationID: UInt32?) -> UInt32? {
        guard let primary = specs.first(where: { $0.isPrimary }) ?? specs.first else { return nil }
        if let presentationID, presentationID == primary.id, specs.count > 1,
           let other = specs.first(where: { $0.id != presentationID }) {
            return other.id
        }
        return primary.id
    }

    static func auxiliaryScreenIDs(
        specs: [CountdownScreenSpec],
        presentationID: UInt32?,
        presenterID: UInt32?
    ) -> [UInt32] {
        specs.map(\.id).filter { $0 != presentationID && $0 != presenterID }
    }
}

/// Semi-transparent audience surface. Fullscreen screens get huge digits and a
/// small title; auxiliary screens get the same view in compact form.
final class CountdownAudienceView: NSView {
    let compact: Bool
    let titleLabel = NSTextField(labelWithString: "课堂倒计时")
    let timeLabel = NSTextField(labelWithString: "00:00")
    let hintLabel = NSTextField(labelWithString: "")
    var backgroundAlpha: CGFloat = 0.5 {
        didSet { needsDisplay = true }
    }

    init(compact: Bool) {
        self.compact = compact
        super.init(frame: .zero)
        for label in [titleLabel, timeLabel, hintLabel] {
            label.alignment = .center
            label.drawsBackground = false
            label.isBordered = false
            label.isEditable = false
            label.isSelectable = false
            label.lineBreakMode = .byTruncatingTail
            addSubview(label)
        }
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.84)
        hintLabel.textColor = NSColor.white.withAlphaComponent(0.88)
        titleLabel.isHidden = compact
        hintLabel.isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor(calibratedWhite: 0.02, alpha: backgroundAlpha).setFill()
        if compact {
            NSBezierPath(roundedRect: bounds, xRadius: 18, yRadius: 18).fill()
        } else {
            bounds.fill()
        }
    }

    func apply(text: String, subtitle: String?, red: Bool, alpha: CGFloat) {
        timeLabel.stringValue = text
        timeLabel.textColor = red ? .systemRed : .white
        hintLabel.stringValue = subtitle ?? ""
        hintLabel.isHidden = (subtitle ?? "").isEmpty
        hintLabel.textColor = red ? .systemRed : NSColor.white.withAlphaComponent(0.88)
        backgroundAlpha = alpha
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 0, h > 0 else { return }
        if compact {
            titleLabel.isHidden = true
            let timeSize = max(20, min(w / 4.2, h * 0.56).rounded(.down))
            timeLabel.font = .monospacedDigitSystemFont(ofSize: timeSize, weight: .bold)
            let timeH = timeSize * 1.22
            let hasHint = !hintLabel.isHidden
            let hintSize = max(11, min(14, h * 0.10).rounded(.down))
            let hintH: CGFloat = hasHint ? hintSize * 1.35 : 0
            let gap: CGFloat = hasHint ? 2 : 0
            let total = timeH + gap + hintH
            let top = (h + total) / 2
            timeLabel.frame = NSRect(x: 8, y: top - timeH, width: w - 16, height: timeH)
            if hasHint {
                hintLabel.font = .systemFont(ofSize: hintSize)
                hintLabel.frame = NSRect(x: 8, y: top - timeH - gap - hintH, width: w - 16, height: hintH)
            }
        } else {
            titleLabel.isHidden = false
            let titleSize = max(16, min(30, h * 0.035).rounded(.down))
            titleLabel.font = .systemFont(ofSize: titleSize, weight: .medium)
            let titleH = titleSize * 1.3
            let titleY = h - max(36, h * 0.075) - titleH
            titleLabel.frame = NSRect(x: w * 0.08, y: titleY, width: w * 0.84, height: titleH)

            let timeSize = max(48, min(w / 5.4, h * 0.38).rounded(.down))
            timeLabel.font = .monospacedDigitSystemFont(ofSize: timeSize, weight: .bold)
            let timeH = timeSize * 1.2
            let timeY = (h - timeH) / 2 + h * 0.01
            timeLabel.frame = NSRect(x: w * 0.06, y: timeY, width: w * 0.88, height: timeH)

            if !hintLabel.isHidden {
                let hintSize = max(16, min(32, h * 0.03).rounded(.down))
                hintLabel.font = .systemFont(ofSize: hintSize)
                let hintH = hintSize * 1.35
                hintLabel.frame = NSRect(x: w * 0.08, y: timeY - hintH - h * 0.035, width: w * 0.84, height: hintH)
            }
        }
    }
}
