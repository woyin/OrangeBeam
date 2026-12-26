import Foundation
import OrangeBeamCore

/// Pure scheduling policy that separates low-frequency maintenance wakeups
/// from high-rate display frames.
///
/// Display frames only run while something is visibly animating. Maintenance
/// runs only when an exact deadline (exit, countdown transition, timer
/// reminder, toast expiry, update check, reconnect retry, preview/flash end)
/// is due; an idle app keeps no maintenance timer armed at all.
enum FrameSchedule {
    /// Tolerance applied to maintenance timers so the OS can coalesce wakeups.
    static let maintenanceTolerance: TimeInterval = 0.05
    static let defaultRefreshRate: Double = 60.0
    static let minimumRefreshRate: Double = 30.0
    static let maximumRefreshRate: Double = 240.0
    private static let epsilon: Double = 0.000_001

    struct Plan: Equatable {
        let displayActive: Bool
        let displayInterval: TimeInterval
        let maintenanceDelay: TimeInterval?
    }

    /// Clamp a screen refresh rate to the range the fallback timer supports.
    static func normalizedRefreshRate(_ rate: Double) -> Double {
        guard rate.isFinite, rate >= minimumRefreshRate else { return defaultRefreshRate }
        return min(rate, maximumRefreshRate)
    }

    /// Frame interval for a display's refresh rate (60 Hz, 120 Hz, ...).
    static func displayInterval(refreshRate: Double) -> TimeInterval {
        1.0 / normalizedRefreshRate(refreshRate)
    }

    /// Overall plan for one scheduling decision.
    static func plan(
        now: Double,
        displayActive: Bool,
        refreshRate: Double,
        deadlines: [Double?]
    ) -> Plan {
        Plan(
            displayActive: displayActive,
            displayInterval: displayInterval(refreshRate: refreshRate),
            maintenanceDelay: nextDelay(now: now, deadlines: deadlines)
        )
    }

    /// Delay until the next maintenance wakeup: the earliest future deadline.
    /// Returns nil when no deadline is pending, so no timer is armed while idle.
    /// A deadline at or before `now` returns zero so due work runs immediately.
    static func nextDelay(now: Double, deadlines: [Double?]) -> TimeInterval? {
        var delay: TimeInterval?
        for case let deadline? in deadlines {
            guard deadline.isFinite else { continue }
            let remaining = deadline - now
            if remaining <= 0 { return 0 }
            delay = min(delay ?? remaining, remaining)
        }
        return delay.map { max($0, 0) }
    }

    /// Convert a wall-clock deadline into the monotonic timeline used by
    /// maintenance scheduling. Past deadlines become due immediately.
    static func monotonicDeadline(_ deadline: Date?, dateNow: Date, now: Double) -> Double? {
        guard let deadline else { return nil }
        return now + max(deadline.timeIntervalSince(dateNow), 0)
    }

    /// Next whole-second boundary strictly after `now`.
    static func nextSecondBoundary(after now: Double) -> Double {
        now.rounded(.down) + 1.0
    }

    /// Next wakeup needed to advance the classroom countdown: setup start,
    /// running whole-second changes and deadline, overtime seconds, or the end
    /// of the finished panel. Paused/idle states need no periodic wakeup.
    static func nextCountdownDeadline(_ state: Countdown, now: Double) -> Double? {
        switch state {
        case .idle:
            return nil
        case let .setup(_, startAt):
            return startAt
        case let .running(deadline):
            let remaining = deadline - now
            if remaining <= 0 { return deadline }
            let boundary = deadline - remaining.rounded(.down)
            return boundary > now ? boundary : now + 1.0
        case .paused:
            return nil
        case let .overtime(since):
            let elapsed = max(now - since, 0)
            return since + elapsed.rounded(.down) + 1.0
        case let .finished(until):
            return until
        }
    }

    /// Next wakeup needed by the presentation timer: the next whole elapsed
    /// second for the menu display and the next unfired reminder mark.
    static func nextTalkTimerDeadline(
        now: Double,
        elapsed: Double?,
        timers: [UInt32?]
    ) -> Double? {
        guard let elapsed, elapsed.isFinite else { return nil }
        let start = now - elapsed
        var next = start + elapsed.rounded(.down) + 1.0
        for minutes in timers.compactMap({ $0 }) {
            let mark = Double(minutes) * 60.0
            if mark > elapsed + epsilon {
                next = min(next, start + mark)
            }
        }
        return next
    }
}
