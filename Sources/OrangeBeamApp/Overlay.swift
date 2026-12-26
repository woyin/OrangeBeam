import AppKit
import CoreGraphics
import Foundation
import OrangeBeamCore
import QuartzCore

/// ScreenSaver window level, and one step higher for countdown/toast panels
/// that must stay visible above the black screen.
let overlayScreenSaverLevel = NSWindow.Level(
    rawValue: Int(CGWindowLevelForKey(.screenSaverWindow))
)
let overlayAboveScreenSaverLevel = NSWindow.Level(
    rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 1
)

/// Logical (points) rectangle of an AppKit frame, in the global space the
/// presentation code works in.
func screenRect(_ frame: NSRect) -> Rect {
    Rect(
        x: Double(frame.origin.x),
        y: Double(frame.origin.y),
        width: Double(frame.size.width),
        height: Double(frame.size.height)
    )
}

/// The one rule for which display owns a global point: the half-open
/// rectangle in logical points, so a shared edge belongs to exactly one.
func overlayContains(_ rect: Rect, _ point: CGPoint) -> Bool {
    rect.localPoint(Point(x: Double(point.x), y: Double(point.y))) != nil
}

func screenDisplayID(_ screen: NSScreen) -> UInt32 {
    (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
        .uint32Value ?? 0
}

/// Box effect content in view coordinates.
enum BoxDraw: Equatable {
    case none
    case aim(CGPoint)
    case anchor(CGPoint)
    case rect(CGRect)
}

/// Everything that changes the uniform background, versus the small region
/// whose pixels differ from it. Only a background change needs a full repaint.
struct OverlayLook: Equatable {
    let black: Bool
    let effect: Effect
    let shade: CGFloat
    let zoom: CGFloat
    let laserSize: CGFloat
    let boxBorder: CGFloat
    /// Outside the feature is dimmed (spotlight, magnifier, box) or clear.
    let shaded: Bool
    let feature: CGRect?
}

/// Result of comparing two looks for incremental repainting.
enum RepaintRegion: Equatable {
    case full
    case none
    case partial(NSRect)
}

/// Margin covering the 2 pt border stroke and antialiasing.
private let REPAINT_MARGIN: CGFloat = 4.0

private func unionRect(_ a: NSRect, _ b: NSRect) -> NSRect {
    let x = min(a.origin.x, b.origin.x)
    let y = min(a.origin.y, b.origin.y)
    let right = max(a.origin.x + a.size.width, b.origin.x + b.size.width)
    let top = max(a.origin.y + a.size.height, b.origin.y + b.size.height)
    return NSRect(x: x, y: y, width: right - x, height: top - y)
}

/// The rectangle to repaint after a change from `before` to `after`.
/// Moving a spotlight only alters its old and new circles; the dimmed screen
/// around them stays identical.
func repaintRegion(
    before: OverlayLook,
    after: OverlayLook,
    contentChanged: Bool
) -> RepaintRegion {
    let backgroundUnchanged = before.black == after.black
        && before.effect == after.effect
        && before.shade == after.shade
        && before.zoom == after.zoom
        && before.laserSize == after.laserSize
        && before.boxBorder == after.boxBorder
        && before.shaded == after.shaded
    if !backgroundUnchanged {
        return .full
    }
    if before.feature == after.feature && !contentChanged {
        return .none
    }
    switch (before.feature, after.feature) {
    case let (a?, b?):
        return .partial(unionRect(a, b))
    case let (a?, nil):
        return .partial(a)
    case let (nil, b?):
        return .partial(b)
    case (nil, nil):
        return .none
    }
}

/// Crosshair marking a box corner; `fixed` draws the confirmed start corner.
private func drawCornerMarker(_ point: CGPoint, fixed: Bool) {
    let arm: CGFloat = 18.0
    let strokes: [(CGFloat, NSColor)] = [
        (5.0, NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.6)),
        (2.0, NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.95)),
    ]
    for (width, color) in strokes {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: point.x - arm, y: point.y))
        path.line(to: NSPoint(x: point.x + arm, y: point.y))
        path.move(to: NSPoint(x: point.x, y: point.y - arm))
        path.line(to: NSPoint(x: point.x, y: point.y + arm))
        path.lineWidth = width
        color.setStroke()
        path.stroke()
    }
    let r: CGFloat = fixed ? 6.0 : 9.0
    let dot = NSBezierPath(
        ovalIn: NSRect(x: point.x - r, y: point.y - r, width: r * 2.0, height: r * 2.0)
    )
    dot.lineWidth = 2.0
    if fixed {
        NSColor(srgbRed: 1.0, green: 0.8, blue: 0.1, alpha: 1.0).setFill()
        dot.fill()
    }
    NSColor.white.setStroke()
    dot.stroke()
}

/// Transparent overlay view shared by live panels and offscreen QA rendering.
final class OverlayView: NSView {
    var effect: Effect = .spotlight
    var center: CGPoint = .zero
    var radius: CGFloat = DEFAULT_RADIUS
    var shade: CGFloat = DEFAULT_SHADE
    var zoom: CGFloat = 2.0
    var laserSize: CGFloat = DEFAULT_LASER_SIZE
    var boxBorder: CGFloat = DEFAULT_BOX_BORDER
    var image: NSImage?
    /// Logical point rectangle of the screen covered by `image` (nil = full bounds).
    var imageRect: NSRect?
    var sequence: UInt64 = 0
    var black = false
    var boxDraw: BoxDraw = .none

    override var isOpaque: Bool { false }

    func look() -> OverlayLook {
        let around = { (point: CGPoint, amount: CGFloat) -> NSRect in
            let r = amount + REPAINT_MARGIN
            return NSRect(
                x: point.x - r,
                y: point.y - r,
                width: r * 2.0,
                height: r * 2.0
            )
        }
        let shaded: Bool
        let feature: NSRect?
        switch effect {
        case .spotlight, .magnify:
            shaded = true
            feature = around(center, radius)
        case .laser:
            // Outer glow radius of the laser dot.
            shaded = false
            feature = around(center, laserSize)
        case .box:
            switch boxDraw {
            case .none:
                shaded = false
                feature = nil
            case let .aim(point), let .anchor(point):
                // Crosshair arm length plus the marker's outline.
                shaded = false
                feature = around(point, 20.0)
            case let .rect(rect):
                shaded = true
                feature = NSRect(
                    x: rect.origin.x - REPAINT_MARGIN,
                    y: rect.origin.y - REPAINT_MARGIN,
                    width: rect.size.width + REPAINT_MARGIN * 2.0,
                    height: rect.size.height + REPAINT_MARGIN * 2.0
                )
            }
        }
        return OverlayLook(
            black: black,
            effect: effect,
            shade: shade,
            zoom: zoom,
            laserSize: laserSize,
            boxBorder: boxBorder,
            shaded: shaded,
            feature: feature
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        let boundsRect = bounds
        let circle = NSRect(
            x: center.x - radius,
            y: center.y - radius,
            width: radius * 2.0,
            height: radius * 2.0
        )
        // Clear the previous frame explicitly to avoid trails in a transparent window.
        NSColor.clear.setFill()
        dirtyRect.fill(using: .copy)
        if black {
            NSColor.black.setFill()
            dirtyRect.fill(using: .copy)
            return
        }
        switch effect {
        case .spotlight, .magnify:
            let mask = NSBezierPath(rect: dirtyRect)
            mask.append(NSBezierPath(ovalIn: circle))
            mask.windingRule = .evenOdd
            NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: shade).setFill()
            mask.fill()
            if effect == .magnify, let image {
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(ovalIn: circle).addClip()
                // The image may be a pointer-sized tile rather than the whole
                // screen, so its source rectangle sets the offset.
                let sourceRect = imageRect ?? boundsRect
                let destination = NSRect(
                    x: center.x * (1.0 - zoom) + sourceRect.origin.x * zoom,
                    y: center.y * (1.0 - zoom) + sourceRect.origin.y * zoom,
                    width: sourceRect.size.width * zoom,
                    height: sourceRect.size.height * zoom
                )
                image.draw(
                    in: destination,
                    from: .zero,
                    operation: .sourceOver,
                    fraction: 1.0
                )
                NSGraphicsContext.restoreGraphicsState()
            }
            let border = NSBezierPath(ovalIn: circle)
            border.lineWidth = 2.0
            NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.85).setStroke()
            border.stroke()
        case .box:
            switch boxDraw {
            case .none:
                break
            case let .aim(point):
                drawCornerMarker(point, fixed: false)
            case let .anchor(point):
                drawCornerMarker(point, fixed: true)
            case let .rect(rect):
                let mask = NSBezierPath(rect: dirtyRect)
                mask.append(NSBezierPath(rect: rect))
                mask.windingRule = .evenOdd
                NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: shade).setFill()
                mask.fill()
                let border = NSBezierPath(rect: rect)
                border.lineWidth = max(1.0, boxBorder)
                NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.85).setStroke()
                border.stroke()
            }
        case .laser:
            let scale = laserSize / 17.0
            let layers: [(CGFloat, CGFloat)] = [(17.0 * scale, 0.15), (11.0 * scale, 0.25), (6.0 * scale, 1.0)]
            for (r, alpha) in layers {
                NSColor(srgbRed: 1.0, green: 0.18, blue: 0.20, alpha: alpha).setFill()
                NSBezierPath(
                    ovalIn: NSRect(
                        x: center.x - r,
                        y: center.y - r,
                        width: r * 2.0,
                        height: r * 2.0
                    )
                ).fill()
            }
            let dot = 2.0 * scale
            NSColor.white.setFill()
            NSBezierPath(
                ovalIn: NSRect(x: center.x - dot, y: center.y - dot, width: dot * 2.0, height: dot * 2.0)
            ).fill()
        }
    }
}

/// Non-activating overlay panel that never takes key or main window status.
final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// One transparent panel per display.
final class Overlay {
    let panel: OverlayPanel
    let view: OverlayView
    /// Panels stay ordered in; "hidden" means fully transparent, so showing
    /// needs neither a new backing store nor a full-screen repaint.
    private(set) var shown = false
    let frame: NSRect
    let displayID: UInt32
    let scale: CGFloat

    init(screen: NSScreen, state: Presentation) {
        let frame = screen.frame
        self.frame = frame
        self.displayID = screenDisplayID(screen)
        self.scale = screen.backingScaleFactor

        let panel = OverlayPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle,
        ]
        panel.animationBehavior = .none
        panel.title = "橙现覆盖层"

        let overlayView = OverlayView(frame: NSRect(origin: .zero, size: frame.size))
        // Pre-render the current effect centred on the screen while fully
        // transparent, so the first press only repaints the moved circle.
        overlayView.effect = state.effect
        overlayView.radius = CGFloat(state.radius)
        overlayView.shade = CGFloat(state.shade)
        overlayView.zoom = CGFloat(state.zoom)
        overlayView.laserSize = CGFloat(state.laserSize)
        overlayView.boxBorder = CGFloat(state.boxBorder)
        overlayView.center = NSPoint(x: frame.size.width / 2.0, y: frame.size.height / 2.0)
        panel.contentView = overlayView
        panel.alphaValue = 0.0
        panel.orderFrontRegardless()
        overlayView.display()

        self.panel = panel
        self.view = overlayView
    }

    func hide() {
        if shown {
            shown = false
            panel.alphaValue = 0.0
        }
        view.image = nil
        view.imageRect = nil
    }

    /// Remove the panel for good (display configuration changed).
    func retire() {
        panel.orderOut(nil)
        panel.close()
    }

    private func setLevel(_ level: NSWindow.Level) {
        if panel.level != level {
            panel.level = level
        }
    }

    func renderBlackout() {
        // Above the menu bar and Dock, which sit over the floating level.
        setLevel(overlayScreenSaverLevel)
        let before = view.look()
        view.image = nil
        view.imageRect = nil
        view.black = true
        repaint(before: before, contentChanged: false)
    }

    /// Invalidate only what changed since `before`. The transparent panel
    /// keeps its last frame, so revealing it is incremental too; it is drawn
    /// synchronously first so no stale frame is ever visible.
    private func repaint(before: OverlayLook, contentChanged: Bool) {
        switch repaintRegion(before: before, after: view.look(), contentChanged: contentChanged) {
        case .full:
            view.needsDisplay = true
        case let .partial(dirty):
            view.setNeedsDisplay(dirty)
        case .none:
            break
        }
        if !shown {
            shown = true
            view.displayIfNeeded()
            panel.alphaValue = 1.0
        }
    }

    var globalFrame: Rect {
        screenRect(frame)
    }

    /// Box effect: a rectangle shades every display it touches; corner
    /// markers appear only on the display that contains them.
    func renderBox(_ boxView: BoxView, state: Presentation) {
        let screen = globalFrame
        let localPoint = { (point: Point) -> CGPoint? in
            guard let local = screen.localPoint(point) else { return nil }
            return CGPoint(x: local.x, y: local.y)
        }
        let draw: BoxDraw?
        switch boxView {
        case let .aim(point):
            draw = localPoint(point).map { .aim($0) }
        case let .anchor(point):
            draw = localPoint(point).map { .anchor($0) }
        case let .rect(rect):
            draw = screen.intersects(rect)
                ? .rect(
                    CGRect(
                        x: rect.x - screen.x,
                        y: rect.y - screen.y,
                        width: rect.width,
                        height: rect.height
                    )
                )
                : nil
        }
        guard let draw else {
            hide()
            return
        }
        setLevel(.floating)
        let before = view.look()
        view.image = nil
        view.imageRect = nil
        view.black = false
        view.effect = .box
        view.boxDraw = draw
        view.shade = CGFloat(state.shade)
        view.boxBorder = CGFloat(state.boxBorder)
        repaint(before: before, contentChanged: false)
    }

    func render(pointer: CGPoint, state: Presentation, capture: ScreenCaptureControlling) {
        guard let local = globalFrame.localPoint(
            Point(x: Double(pointer.x), y: Double(pointer.y))
        ) else {
            hide()
            return
        }
        let before = view.look()
        var freshImage = false
        if state.effect == .magnify {
            guard let tile = capture.tile(
                center: CGPoint(x: local.x, y: local.y),
                radius: CGFloat(state.radius),
                zoom: CGFloat(state.zoom),
                scale: scale,
                viewSize: frame.size
            ) else {
                hide()
                return
            }
            if tile.sequence != view.sequence
                || view.imageRect != tile.pointRect
                || view.image == nil {
                // Crossing a tile edge on the same frame only changes which
                // pixels are magnified; the moved circle already forces repaint.
                freshImage = tile.sequence != view.sequence || view.image == nil
                view.image = NSImage(cgImage: tile.image, size: tile.pointRect.size)
                view.imageRect = tile.pointRect
                view.sequence = tile.sequence
            }
        } else {
            view.image = nil
            view.imageRect = nil
        }
        setLevel(.floating)
        view.black = false
        view.center = CGPoint(x: local.x, y: local.y)
        view.effect = state.effect
        view.radius = CGFloat(state.radius)
        view.shade = CGFloat(state.shade)
        view.zoom = CGFloat(state.zoom)
        view.laserSize = CGFloat(state.laserSize)
        view.boxBorder = CGFloat(state.boxBorder)
        // A new magnifier frame changes the circle's content in place.
        repaint(before: before, contentChanged: freshImage)
    }
}

/// Capture operations the overlay controller drives. `ScreenCapture` is the
/// production implementation; tests substitute a recorder.
protocol ScreenCaptureControlling: AnyObject {
    func start(displayID: UInt32, width: Int, height: Int)
    func stop()
    func clearError()
    var hasFrame: Bool { get }
    var error: String? { get }
    func tile(
        center: CGPoint,
        radius: CGFloat,
        zoom: CGFloat,
        scale: CGFloat,
        viewSize: CGSize
    ) -> (sequence: UInt64, pointRect: CGRect, image: CGImage)?
}

extension ScreenCapture: ScreenCaptureControlling {}

/// Owns one overlay panel per display and applies the presentation state.
final class OverlayWindowController {
    private(set) var overlays: [Overlay] = []
    private var lastState = Presentation()
    /// Display whose capture this controller requested; nil once stopped.
    /// Tracks in-flight startup too, where `hasFrame` is still false.
    private var captureDisplayID: UInt32?

    init() {
        refreshScreens(state: lastState)
    }

    /// Rebuild panels when the display configuration changes.
    func refreshScreens(state: Presentation? = nil) {
        if let state {
            lastState = state
        }
        let screens = NSScreen.screens
        let matches = screens.count == overlays.count
            && zip(screens, overlays).allSatisfy { screen, overlay in
                overlay.frame == screen.frame
                    && overlay.displayID == screenDisplayID(screen)
                    && overlay.scale == screen.backingScaleFactor
            }
        if matches {
            return
        }
        for overlay in overlays {
            overlay.retire()
        }
        overlays = screens.map { Overlay(screen: $0, state: lastState) }
    }

    func hideAll() {
        for overlay in overlays {
            overlay.hide()
        }
    }

    func retire() {
        for overlay in overlays {
            overlay.retire()
        }
        overlays.removeAll()
    }

    /// One frame: drive capture and every display's overlay from the current
    /// presentation state and pointer position.
    func render(
        pointer: CGPoint,
        state: Presentation,
        now: Double,
        capture: ScreenCaptureControlling,
        captureAllowed: Bool = true
    ) {
        lastState = state
        if overlays.isEmpty {
            refreshScreens(state: state)
        }
        let pointerPoint = Point(x: Double(pointer.x), y: Double(pointer.y))
        let active = state.active(now)
        let wantsCapture = active
            && state.effect == .magnify
            && captureAllowed
            && capture.error == nil
        if wantsCapture,
           let target = overlays.first(where: { overlayContains($0.globalFrame, pointer) })
               ?? overlays.first {
            let frame = target.frame
            captureDisplayID = target.displayID
            capture.start(
                displayID: target.displayID,
                width: Int((frame.size.width * target.scale).rounded()),
                height: Int((frame.size.height * target.scale).rounded())
            )
        } else if captureDisplayID != nil || capture.hasFrame {
            capture.stop()
            captureDisplayID = nil
        }
        for overlay in overlays {
            if state.blackout {
                overlay.renderBlackout()
            } else if active && state.effect == .box {
                if let boxView = state.boxView(pointerPoint, now: now) {
                    overlay.renderBox(boxView, state: state)
                } else {
                    overlay.hide()
                }
            } else if active {
                overlay.render(pointer: pointer, state: state, capture: capture)
            } else if overlay.shown {
                overlay.hide()
            }
        }
    }
}
