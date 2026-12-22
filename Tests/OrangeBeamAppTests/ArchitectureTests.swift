import AppKit
import Foundation
@testable import OrangeBeamAppKit
import OrangeBeamCore

func runArchitectureTests() {
    runRemoteSessionCoordinatorTests()
    runEffectsCoordinatorTests()
    runTest("remote status presenter keeps battery and charging text") {
        let line = RemoteStatusPresenter.line(
            status: .connected("蓝牙"),
            battery: (level: 80, status: 2),
            stoppingRemote: false,
            autoReconnect: true
        )
        check(line.0.isEqual(NSColor.systemGreen))
        checkEqual(line.1, "蓝牙已连接 · 电量 80%（充电中）")
    }

    runTest("update checker enforces the startup grace and cooldown") {
        let checker = UpdateChecker()
        checker.deferNextCheck(now: 100, delay: 30)
        checkEqual(checker.updateDueAt, 130)
        check(!checker.maybeCheck(now: 129, settings: Settings(updateCheck: .daily), unixNow: 1_000))
        checker.rescheduleNow()
        checkEqual(checker.updateDueAt, 0)
        check(!checker.maybeCheck(now: 0, settings: Settings(updateCheck: .off), unixNow: 1_000))
        checkEqual(checker.updateDueAt, UpdateChecker.duePeriod)
    }
}
