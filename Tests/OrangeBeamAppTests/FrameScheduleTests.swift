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
        check(idle.maintenanceDelay == nil, "idle app must not arm a maintenance timer")
        check(abs(idle.displayInterval - 1.0 / 120.0) < 1e-12)

        let active = FrameSchedule.plan(
            now: 10.0,
            displayActive: true,
            refreshRate: 60,
            deadlines: [nil]
        )
        check(active.displayActive)
        check(active.maintenanceDelay == nil, "display frames do not create maintenance deadlines")
        check(abs(active.displayInterval - 1.0 / 60.0) < 1e-12)

        let switched = FrameSchedule.plan(
            now: 10.0,
            displayActive: false,
            refreshRate: 120,
            deadlines: [nil]
        )
        check(!switched.displayActive)
        check(switched.maintenanceDelay == nil)
        check(abs(switched.displayInterval - 1.0 / 120.0) < 1e-12)
    }

    runTest("frame schedule keeps exact deadlines before idle cap") {
        let exitDeadline = FrameSchedule.nextDelay(
            now: 100.0,
            deadlines: [nil, 100.4, nil]
        )
        check(abs((exitDeadline ?? -1) - 0.4) < 1e-12)

        let dueNow = FrameSchedule.nextDelay(now: 100.0, deadlines: [100.0])
        checkEqual(dueNow, 0.0)

        let past = FrameSchedule.nextDelay(now: 100.0, deadlines: [99.0])
        checkEqual(past, 0.0)

        let far = FrameSchedule.nextDelay(now: 100.0, deadlines: [200.0, nil])
        checkEqual(far, 100.0)

        let none = FrameSchedule.nextDelay(now: 100.0, deadlines: [nil, nil])
        check(none == nil, "no deadlines must return nil")

        let dateNow = Date(timeIntervalSince1970: 1_097.5)
        let reconnectAt = Date(timeIntervalSince1970: 1_100.0)
        let converted = FrameSchedule.monotonicDeadline(reconnectAt, dateNow: dateNow, now: 50.0)
        check(abs((converted ?? -1) - 52.5) < 1e-12)

        let pastWall = FrameSchedule.monotonicDeadline(
            Date(timeIntervalSince1970: 1_000.0),
            dateNow: dateNow,
            now: 50.0
        )
        checkEqual(pastWall, 50.0)
        check(FrameSchedule.monotonicDeadline(nil, dateNow: dateNow, now: 50.0) == nil)
    }

    runTest("frame schedule covers update, toast, demo and reconnect deadlines") {
        let now = 1_000.0
        let dateNow = Date(timeIntervalSince1970: 2_000.0)
        let demoExit = 1_040.0
        let updateDeadline = 1_030.0
        let toastExpires = Date(timeIntervalSince1970: 2_005.0)
        let reconnectAt = Date(timeIntervalSince1970: 2_002.0)
        let deadlines: [Double?] = [
            demoExit,
            updateDeadline,
            FrameSchedule.monotonicDeadline(toastExpires, dateNow: dateNow, now: now),
            FrameSchedule.monotonicDeadline(reconnectAt, dateNow: dateNow, now: now),
        ]
        let delay = FrameSchedule.nextDelay(now: now, deadlines: deadlines)
        check(abs((delay ?? -1) - 2.0) < 1e-12)
        checkEqual(
            FrameSchedule.nextDelay(now: now, deadlines: [demoExit, updateDeadline]),
            30.0
        )
    }

    runTest("frame schedule consumes update checker deadline") {
        let checker = UpdateChecker()
        checker.deferNextCheck(now: 1_000, delay: 30)
        checker.refreshSchedule(
            now: 1_000,
            settings: Settings(updateCheck: .daily),
            unixNow: 2_000,
            isDemo: false
        )
        let delay = FrameSchedule.nextDelay(now: 1_000, deadlines: [checker.nextCheckDeadline])
        check(abs((delay ?? -1) - 30.0) < 1e-12)

        checker.refreshSchedule(
            now: 1_000,
            settings: Settings(updateCheck: .off),
            unixNow: 2_000,
            isDemo: false
        )
        check(checker.nextCheckDeadline == nil)
        check(FrameSchedule.nextDelay(now: 1_000, deadlines: [checker.nextCheckDeadline]) == nil)
    }

    runTest("presentation preview and flash expose maintenance deadlines") {
        var state = Presentation()
        check(state.nextVisibilityDeadline(after: 10.0) == nil)

        state.preview(10.0, seconds: 10.0)
        check(abs((state.nextVisibilityDeadline(after: 12.0) ?? -1) - 20.0) < 1e-12)

        state.flash(10.0, seconds: 1.2)
        check(abs((state.nextVisibilityDeadline(after: 10.5) ?? -1) - 11.2) < 1e-12)
        check(state.nextVisibilityDeadline(after: 20.0) == nil)

        state.hide()
        check(state.nextVisibilityDeadline(after: 0.0) == nil)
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
