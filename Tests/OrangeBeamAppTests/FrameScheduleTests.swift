import Foundation
@testable import OrangeBeamAppKit
import OrangeBeamCore

func runFrameScheduleTests() {
    runTest("frame schedule display cadence and refresh rates") {
        check(abs(FrameSchedule.displayInterval(refreshRate: 60) - 1.0 / 60.0) < 1e-12)
        check(abs(FrameSchedule.displayInterval(refreshRate: 120) - 1.0 / 120.0) < 1e-12)
        check(abs(FrameSchedule.displayInterval(refreshRate: 240) - 1.0 / 240.0) < 1e-12)
        check(abs(FrameSchedule.displayInterval(refreshRate: 0) - 1.0 / 60.0) < 1e-12)
        check(abs(FrameSchedule.displayInterval(refreshRate: .nan) - 1.0 / 60.0) < 1e-12)
        check(abs(FrameSchedule.displayInterval(refreshRate: 500) - 1.0 / 240.0) < 1e-12)
    }

    runTest("frame schedule separates idle maintenance from display frames") {
        let idle = FrameSchedule.plan(
            now: 10.0,
            displayActive: false,
            refreshRate: 120,
            deadlines: [nil, nil]
        )
        check(!idle.displayActive)
        check(abs(idle.maintenanceDelay - 1.0) < 1e-12)
        check(abs(idle.displayInterval - 1.0 / 120.0) < 1e-12)

        let active = FrameSchedule.plan(
            now: 10.0,
            displayActive: true,
            refreshRate: 60,
            deadlines: [nil]
        )
        check(active.displayActive)
        check(abs(active.maintenanceDelay - 1.0) < 1e-12)
        check(abs(active.displayInterval - 1.0 / 60.0) < 1e-12)

        let switched = FrameSchedule.plan(
            now: 10.0,
            displayActive: false,
            refreshRate: 120,
            deadlines: [nil]
        )
        check(!switched.displayActive)
        check(abs(switched.maintenanceDelay - 1.0) < 1e-12)
        check(abs(switched.displayInterval - 1.0 / 120.0) < 1e-12)
    }

    runTest("frame schedule keeps exact deadlines before idle cap") {
        let exitDeadline = FrameSchedule.nextDelay(
            now: 100.0,
            deadlines: [nil, 100.4, nil]
        )
        check(abs(exitDeadline - 0.4) < 1e-12)

        let dueNow = FrameSchedule.nextDelay(now: 100.0, deadlines: [100.0])
        checkEqual(dueNow, 0.0)

        let past = FrameSchedule.nextDelay(now: 100.0, deadlines: [99.0])
        checkEqual(past, 0.0)

        let capped = FrameSchedule.nextDelay(now: 100.0, deadlines: [200.0, nil])
        check(abs(capped - 1.0) < 1e-12)

        let reconnect = FrameSchedule.nextDelay(
            now: 100.0,
            deadlines: [100.0 + FrameSchedule.reconnectInterval]
        )
        check(abs(reconnect - 0.25) < 1e-12)
    }

    runTest("frame schedule countdown deadlines across states") {
        check(FrameSchedule.nextCountdownDeadline(.idle, now: 10.0) == nil)

        let setup = FrameSchedule.nextCountdownDeadline(.setup(minutes: 5, startAt: 13.0), now: 10.0)
        checkEqual(setup, 13.0)

        let running = FrameSchedule.nextCountdownDeadline(.running(deadline: 100.0), now: 95.3)
        check(abs((running ?? -1) - 96.0) < 1e-12)

        let exactSecond = FrameSchedule.nextCountdownDeadline(.running(deadline: 100.0), now: 96.0)
        check(abs((exactSecond ?? -1) - 97.0) < 1e-12)

        let finalTick = FrameSchedule.nextCountdownDeadline(.running(deadline: 100.0), now: 99.7)
        check(abs((finalTick ?? -1) - 100.0) < 1e-12)

        let justBeforeDeadline = FrameSchedule.nextCountdownDeadline(
            .running(deadline: 100.0),
            now: 99.9999995
        )
        check(abs((justBeforeDeadline ?? -1) - 100.0) < 1e-9)

        let justBeforeSecond = FrameSchedule.nextCountdownDeadline(
            .running(deadline: 100.0),
            now: 95.9999995
        )
        check(abs((justBeforeSecond ?? -1) - 96.0) < 1e-9)

        let overdue = FrameSchedule.nextCountdownDeadline(.running(deadline: 100.0), now: 101.0)
        checkEqual(overdue, 100.0)

        check(FrameSchedule.nextCountdownDeadline(.paused(seconds: 30), now: 10.0) == nil)

        let overtime = FrameSchedule.nextCountdownDeadline(.overtime(since: 100.0), now: 105.3)
        check(abs((overtime ?? -1) - 106.0) < 1e-12)

        let finished = FrameSchedule.nextCountdownDeadline(.finished(until: 105.0), now: 100.5)
        checkEqual(finished, 105.0)
    }

    runTest("frame schedule presentation timer deadlines and reminders") {
        check(FrameSchedule.nextTalkTimerDeadline(now: 10.0, elapsed: nil, timers: [1, nil, nil]) == nil)

        let nextSecond = FrameSchedule.nextTalkTimerDeadline(
            now: 15.3,
            elapsed: 5.3,
            timers: [1, nil, nil]
        )
        check(abs((nextSecond ?? -1) - 16.0) < 1e-12)

        let nextReminder = FrameSchedule.nextTalkTimerDeadline(
            now: 59.9,
            elapsed: 59.9,
            timers: [1, 2, nil]
        )
        check(abs((nextReminder ?? -1) - 60.0) < 1e-12)

        let afterFirstFired = FrameSchedule.nextTalkTimerDeadline(
            now: 60.0,
            elapsed: 60.0,
            timers: [1, 2, nil]
        )
        check(abs((afterFirstFired ?? -1) - 61.0) < 1e-12)

        let fractionalStart = FrameSchedule.nextTalkTimerDeadline(
            now: 60.3,
            elapsed: 60.0,
            timers: [1, nil, nil]
        )
        check(abs((fractionalStart ?? -1) - 61.3) < 1e-12)

        let reminderBeforeSecond = FrameSchedule.nextTalkTimerDeadline(
            now: 59.5,
            elapsed: 59.5,
            timers: [1, 5, nil]
        )
        check(abs((reminderBeforeSecond ?? -1) - 60.0) < 1e-12)

        let secondReminder = FrameSchedule.nextTalkTimerDeadline(
            now: 100.2,
            elapsed: 100.2,
            timers: [1, 5, nil]
        )
        check(abs((secondReminder ?? -1) - 101.0) < 1e-12)
    }

    runTest("frame schedule second boundary helper") {
        check(abs(FrameSchedule.nextSecondBoundary(after: 10.2) - 11.0) < 1e-12)
        check(abs(FrameSchedule.nextSecondBoundary(after: 10.0) - 11.0) < 1e-12)
        check(abs(FrameSchedule.nextSecondBoundary(after: 10.999) - 11.0) < 1e-12)
        check(abs(FrameSchedule.nextSecondBoundary(after: 10.9999995) - 11.0) < 1e-12)
    }
}
