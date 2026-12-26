import Foundation

/// What the remote draws while an effect is on screen.
public enum Effect: Equatable {
    case spotlight
    case laser
    case magnify
    /// Two holds: the first aims and fixes the start corner on release, the
    /// second drags to the opposite corner. The rectangle then stays until a
    /// page turn, a new rectangle, an effect switch or hide.
    case box
}

public struct Point: Equatable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct Rect: Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// Rectangle spanned by two opposite corners, in either order.
    public static func spanning(_ a: Point, _ b: Point) -> Rect {
        Rect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(a.x - b.x),
            height: abs(a.y - b.y)
        )
    }

    public func intersects(_ other: Rect) -> Bool {
        x < other.x + other.width
            && other.x < x + width
            && y < other.y + other.height
            && other.y < y + height
    }

    /// The point inside this rectangle expressed in its local coordinates.
    public func localPoint(_ point: Point) -> Point? {
        guard point.x >= x,
              point.y >= y,
              point.x < x + width,
              point.y < y + height
        else { return nil }
        return Point(x: point.x - x, y: point.y - y)
    }
}

public let DEFAULT_RADIUS: Double = 150.0
public let MIN_RADIUS: Double = 40.0
public let MAX_RADIUS: Double = 500.0

public func clampRadius(_ radius: Double) -> Double {
    guard radius.isFinite else { return DEFAULT_RADIUS }
    return min(max(radius, MIN_RADIUS), MAX_RADIUS)
}

/// What the Box effect currently shows.
public enum BoxView: Equatable {
    /// First hold: the pointer is choosing the start corner.
    case aim(Point)
    /// Start corner fixed, waiting for the second hold.
    case anchor(Point)
    /// Being dragged (second hold) or kept after release.
    case rect(Rect)
}

/// Smaller drags are treated as an accidental press, not a rectangle.
public let MIN_BOX_SIDE: Double = 8.0
/// Width and height of the rectangle shown when switching to Box.
private let sampleBoxWidth: Double = 240.0
private let sampleBoxHeight: Double = 150.0

/// Rendering-independent presentation state and coordinate calculations.
public struct Presentation {
    public var effect: Effect
    public var radius: Double
    public var shade: Double
    public var zoom: Double
    public var laserSize: Double
    public var boxBorder: Double
    /// Full black screen on every display, independent of pointer effects.
    public var blackout: Bool

    private var manual: Bool
    private var previewUntil: Double?
    /// Brief confirmation after switching effects, independent of manual mode.
    private var flashUntil: Double?
    private var remoteHeld: Bool
    private var remoteSuppressed: Bool
    private var boxAiming: Bool
    private var boxAnchor: Point?
    private var boxRect: Rect?

    public init(
        effect: Effect = .spotlight,
        radius: Double = DEFAULT_RADIUS,
        shade: Double = 0.60,
        zoom: Double = 2.0,
        laserSize: Double = DEFAULT_LASER_SIZE,
        boxBorder: Double = DEFAULT_BOX_BORDER,
        blackout: Bool = false
    ) {
        self.effect = effect
        self.radius = radius
        self.shade = shade
        self.zoom = zoom
        self.laserSize = clampLaserSize(laserSize)
        self.boxBorder = clampBoxBorder(boxBorder)
        self.blackout = blackout
        self.manual = false
        self.previewUntil = nil
        self.flashUntil = nil
        self.remoteHeld = false
        self.remoteSuppressed = false
        self.boxAiming = false
        self.boxAnchor = nil
        self.boxRect = nil
    }

    public func active(_ now: Double) -> Bool {
        if manual { return true }
        if previewing(now) { return true }
        if flashing(now) { return true }
        if remoteShowing() { return true }
        if effect == .box && (boxRect != nil || boxAnchor != nil) { return true }
        return false
    }

    /// Next future time when a preview or switch flash ends, so the
    /// maintenance scheduler can wake exactly then. Expired deadlines are
    /// omitted to avoid a zero-delay wakeup loop.
    public func nextVisibilityDeadline(after now: Double) -> Double? {
        [previewUntil, flashUntil].compactMap { $0 }.filter { $0 > now }.min()
    }

    private func previewing(_ now: Double) -> Bool {
        guard let deadline = previewUntil else { return false }
        return now < deadline
    }

    private func flashing(_ now: Double) -> Bool {
        guard let deadline = flashUntil else { return false }
        return now < deadline
    }

    /// Show the current effect briefly so a switch is visible.
    public mutating func flash(_ now: Double, seconds: Double) {
        flashUntil = now + seconds
    }

    /// Top button pressed. Without a start corner this begins aiming (and drops
    /// any kept rectangle); with one it begins dragging the rectangle.
    public mutating func beginBox() {
        guard effect == .box else { return }
        if boxAnchor == nil {
            boxRect = nil
            boxAiming = true
        }
    }

    /// Top button released: fix the start corner, or finish the rectangle. A
    /// click-sized rectangle cancels instead of leaving a sliver.
    public mutating func finishBox(_ pointer: Point) {
        guard effect == .box else { return }
        if boxAiming {
            boxAiming = false
            boxAnchor = pointer
            return
        }
        guard let anchor = boxAnchor else { return }
        boxAnchor = nil
        let rect = Rect.spanning(anchor, pointer)
        if rect.width >= MIN_BOX_SIDE && rect.height >= MIN_BOX_SIDE {
            boxRect = rect
        }
    }

    public mutating func clearBox() {
        boxAiming = false
        boxAnchor = nil
        boxRect = nil
    }

    public func hasBox() -> Bool {
        boxRect != nil || boxAnchor != nil
    }

    public func boxView(_ pointer: Point, now: Double) -> BoxView? {
        let held = remoteShowing()
        if boxAiming && held {
            return .aim(pointer)
        }
        if let anchor = boxAnchor {
            return held ? .rect(Rect.spanning(anchor, pointer)) : .anchor(anchor)
        }
        if let rect = boxRect {
            return .rect(rect)
        }
        // Nothing drawn yet: a sample rectangle confirms a switch or preview.
        if flashing(now) || previewing(now) {
            return .rect(
                Rect(
                    x: pointer.x - sampleBoxWidth / 2.0,
                    y: pointer.y - sampleBoxHeight / 2.0,
                    width: sampleBoxWidth,
                    height: sampleBoxHeight
                )
            )
        }
        return nil
    }

    /// Something stays on screen without the top button held (black screen, a
    /// kept box or start corner, manual display, preview, switch flash). Only
    /// then may Escape be taken from the frontmost app to clear it.
    public func lingers(_ now: Double) -> Bool {
        blackout || (active(now) && !remoteShowing())
    }

    /// The top button is held and not suppressed by an emergency hide.
    public func remoteShowing() -> Bool {
        remoteHeld && !remoteSuppressed
    }

    public mutating func toggle(_ now: Double) {
        if active(now) {
            hide()
        } else {
            previewUntil = nil
            manual = true
        }
    }

    public mutating func preview(_ now: Double, seconds: Double) {
        manual = false
        remoteSuppressed = remoteHeld
        previewUntil = now + seconds
    }

    public mutating func hide() {
        flashUntil = nil
        clearBox()
        blackout = false
        manual = false
        previewUntil = nil
        remoteSuppressed = remoteHeld
    }

    public mutating func setRemoteHeld(_ held: Bool) {
        remoteHeld = held
        if !held { remoteSuppressed = false }
    }

    public mutating func resize(_ factor: Double) {
        radius = clampRadius(radius * factor)
    }
}
