import Foundation
@testable import OrangeBeamAppKit
import OrangeBeamCore

private final class QAUpdateChecker: UpdateChecking {
    struct MaybeCall {
        let now: TimeInterval
        let isDemo: Bool
        let unixNow: UInt64
    }

    struct DeferCall {
        let now: TimeInterval
        let delay: TimeInterval
    }

    var isChecking = false
    var availableUpdate: UpdateChecker.AvailableUpdate?
    var lastFailure: String?
    var checkResult: Result<UpdateChecker.Outcome, Error>?
    var maybeResult: Result<UpdateChecker.Outcome, Error>?
    var checkCalls: [Bool] = []
    var maybeCalls: [MaybeCall] = []
    var deferCalls: [DeferCall] = []
    var rescheduleCount = 0

    func check(
        manual: Bool,
        completion: ((Result<UpdateChecker.Outcome, Error>) -> Void)?
    ) -> Bool {
        if isChecking { return false }
        checkCalls.append(manual)
        isChecking = true
        if let result = checkResult {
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
        maybeCalls.append(MaybeCall(now: now, isDemo: isDemo, unixNow: unixNow))
        guard let result = maybeResult else { return false }
        isChecking = true
        apply(result)
        completion?(result)
        return true
    }

    func deferNextCheck(now: TimeInterval, delay: TimeInterval) {
        deferCalls.append(DeferCall(now: now, delay: delay))
    }

    func rescheduleNow() { rescheduleCount += 1 }

    private func apply(_ result: Result<UpdateChecker.Outcome, Error>) {
        isChecking = false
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

private final class QAUpdateEnvironment: UpdateEnvironment {
    struct Alert {
        let title: String
        let detail: String
        let buttons: [String]
    }

    var updateClock: TimeInterval = 100
    var updateIsDemo = false
    var updateIsClosing = false
    var updateLastCheck: UInt64?
    var saved: [UInt64] = []
    var refreshCount = 0
    var messages: [String] = []
    var alerts: [Alert] = []
    var opened: [String] = []
    var alertChoice = 1

    func saveLastUpdateCheck(_ timestamp: UInt64) {
        updateLastCheck = timestamp
        saved.append(timestamp)
    }

    func refreshUpdatePresentation() { refreshCount += 1 }
    func setUpdateMessage(_ text: String) { messages.append(text) }
    func updateAlert(title: String, detail: String, buttons: [String]) -> Int {
        alerts.append(Alert(title: title, detail: detail, buttons: buttons))
        return alertChoice
    }
    func openUpdateURL(_ text: String) { opened.append(text) }
}

/// Characterizes manual/scheduled update flows with a fake network checker and
/// fake AppKit side effects. No request or alert reaches the system.
func qaUpdateCoordinator() throws {
    func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw MessageError("UpdateCoordinator QA: " + message) }
    }

    func makeCoordinator() -> (UpdateCoordinator, QAUpdateChecker, QAUpdateEnvironment) {
        let checker = QAUpdateChecker()
        let environment = QAUpdateEnvironment()
        let coordinator = UpdateCoordinator(checker: checker, installedWithHomebrew: { false })
        coordinator.environment = environment
        return (coordinator, checker, environment)
    }

    let page = UpdateChecker.releasesPage
    let valid = page + "/tag/v1.2.3-beta.1"
    for brew in [false, true] {
        let checker = QAUpdateChecker()
        let env = QAUpdateEnvironment()
        let coordinator = UpdateCoordinator(checker: checker, installedWithHomebrew: { brew })
        coordinator.environment = env
        env.alertChoice = brew ? 1 : 0
        for text in [valid, "", "file:///tmp/a", "http://github.com/woyin/OrangeBeam/releases", "https://github.com.evil.test/woyin/OrangeBeam/releases", "https://github.com@evil.test/woyin/OrangeBeam/releases", "https://github.com:444/woyin/OrangeBeam/releases", "https://github.com/other/OrangeBeam/releases", page + "-evil", page + "/tag/%2e%2e", page + "/tag/../other", page + "?next=evil"] {
            checker.availableUpdate = .init(version: "1.2.3", url: text)
            coordinator.menuAction()
            try require(env.opened.last == (text == valid ? valid : page), "unsafe release link: \(text)")
        }
    }
    let unsafe = try UpdateChecker.parseReleases(Data(#"[{"tag_name":"v1.0.0","html_url":"file:///tmp/x"}]"#.utf8))
    try require(unsafe.first?.url == page, "unsafe API URL retained")

    let (scheduled, scheduledChecker, scheduledEnv) = makeCoordinator()
    scheduled.start(now: 50)
    try require(scheduledChecker.deferCalls.last?.now == 50 && scheduledChecker.deferCalls.last?.delay == 30,
                "startup did not defer the first check")
    try require(scheduled.statusLine().contains("尚未检查"), "initial status is not shown")

    let release = Release(tag: "v1.1.0", prerelease: false, url: "https://example.invalid")
    scheduledChecker.maybeResult = .success(.available(version: Version.parse("1.1.0")!, release: release))
    scheduled.maybeCheck(settings: Settings(updateCheck: .daily))
    try require(scheduledChecker.maybeCalls.count == 1 && !scheduledChecker.maybeCalls[0].isDemo,
                "scheduled check was not forwarded")
    try require(scheduledEnv.saved.count == 1 && scheduledEnv.refreshCount == 1,
                "successful scheduled check was not saved and refreshed")
    try require(scheduledEnv.messages.last?.contains("发现新版本 1.1.0") == true,
                "scheduled update did not announce the version")
    try require(scheduledEnv.alerts.isEmpty, "scheduled check showed a modal alert")
    try require(scheduled.availableUpdate?.version == "1.1.0", "available update was not exposed")
    try require(scheduled.statusLine().contains("有新版本 1.1.0"), "panel status missed the update")
    try require(scheduledChecker.deferCalls.last?.delay == UpdateChecker.duePeriod,
                "finished check did not enter the cooldown")

    scheduledEnv.alertChoice = 1
    scheduled.menuAction()
    try require(scheduledEnv.alerts.last?.title == "发现新版本 1.1.0", "known update did not open guidance")
    try require(scheduledEnv.opened.isEmpty, "Later choice unexpectedly opened a URL")

    let (manualUpToDate, upToDateChecker, upToDateEnv) = makeCoordinator()
    upToDateChecker.checkResult = .success(.upToDate(current: UpdateChecker.packageVersion))
    manualUpToDate.menuAction()
    try require(upToDateChecker.checkCalls == [true], "manual up-to-date check was not started")
    try require(upToDateEnv.messages.first == "正在检查更新…" && upToDateEnv.messages.contains("已是最新版本。"),
                "manual up-to-date messages missing")
    try require(upToDateEnv.alerts.last?.title == "已是最新版本" && upToDateEnv.saved.count == 1,
                "manual up-to-date result was not reported")

    let (manualFailure, failureChecker, failureEnv) = makeCoordinator()
    failureChecker.checkResult = .failure(MessageError("offline\nretry later"))
    manualFailure.menuAction()
    try require(failureEnv.alerts.last?.title == "检查更新失败" && failureEnv.alerts.last?.detail == "offline\nretry later",
                "manual failure alert lost the error detail")
    try require(failureEnv.saved.isEmpty, "failed check overwrote the last success time")

    let (scheduledFailure, scheduledFailureChecker, scheduledFailureEnv) = makeCoordinator()
    scheduledFailureChecker.maybeResult = .failure(MessageError("timeout"))
    scheduledFailure.maybeCheck(settings: Settings(updateCheck: .daily))
    try require(scheduledFailureEnv.alerts.isEmpty, "scheduled failure showed a modal alert")
    try require(scheduledFailure.statusLine().contains("上次检查失败：timeout"), "failure was missing from panel status")

    let (inProgress, progressChecker, progressEnv) = makeCoordinator()
    progressChecker.isChecking = true
    inProgress.menuAction()
    try require(progressChecker.checkCalls.isEmpty && progressEnv.alerts.isEmpty,
                "manual check started while another was running")
    try require(progressEnv.messages.last == "正在检查更新，请稍候；结果会显示在菜单栏和本面板。",
                "in-progress message missing")
    inProgress.rescheduleNow()
    try require(progressChecker.rescheduleCount == 1, "frequency change did not reschedule")

    let (closing, closingChecker, closingEnv) = makeCoordinator()
    closingEnv.updateIsClosing = true
    closing.maybeCheck(settings: Settings(updateCheck: .daily))
    try require(closingChecker.maybeCalls.isEmpty, "closing app started a scheduled check")

    let (demo, demoChecker, demoEnv) = makeCoordinator()
    demoEnv.updateIsDemo = true
    demo.maybeCheck(settings: Settings(updateCheck: .daily))
    try require(demoChecker.maybeCalls.first?.isDemo == true, "demo mode was not forwarded to the checker")

    print("PASS update coordinator: startup delay, manual/scheduled results, alerts, status and cooldown")
}
