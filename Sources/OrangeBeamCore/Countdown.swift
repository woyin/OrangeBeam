import Foundation

/// Minutes offered the first time, and whenever no earlier value was saved.
public let DEFAULT_MINUTES: UInt32 = 5
/// Settable range; further presses at a boundary do nothing.
public let MIN_MINUTES: UInt32 = 1
public let MAX_MINUTES: UInt32 = 99
/// Setup starts by itself after this many seconds without a key press.
public let SETUP_SECONDS: Double = 3.0
/// How long the "time is up" panel stays before the state returns to idle.
public let FINISHED_SECONDS: Double = 5.0

/// Nearest settable minute count.
public func clampMinutes(_ minutes: UInt32) -> UInt32 {
    min(max(minutes, MIN_MINUTES), MAX_MINUTES)
}

/// What a tick changed, so the caller can save settings, vibrate or hide.
public enum Change: Equatable {
    /// Setup ran out and the countdown is running for this many minutes.
    case started(UInt32)
    /// The countdown reached zero.
    case timeUp
    /// The "time is up" panel ran out.
    case closed
}

/// Classroom countdown state machine. Pure logic: the caller supplies now in
/// seconds, so every transition is decided here and can be tested without
/// AppKit or a device.
public enum Countdown: Equatable {
    case idle
    case setup(minutes: UInt32, startAt: Double)
    case running(deadline: Double)
    case paused(seconds: Double)
    case overtime(since: Double)
    case finished(until: Double)

    private static let maxDuration = MAX_MINUTES * 60 + 59

    public static func parseDuration(_ text: String) -> UInt32? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "：", with: ":")
            .split(separator: ":", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let minutes = UInt32(parts[0]), minutes <= MAX_MINUTES else { return nil }
        if parts.count == 1 { return minutes > 0 ? minutes * 60 : nil }
        guard parts[1].count == 2, let seconds = UInt32(parts[1]), seconds < 60 else { return nil }
        let total = minutes * 60 + seconds
        return total > 0 ? total : nil
    }

    /// Accepts one to six distinct durations in the same format as manual input.
    public static func parsePresets(_ text: String) -> [UInt32]? {
        let parts = text.replacingOccurrences(of: "，", with: ",").components(separatedBy: ",")
        guard (1...6).contains(parts.count) else { return nil }
        let seconds = parts.compactMap(parseDuration)
        guard seconds.count == parts.count, Set(seconds).count == seconds.count else { return nil }
        return seconds
    }

    public init() { self = .idle }

    public mutating func restart(seconds: UInt32, now: Double) {
        let duration = min(max(seconds, 1), Self.maxDuration)
        self = .running(deadline: now + Double(duration))
    }

    public mutating func togglePause(now: Double) {
        switch self {
        case let .running(deadline) where now < deadline:
            self = .paused(seconds: deadline - now)
        case let .paused(seconds):
            self = .running(deadline: now + seconds)
        default:
            break
        }
    }

    /// Adjusts active time while preserving pause, unless the adjustment reaches zero.
    public mutating func adjustRemaining(minutes: Int32, now: Double) {
        guard let seconds = timeLeft(now), seconds > 0 else { return }
        let adjusted = min(max(seconds + Double(minutes) * 60, 0), Double(Self.maxDuration))
        if case .paused = self, adjusted > 0 {
            self = .paused(seconds: adjusted)
        } else {
            self = .running(deadline: now + adjusted)
        }
    }

    /// Long press or menu item: idle starts setup with the last used minutes;
    /// setup, running and the "time is up" panel all return to idle.
    public mutating func toggle(_ now: Double, lastMinutes: UInt32) {
        switch self {
        case .idle:
            self = .setup(minutes: clampMinutes(lastMinutes), startAt: now + SETUP_SECONDS)
        default:
            self = .idle
        }
    }

    public mutating func cancel() {
        self = .idle
    }

    /// Adds (or subtracts) whole minutes during setup. Every adjustment also
    /// restarts the automatic start, so the last key press decides the moment.
    public mutating func adjust(_ delta: Int32, now: Double) {
        guard case let .setup(minutes, _) = self else { return }
        let adjusted = Int64(minutes) + Int64(delta)
        let clamped = UInt32(clamping: max(adjusted, 0))
        self = .setup(minutes: clampMinutes(clamped), startAt: now + SETUP_SECONDS)
    }

    /// Advances the state machine; at most one change happens per call.
    public mutating func tick(_ now: Double) -> Change? {
        tick(now, countsOvertime: false)
    }

    public mutating func tick(_ now: Double, countsOvertime: Bool) -> Change? {
        switch self {
        case let .setup(minutes, startAt) where now >= startAt:
            self = .running(deadline: startAt + Double(minutes) * 60.0)
            return .started(minutes)
        case let .running(deadline) where now >= deadline:
            self = countsOvertime ? .overtime(since: deadline) : .finished(until: deadline + FINISHED_SECONDS)
            return .timeUp
        case let .finished(until) where now >= until:
            self = .idle
            return .closed
        default:
            return nil
        }
    }

    /// Whole seconds left, rounded up, so the last second still shows 1 and the
    /// deadline itself shows 0. Available while running or paused.
    public func remaining(_ now: Double) -> UInt32? {
        timeLeft(now).map { Self.displaySeconds($0.rounded(.up)) }
    }

    public func overtime(_ now: Double) -> UInt32? {
        guard case let .overtime(since) = self else { return nil }
        return Self.displaySeconds((now - since).rounded(.down))
    }

    private func timeLeft(_ now: Double) -> Double? {
        switch self {
        case let .running(deadline): return deadline - now
        case let .paused(seconds): return seconds
        default: return nil
        }
    }

    private static func displaySeconds(_ value: Double) -> UInt32 {
        guard value > 0 else { return 0 }
        if value >= Double(UInt32.max) { return UInt32.max }
        return UInt32(value)
    }

    /// Only setup needs the short page-turn keys; every other state leaves them
    /// to the system, so slides keep turning.
    public func wantsPageKeys() -> Bool {
        if case .setup = self { return true }
        return false
    }
}
