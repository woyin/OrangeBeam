import Foundation

/// Effects in cycle order; the index matches Settings.cycle.
public let EFFECTS: [Effect] = [.spotlight, .laser, .magnify, .box]
/// Settings keys of EFFECTS, in the same order.
let EFFECT_KEYS: [String] = ["spotlight", "laser", "magnify", "box"]

/// When timer reminders also appear on screen (the audience may see them).
public enum ScreenReminder: Equatable {
    case off
    case onVibrationFailure
    case always

    public static let all: [ScreenReminder] = [.off, .onVibrationFailure, .always]

    public var label: String {
        switch self {
        case .off: return "关闭（只振动）"
        case .onVibrationFailure: return "仅在振动失败时"
        case .always: return "始终显示"
        }
    }

    public var key: String {
        switch self {
        case .off: return "off"
        case .onVibrationFailure: return "on-vibration-failure"
        case .always: return "always"
        }
    }

    /// Whether a reminder is shown, given whether the vibration was delivered.
    public func shows(vibrated: Bool) -> Bool {
        switch self {
        case .off: return false
        case .onVibrationFailure: return !vibrated
        case .always: return true
        }
    }
}

public let MAX_TIMERS: Int = 3
public let MAX_TIMER_MINUTES: UInt32 = 600
public let ZOOM_LEVELS: [Double] = [1.5, 2.0, 3.0, 4.0]
public let DEFAULT_SHADE: Double = 0.6
public let DEFAULT_LASER_SIZE: Double = 17.0
public let MIN_LASER_SIZE: Double = 8.0
public let MAX_LASER_SIZE: Double = 40.0
public let DEFAULT_BOX_BORDER: Double = 2.0
public let MIN_BOX_BORDER: Double = 1.0
public let MAX_BOX_BORDER: Double = 6.0

private func parseSettingBool(_ value: String) -> Bool? {
    switch value.lowercased() {
    case "true", "1", "on", "yes": return true
    case "false", "0", "off", "no": return false
    default: return nil
    }
}

/// Dimming outside the spotlight or box; kept visible but never fully black.
public func clampShade(_ shade: Double) -> Double {
    guard shade.isFinite else { return DEFAULT_SHADE }
    return min(max(shade, 0.2), 0.9)
}

public func clampLaserSize(_ size: Double) -> Double {
    guard size.isFinite else { return DEFAULT_LASER_SIZE }
    return min(max(size, MIN_LASER_SIZE), MAX_LASER_SIZE)
}

public func clampBoxBorder(_ width: Double) -> Double {
    guard width.isFinite else { return DEFAULT_BOX_BORDER }
    return min(max(width, MIN_BOX_BORDER), MAX_BOX_BORDER)
}

/// Nearest supported magnifier level.
public func nearestZoom(_ zoom: Double) -> Double {
    var best = ZOOM_LEVELS[0]
    var bestDistance = abs(best - zoom)
    for level in ZOOM_LEVELS.dropFirst() {
        let distance = abs(level - zoom)
        if distance < bestDistance {
            best = level
            bestDistance = distance
        }
    }
    return best
}

public enum HoldAction: Equatable {
    case none
    case playFromCurrent
    case blackScreen
    case endShow
    case countdown

    public static let all: [HoldAction] = [.none, .playFromCurrent, .blackScreen, .endShow, .countdown]

    public var label: String {
        switch self {
        case .none: return "不执行"
        case .playFromCurrent: return "从当前页播放"
        case .blackScreen: return "屏幕变黑 / 恢复"
        case .endShow: return "结束放映"
        case .countdown: return "课堂倒计时"
        }
    }

    public var key: String {
        switch self {
        case .none: return "none"
        case .playFromCurrent: return "play-from-current"
        case .blackScreen: return "black-screen"
        case .endShow: return "end-show"
        case .countdown: return "countdown"
        }
    }

    public static func fromKey(_ key: String) -> HoldAction? {
        all.first { $0.key == key }
    }
}

/// User settings for remote gestures, timer reminders and pointer speed.
public struct Settings: Equatable {
    /// Effects included in the double-click cycle, in EFFECTS order.
    public var cycle: [Bool]
    public var nextHold: HoldAction
    public var backHold: HoldAction
    /// Master switches in the System page. Off stops the device services so
    /// no HID/Bluetooth work or device state remains active.
    public var spotlightEnabled: Bool
    public var xiaomiEnabled: Bool
    /// Minutes after the timer starts; each set timer vibrates once.
    public var timers: [UInt32?]
    /// Spotlight/magnifier radius in points.
    public var radius: Double
    public var shade: Double
    public var zoom: Double
    /// Outer glow radius of the laser dot.
    public var laserSize: Double
    /// Stroke width of the box highlight.
    public var boxBorder: Double
    public var screenReminder: ScreenReminder
    /// Minutes offered next time the countdown is set up.
    public var countdownMinutes: UInt32
    /// Last manual duration with seconds. Remote setup still uses whole minutes.
    public var countdownSeconds: UInt32?
    public var updateCheck: UpdateCheck
    /// Unix seconds of the last successful update check.
    public var lastUpdateCheck: UInt64?
    /// Pointer speed applied while the app runs. Default keeps the device as is.
    public var pointerSpeedPreset: PointerSpeedPreset
    /// Percentage stored for PointerSpeedPreset.custom, 10...150.
    public var pointerSpeedCustom: Int
    public var mouseScroll = MouseScrollSettings()

    public init(
        cycle: [Bool] = [true, true, false, false],
        nextHold: HoldAction = .playFromCurrent,
        backHold: HoldAction = .blackScreen,
        spotlightEnabled: Bool = true,
        xiaomiEnabled: Bool = true,
        timers: [UInt32?] = [nil, nil, nil],
        radius: Double = DEFAULT_RADIUS,
        shade: Double = DEFAULT_SHADE,
        zoom: Double = 2.0,
        laserSize: Double = DEFAULT_LASER_SIZE,
        boxBorder: Double = DEFAULT_BOX_BORDER,
        screenReminder: ScreenReminder = .onVibrationFailure,
        countdownMinutes: UInt32 = DEFAULT_MINUTES,
        updateCheck: UpdateCheck = .weekly,
        lastUpdateCheck: UInt64? = nil,
        pointerSpeedPreset: PointerSpeedPreset = .default,
        pointerSpeedCustom: Int = 50
    ) {
        self.cycle = cycle
        self.nextHold = nextHold
        self.backHold = backHold
        self.spotlightEnabled = spotlightEnabled
        self.xiaomiEnabled = xiaomiEnabled
        self.timers = timers
        self.radius = radius
        self.shade = shade
        self.zoom = zoom
        self.laserSize = clampLaserSize(laserSize)
        self.boxBorder = clampBoxBorder(boxBorder)
        self.screenReminder = screenReminder
        self.countdownMinutes = countdownMinutes
        self.updateCheck = updateCheck
        self.lastUpdateCheck = lastUpdateCheck
        self.pointerSpeedPreset = pointerSpeedPreset
        self.pointerSpeedCustom = clampSpeedPercent(pointerSpeedCustom)
    }

    /// The preset to hand the pointer-speed lease, with custom percentages
    /// resolved from the stored value.
    public var effectivePointerSpeedPreset: PointerSpeedPreset {
        if case .custom = pointerSpeedPreset {
            return .custom(clampSpeedPercent(pointerSpeedCustom))
        }
        return pointerSpeedPreset
    }

    private static let scrollExceptionPrefix = "mouse_scroll_exception."

    /// Lenient: unknown keys and invalid values keep their defaults, so a
    /// damaged or older file never prevents the app from starting.
    public static func parse(_ text: String) -> Settings {
        var settings = Settings()
        var presetKey = settings.pointerSpeedPreset.key
        var customPercent = settings.pointerSpeedCustom
        var scrollSpeed: Double?
        var hasScrollDuration = false
        var legacyShottrEnabled = true
        var scrollExceptionsExplicit = false
        var scrollExceptions: [String: ScrollException] = [:]
        for line in text.components(separatedBy: .newlines) {
            guard let separator = line.firstIndex(of: "=") else { continue }
            let key = line[line.startIndex..<separator].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "cycle":
                var cycle = [false, false, false, false]
                for name in value.split(separator: ",") {
                    let trimmed = String(name).trimmingCharacters(in: .whitespaces)
                    if let slot = EFFECT_KEYS.firstIndex(of: trimmed) { cycle[slot] = true }
                }
                settings.cycle = cycle
            case "next-hold":
                if let action = HoldAction.fromKey(value) { settings.nextHold = action }
            case "back-hold":
                if let action = HoldAction.fromKey(value) { settings.backHold = action }
            case "spotlight_enabled":
                if let enabled = parseSettingBool(value) { settings.spotlightEnabled = enabled }
            case "xiaomi_enabled":
                if let enabled = parseSettingBool(value) { settings.xiaomiEnabled = enabled }
            case "timers":
                var timers: [UInt32?] = [nil, nil, nil]
                let items = value.split(separator: ",", omittingEmptySubsequences: false)
                for (slot, item) in zip(0..<MAX_TIMERS, items) {
                    timers[slot] = (try? parseMinutes(String(item))) ?? nil
                }
                settings.timers = timers
            case "screen-reminder":
                if let mode = ScreenReminder.all.first(where: { $0.key == value }) {
                    settings.screenReminder = mode
                }
            case "countdown_seconds":
                if let seconds = UInt32(value), (1...(MAX_MINUTES * 60 + 59)).contains(seconds) {
                    settings.countdownSeconds = seconds
                }
            case "countdown_minutes":
                if let minutes = UInt32(value) {
                    settings.countdownMinutes = clampMinutes(minutes)
                }
            case "shade":
                if let shade = Double(value) {
                    settings.shade = clampShade(shade)
                }
            case "zoom":
                if let zoom = Double(value), zoom.isFinite {
                    settings.zoom = nearestZoom(zoom)
                }
            case "laser_size":
                if let size = Double(value) {
                    settings.laserSize = clampLaserSize(size)
                }
            case "box_border":
                if let width = Double(value) {
                    settings.boxBorder = clampBoxBorder(width)
                }
            case "update-check":
                if let mode = UpdateCheck.fromKey(value) { settings.updateCheck = mode }
            case "last-update-check":
                settings.lastUpdateCheck = UInt64(value)
            case "radius":
                if let radius = Double(value) {
                    settings.radius = clampRadius(radius)
                }
            case "pointer_speed_preset":
                if PointerSpeedPreset.fromKey(value, customPercent: customPercent) != nil {
                    presetKey = value
                }
            case "pointer_speed_custom":
                if let percent = Int(value) {
                    customPercent = clampSpeedPercent(percent)
                }
            case "mouse_scroll_reverse_vertical":
                if let enabled = parseSettingBool(value) { settings.mouseScroll.reverseVertical = enabled }
            case "mouse_scroll_reverse_horizontal":
                if let enabled = parseSettingBool(value) { settings.mouseScroll.reverseHorizontal = enabled }
            case "mouse_scroll_smooth":
                if let enabled = parseSettingBool(value) { settings.mouseScroll.smooth = enabled }
            case "mouse_scroll_shottr_compatibility":
                if let enabled = parseSettingBool(value) { legacyShottrEnabled = enabled }
            case "mouse_scroll_exceptions_explicit":
                if let explicit = parseSettingBool(value) { scrollExceptionsExplicit = explicit }
            case "mouse_scroll_step":
                if let step = Double(value) { settings.mouseScroll.step = step }
            case "mouse_scroll_speed":
                if let speed = Double(value) { scrollSpeed = speed }
            case "mouse_scroll_duration":
                hasScrollDuration = true
                if let duration = Double(value) { settings.mouseScroll.duration = duration }
            default:
                if key.hasPrefix(Self.scrollExceptionPrefix),
                   let bundleID = ScrollException.normalizedBundleID(String(key.dropFirst(Self.scrollExceptionPrefix.count))),
                   let exception = ScrollException(configValue: value) {
                    scrollExceptions[bundleID] = exception
                }
            }
        }
        if scrollExceptionsExplicit || !scrollExceptions.isEmpty || !legacyShottrEnabled {
            settings.mouseScroll.exceptions = scrollExceptions
        }
        settings.pointerSpeedPreset = PointerSpeedPreset.fromKey(presetKey, customPercent: customPercent) ?? .default
        settings.pointerSpeedCustom = customPercent
        // The speed key is shared with the legacy format. The new duration key identifies the new scale.
        if hasScrollDuration, let scrollSpeed { settings.mouseScroll.speed = scrollSpeed }
        return settings
    }

    public func serialize() -> String {
        let cycleNames = zip(EFFECT_KEYS, cycle).filter { $0.1 }.map { $0.0 }
        let timerText = timers.map { $0.map { String($0) } ?? "" }
        var lines: [String] = []
        lines.append("cycle=" + cycleNames.joined(separator: ","))
        lines.append("next-hold=" + nextHold.key)
        lines.append("back-hold=" + backHold.key)
        lines.append("spotlight_enabled=" + (spotlightEnabled ? "true" : "false"))
        lines.append("xiaomi_enabled=" + (xiaomiEnabled ? "true" : "false"))
        lines.append("timers=" + timerText.joined(separator: ","))
        lines.append("countdown_minutes=" + String(countdownMinutes))
        if let countdownSeconds { lines.append("countdown_seconds=" + String(countdownSeconds)) }
        lines.append("radius=" + formatRustDouble(radius.rounded()))
        lines.append("shade=" + String(format: "%.2f", shade))
        lines.append("zoom=" + formatRustDouble(zoom))
        lines.append("laser_size=" + formatRustDouble(laserSize.rounded()))
        lines.append("box_border=" + formatRustDouble(boxBorder.rounded()))
        lines.append("screen-reminder=" + screenReminder.key)
        lines.append("update-check=" + updateCheck.key)
        lines.append("last-update-check=" + (lastUpdateCheck.map { String($0) } ?? ""))
        lines.append("pointer_speed_preset=" + pointerSpeedPreset.key)
        lines.append("pointer_speed_custom=" + String(clampSpeedPercent(pointerSpeedCustom)))
        lines.append("mouse_scroll_reverse_vertical=\(mouseScroll.reverseVertical)")
        lines.append("mouse_scroll_reverse_horizontal=\(mouseScroll.reverseHorizontal)")
        lines.append("mouse_scroll_smooth=\(mouseScroll.smooth)")
        lines.append("mouse_scroll_exceptions_explicit=true")
        var exceptions: [String: String] = [:]
        for (key, exception) in mouseScroll.exceptions.sorted(by: { $0.key < $1.key }) {
            let value = exception.configValue
            if let bundleID = ScrollException.normalizedBundleID(key), !value.isEmpty {
                exceptions[bundleID] = value
            }
        }
        for (bundleID, value) in exceptions.sorted(by: { $0.key < $1.key }) {
            lines.append("\(Self.scrollExceptionPrefix)\(bundleID)=\(value)")
        }
        lines.append("mouse_scroll_step=" + formatRustDouble(mouseScroll.step))
        lines.append("mouse_scroll_speed=" + formatRustDouble(mouseScroll.speed))
        lines.append("mouse_scroll_duration=" + formatRustDouble(mouseScroll.duration))
        return lines.map { $0 + "\n" }.joined()
    }

    /// Next effect after current among selected ones. Magnify is skipped without
    /// screen-recording permission. Nil when nothing is selectable.
    public func nextEffect(current: Effect, magnifyAllowed: Bool) -> Effect? {
        let candidates = zip(EFFECTS, cycle)
            .filter { $0.1 && ($0.0 != .magnify || magnifyAllowed) }
            .map { $0.0 }
        guard let position = candidates.firstIndex(of: current) else {
            return candidates.first
        }
        return candidates[(position + 1) % candidates.count]
    }
}

/// Timer field text: empty means unused; otherwise 1...MAX_TIMER_MINUTES.
public func parseMinutes(_ text: String) throws -> UInt32? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return nil }
    guard let minutes = UInt32(trimmed), minutes >= 1, minutes <= MAX_TIMER_MINUTES else {
        throw MessageError("定时须为 1–\(MAX_TIMER_MINUTES) 的整数分钟：\(trimmed)")
    }
    return minutes
}

/// Double formatting that matches the Rust reference file: integral values
/// print without a fractional part.
func formatRustDouble(_ value: Double) -> String {
    guard value.isFinite else {
        if value.isNaN { return "NaN" }
        return value > 0 ? "inf" : "-inf"
    }
    if value == value.rounded() && abs(value) < 1e15 {
        return String(Int64(value))
    }
    return "\(value)"
}

/// Moves the support directory left by a previous product name, once. Never
/// overwrites an existing new directory; returns whether it moved.
public func migrateDir(old: URL, new: URL) throws -> Bool {
    let manager = FileManager.default
    if manager.fileExists(atPath: new.path) { return false }
    var isDirectory: ObjCBool = false
    guard manager.fileExists(atPath: old.path, isDirectory: &isDirectory), isDirectory.boolValue else {
        return false
    }
    try manager.createDirectory(
        at: new.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try manager.moveItem(at: old, to: new)
    return true
}

/// Elapsed-time timer; each configured minute mark fires once per run.
public struct PresentationTimer {
    private var started: Double?
    private var fired: [Bool]

    public init() {
        self.started = nil
        self.fired = [false, false, false]
    }

    public mutating func start(_ now: Double) {
        started = now
        fired = [false, false, false]
    }

    public mutating func stop() {
        started = nil
    }

    public func elapsed(_ now: Double) -> Double? {
        guard let start = started else { return nil }
        let delta = now - start
        if delta.isNaN { return 0 }
        return max(delta, 0)
    }

    /// Timer slots that became due since the last call.
    public mutating func due(_ now: Double, timers: [UInt32?]) -> [Int] {
        guard let elapsed = elapsed(now) else { return [] }
        var due: [Int] = []
        for slot in 0..<min(timers.count, fired.count) {
            guard let minutes = timers[slot] else { continue }
            if !fired[slot] && elapsed >= Double(minutes) * 60.0 {
                fired[slot] = true
                due.append(slot)
            }
        }
        return due
    }
}
