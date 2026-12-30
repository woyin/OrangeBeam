import AppKit
import Foundation
@testable import OrangeBeamAppKit
import OrangeBeamCore

private final class ScheduleUnixBox {
    var value: UInt64
    init(_ value: UInt64) { self.value = value }
}

private final class ScheduleFakeChecker: UpdateChecking {
    struct DeferCall { let now: TimeInterval; let delay: TimeInterval }
    struct RefreshCall {
        let now: TimeInterval
        let mode: UpdateCheck
        let lastUpdateCheck: UInt64?
        let unixNow: UInt64
        let isDemo: Bool
    }

    var isChecking = false
    var availableUpdate: UpdateChecker.AvailableUpdate?
    var lastFailure: String?
    var nextCheckDeadline: TimeInterval? {
        didSet {
            if nextCheckDeadline != oldValue { onScheduleChange?() }
        }
    }
    var onScheduleChange: (() -> Void)?
    var checkResult: Result<UpdateChecker.Outcome, Error>?
    var maybeResult: Result<UpdateChecker.Outcome, Error>?
    var checkCalls: [Bool] = []
    var maybeCalls: [TimeInterval] = []
    var deferCalls: [DeferCall] = []
    var refreshCalls: [RefreshCall] = []
    var rescheduleCount = 0
    private(set) var updateDueAt: TimeInterval = 0

    func check(
        manual: Bool,
        completion: ((Result<UpdateChecker.Outcome, Error>) -> Void)?
    ) -> Bool {
        if isChecking { return false }
        checkCalls.append(manual)
        isChecking = true
        nextCheckDeadline = nil
        if let result = checkResult {
            isChecking = false
            apply(result)
            completion?(result)
        }
        return true
    }

    func maybeCheck(
        now: TimeInterval,
        settings: Settings,
        unixNow: UInt64,
        isDemo: Bool,
        completion: ((Result<UpdateChecker.Outcome, Error>) -> Void)?
    ) -> Bool {
        maybeCalls.append(now)
        if isDemo || settings.updateCheck == .off {
            nextCheckDeadline = nil
            return false
        }
        guard let result = maybeResult else { return false }
        isChecking = true
        nextCheckDeadline = nil
        isChecking = false
        apply(result)
        completion?(result)
        return true
    }

    func deferNextCheck(now: TimeInterval, delay: TimeInterval) {
        deferCalls.append(DeferCall(now: now, delay: delay))
        updateDueAt = now + delay
        nextCheckDeadline = updateDueAt
    }

    func rescheduleNow() {
        rescheduleCount += 1
        updateDueAt = 0
        nextCheckDeadline = 0
    }

    func refreshSchedule(now: TimeInterval, settings: Settings, unixNow: UInt64, isDemo: Bool) {
        refreshCalls.append(
            RefreshCall(
                now: now,
                mode: settings.updateCheck,
                lastUpdateCheck: settings.lastUpdateCheck,
                unixNow: unixNow,
                isDemo: isDemo
            )
        )
        if isDemo { nextCheckDeadline = nil; return }
        let day: UInt64 = 86_400
        let interval: UInt64
        switch settings.updateCheck {
        case .off:
            nextCheckDeadline = nil
            return
        case .daily:
            interval = day
        case .weekly:
            interval = 7 * day
        case .monthly:
            interval = 30 * day
        }
        if lastFailure != nil {
            nextCheckDeadline = max(updateDueAt, now)
            return
        }
        guard let last = settings.lastUpdateCheck else {
            nextCheckDeadline = max(updateDueAt, now)
            return
        }
        if unixNow >= last, unixNow - last < interval {
            let remaining = TimeInterval(interval - (unixNow - last))
            nextCheckDeadline = max(updateDueAt, now + remaining)
        } else {
            nextCheckDeadline = max(updateDueAt, now)
        }
    }

    private func apply(_ result: Result<UpdateChecker.Outcome, Error>) {
        switch result {
        case let .failure(error):
            availableUpdate = nil
            lastFailure = errorMessage(error)
        case let .success(outcome):
            lastFailure = nil
            availableUpdate = outcome.availableUpdate
        }
    }
}

private final class ScheduleTestEnvironment: UpdateEnvironment {
    var updateClock: TimeInterval = 0
    var updateIsDemo = false
    var updateIsClosing = false
    var updateLastCheck: UInt64?
    var saved: [UInt64] = []
    var refreshCount = 0
    var messages: [String] = []
    var opened: [String] = []

    func saveLastUpdateCheck(_ timestamp: UInt64) {
        updateLastCheck = timestamp
        saved.append(timestamp)
    }

    func refreshUpdatePresentation() { refreshCount += 1 }
    func setUpdateMessage(_ text: String) { messages.append(text) }
    func updateAlert(title: String, detail: String, buttons: [String]) -> Int { 1 }
    func openUpdateURL(_ text: String) { opened.append(text) }
    func quitForSelfUpdate() {}
}

private func makeScheduleCoordinator(
    fake: Bool
) -> (UpdateCoordinator, ScheduleFakeChecker?, UpdateChecker?, ScheduleTestEnvironment, ScheduleUnixBox) {
    let environment = ScheduleTestEnvironment()
    let unix = ScheduleUnixBox(10_000)
    if fake {
        let checker = ScheduleFakeChecker()
        let coordinator = UpdateCoordinator(
            checker: checker,
            installedWithHomebrew: { false },
            unixClock: { unix.value }
        )
        coordinator.environment = environment
        return (coordinator, checker, nil, environment, unix)
    }
    let checker = UpdateChecker()
    let coordinator = UpdateCoordinator(
        checker: checker,
        installedWithHomebrew: { false },
        unixClock: { unix.value }
    )
    coordinator.environment = environment
    return (coordinator, nil, checker, environment, unix)
}

/// Exercises heartbeat-free update scheduling: exact monotonic deadlines,
/// change callbacks, off/demo/manual/failure/backoff/reschedule and clock jumps.
/// Entry point for main.swift integration: add `runUpdateScheduleTests()`.
func runUpdateScheduleTests() {
    runTest("update checker exposes exact deadlines and change callbacks") {
        let checker = UpdateChecker()
        var changes: [TimeInterval?] = []
        checker.onScheduleChange = { changes.append(checker.nextCheckDeadline) }
        check(checker.nextCheckDeadline == nil, "fresh checker should not schedule a wakeup")

        checker.deferNextCheck(now: 100, delay: 30)
        checkEqual(checker.nextCheckDeadline, 130)
        checkEqual(changes, [130])

        check(!checker.maybeCheck(now: 129, settings: Settings(updateCheck: .weekly), unixNow: 1_000))
        checkEqual(checker.nextCheckDeadline, 130)
        checkEqual(changes.count, 1)

        checker.rescheduleNow()
        check(!checker.maybeCheck(now: 0, settings: Settings(updateCheck: .off), unixNow: 1_000))
        check(checker.nextCheckDeadline == nil, "off must not schedule a wakeup")
        checkEqual(checker.updateDueAt, UpdateChecker.duePeriod)

        checker.deferNextCheck(now: 2_000, delay: 600)
        checker.refreshSchedule(
            now: 2_000,
            settings: Settings(updateCheck: .daily, lastUpdateCheck: 5_000),
            unixNow: 8_600
        )
        check(checker.nextCheckDeadline == 84_800, "daily deadline must be exact")
        checker.refreshSchedule(
            now: 2_000,
            settings: Settings(updateCheck: .weekly, lastUpdateCheck: 5_000),
            unixNow: 5_000
        )
        check(checker.nextCheckDeadline == 606_800, "weekly deadline must be exact")
        checker.refreshSchedule(
            now: 2_000,
            settings: Settings(updateCheck: .monthly, lastUpdateCheck: 5_000),
            unixNow: 5_000
        )
        check(checker.nextCheckDeadline == 2_594_000, "monthly deadline must be exact")

        checker.refreshSchedule(
            now: 2_000,
            settings: Settings(updateCheck: .weekly, lastUpdateCheck: 5_000),
            unixNow: 5_000,
            isDemo: true
        )
        check(checker.nextCheckDeadline == nil, "demo must not schedule a wakeup")

        checker.refreshSchedule(
            now: 2_000,
            settings: Settings(updateCheck: .daily, lastUpdateCheck: 5_000),
            unixNow: 4_000
        )
        check(checker.nextCheckDeadline == 2_600, "clock moved backwards stays at the gate")

        checker.refreshSchedule(
            now: 2_000,
            settings: Settings(updateCheck: .daily, lastUpdateCheck: 5_000),
            unixNow: 5_000 + 2 * 86_400
        )
        check(checker.nextCheckDeadline == 2_600, "clock jump keeps the cooldown gate")

        let beforeReschedule = checker.nextCheckDeadline
        let notifications = changes.count
        checker.rescheduleNow()
        checkEqual(checker.updateDueAt, 0)
        check(checker.nextCheckDeadline == 2_000, "rescheduleNow asks for an immediate evaluation")
        check(beforeReschedule != checker.nextCheckDeadline)
        checkEqual(changes.count, notifications + 1)
    }

    runTest("update coordinator forwards deadline changes for off, demo and closing") {
        let (offCoordinator, offChecker, _, offEnv, _) = makeScheduleCoordinator(fake: true)
        var offChanges: [TimeInterval?] = []
        offCoordinator.onScheduleChange = { offChanges.append(offCoordinator.nextCheckDeadline) }
        offCoordinator.start(now: 50)
        checkEqual(offChecker?.deferCalls.last?.now, 50)
        checkEqual(offChecker?.deferCalls.last?.delay, 30)
        checkEqual(offCoordinator.nextCheckDeadline, 80)
        checkEqual(offChanges, [80])
        offEnv.updateClock = 50
        offCoordinator.maybeCheck(settings: Settings(updateCheck: .off))
        check(offCoordinator.nextCheckDeadline == nil, "off must clear the coordinator deadline")
        checkEqual(offChanges.last ?? 80, nil)

        let (demoCoordinator, demoChecker, _, demoEnv, _) = makeScheduleCoordinator(fake: true)
        demoEnv.updateIsDemo = true
        demoCoordinator.start(now: 50)
        demoCoordinator.maybeCheck(settings: Settings(updateCheck: .daily))
        check(demoChecker?.maybeCalls.first.map { _ in true } == true)
        check(demoCoordinator.nextCheckDeadline == nil, "demo must not expose a deadline")

        let (closingCoordinator, closingChecker, _, closingEnv, _) = makeScheduleCoordinator(fake: true)
        closingEnv.updateIsClosing = true
        closingCoordinator.maybeCheck(settings: Settings(updateCheck: .daily))
        check(closingChecker?.maybeCalls.isEmpty == true, "closing app must not check")
        check(closingCoordinator.nextCheckDeadline == nil)
    }

    runTest("update coordinator keeps manual, success and failure backoff deadlines") {
        let (successCoordinator, successChecker, _, successEnv, successUnix) = makeScheduleCoordinator(fake: true)
        successEnv.updateClock = 50
        successEnv.updateLastCheck = 19_000
        successUnix.value = 20_000
        var successChanges: [TimeInterval?] = []
        successCoordinator.onScheduleChange = { successChanges.append(successCoordinator.nextCheckDeadline) }
        successCoordinator.start(now: 50)
        successCoordinator.maybeCheck(settings: Settings(updateCheck: .daily, lastUpdateCheck: 19_000))
        successChecker?.maybeResult = .success(.upToDate(current: UpdateChecker.packageVersion))
        successCoordinator.maybeCheck(settings: Settings(updateCheck: .daily, lastUpdateCheck: 19_000))
        checkEqual(successEnv.saved, [20_000])
        checkEqual(successChecker?.refreshCalls.last?.lastUpdateCheck, 20_000)
        checkEqual(successCoordinator.nextCheckDeadline, 86_450)
        checkEqual(successChanges.last ?? nil, 86_450)
        check(successChanges.count <= 3, "finish must not emit intermediate deadlines")

        let (failureCoordinator, failureChecker, _, failureEnv, failureUnix) = makeScheduleCoordinator(fake: true)
        failureEnv.updateClock = 100
        failureUnix.value = 20_000
        failureCoordinator.start(now: 100)
        failureCoordinator.maybeCheck(settings: Settings(updateCheck: .daily, lastUpdateCheck: 19_000))
        failureChecker?.maybeResult = .failure(MessageError("offline"))
        failureCoordinator.maybeCheck(settings: Settings(updateCheck: .daily, lastUpdateCheck: 19_000))
        check(failureEnv.saved.isEmpty, "failure must not overwrite the last success time")
        checkEqual(failureChecker?.lastFailure, "offline")
        checkEqual(failureCoordinator.nextCheckDeadline, 700)

        let (manualCoordinator, manualChecker, _, manualEnv, manualUnix) = makeScheduleCoordinator(fake: true)
        manualEnv.updateClock = 50
        manualEnv.updateLastCheck = 19_000
        manualUnix.value = 20_000
        manualCoordinator.start(now: 50)
        manualCoordinator.maybeCheck(settings: Settings(updateCheck: .daily, lastUpdateCheck: 19_000))
        manualChecker?.checkResult = .success(.upToDate(current: UpdateChecker.packageVersion))
        manualCoordinator.menuAction()
        checkEqual(manualChecker?.checkCalls, [true])
        checkEqual(manualCoordinator.nextCheckDeadline, 86_450)
        checkEqual(manualEnv.saved, [20_000])

        let (rescheduleCoordinator, rescheduleChecker, _, rescheduleEnv, _) = makeScheduleCoordinator(fake: true)
        rescheduleEnv.updateClock = 50
        rescheduleCoordinator.start(now: 50)
        rescheduleCoordinator.rescheduleNow()
        checkEqual(rescheduleChecker?.rescheduleCount, 1)
        checkEqual(rescheduleCoordinator.nextCheckDeadline, 0)
    }

    runTest("real coordinator exposes exact deadlines and avoids busy loops") {
        let (coordinator, _, checker, environment, _) = makeScheduleCoordinator(fake: false)
        var changes: [TimeInterval?] = []
        coordinator.onScheduleChange = { changes.append(coordinator.nextCheckDeadline) }
        coordinator.start(now: 50)
        checkEqual(coordinator.nextCheckDeadline, 80)

        coordinator.maybeCheck(settings: Settings(updateCheck: .off))
        check(coordinator.nextCheckDeadline == nil, "off clears the deadline")
        let offChanges = changes.count

        coordinator.start(now: 50)
        environment.updateClock = 50
        environment.updateLastCheck = 9_900
        coordinator.maybeCheck(
            settings: Settings(updateCheck: .daily, lastUpdateCheck: 9_900)
        )
        checkEqual(coordinator.nextCheckDeadline, 86_350)

        environment.updateClock = 100
        coordinator.rescheduleNow()
        checkEqual(checker?.updateDueAt, 0)
        check(coordinator.nextCheckDeadline.map { $0 <= 100 } == true, "rescheduleNow must be immediate")
        let afterReschedule = changes.count
        check(afterReschedule > offChanges)

        coordinator.maybeCheck(
            settings: Settings(updateCheck: .daily, lastUpdateCheck: 9_900)
        )
        checkEqual(coordinator.nextCheckDeadline, 86_400)
        let settled = changes.count

        coordinator.maybeCheck(
            settings: Settings(updateCheck: .daily, lastUpdateCheck: 9_900)
        )
        check(coordinator.nextCheckDeadline == 86_400, "cooldown must not loop")
        check(changes.count == settled, "no extra callback when the deadline is unchanged")
    }

    runTest("clock change and wake recompute the next deadline") {
        let (coordinator, checker, _, environment, unix) = makeScheduleCoordinator(fake: true)
        environment.updateClock = 50
        environment.updateLastCheck = 19_000
        unix.value = 20_000
        coordinator.start(now: 50)
        coordinator.maybeCheck(settings: Settings(updateCheck: .daily, lastUpdateCheck: 19_000))
        checkEqual(coordinator.nextCheckDeadline, 80)

        environment.updateClock = 1_000
        unix.value = 20_000 + 2 * 86_400
        NotificationCenter.default.post(name: .NSSystemClockDidChange, object: nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        checkEqual(checker?.refreshCalls.last?.unixNow, 20_000 + 2 * 86_400)
        checkEqual(coordinator.nextCheckDeadline, 1_000)

        environment.updateClock = 2_000
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        checkEqual(checker?.refreshCalls.last?.now, 2_000)
        checkEqual(coordinator.nextCheckDeadline, 2_000)
    }

    print("PASS update schedule: exact deadlines, callbacks, off/demo/manual/backoff, clock jumps and wake")
}
