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
    var quitForSelfUpdateCount = 0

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
    func quitForSelfUpdate() { quitForSelfUpdateCount += 1 }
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
    let asset = "https://github.com/woyin/OrangeBeam/releases/download/v1.2.3/Orange-Beam-macos-arm64.zip"
    let digest = String(repeating: "a", count: 64)
    for brew in [false, true] {
        let checker = QAUpdateChecker()
        let env = QAUpdateEnvironment()
        let coordinator = UpdateCoordinator(
            checker: checker,
            installedWithHomebrew: { brew },
            installDirectoryWritable: { true },
            isAppBundle: { true },
            selfUpdater: QASelfUpdater()
        )
        coordinator.environment = env
        env.alertChoice = 1
        for text in [valid, "", "file:///tmp/a", "http://github.com/woyin/OrangeBeam/releases", "https://github.com.evil.test/woyin/OrangeBeam/releases", "https://github.com@evil.test/woyin/OrangeBeam/releases", "https://github.com:444/woyin/OrangeBeam/releases", "https://github.com/other/OrangeBeam/releases", page + "-evil", page + "/tag/%2e%2e", page + "/tag/../other", page + "?next=evil"] {
            checker.availableUpdate = .init(version: "1.2.3", url: text, downloadURL: asset, sha256: digest)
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

private final class QASelfUpdater: SelfUpdateInstalling {
    var isInstalling = false
    var startResult = true
    var startCalls: [(url: String, sha: String)] = []
    var progressHandler: ((AppDownloadProgress) -> Void)?
    var completion: ((Result<AppUpdateResult, Error>) -> Void)?

    func startInstall(
        downloadURL: URL,
        expectedSHA256: String,
        progress: @escaping (AppDownloadProgress) -> Void,
        completion: @escaping (Result<AppUpdateResult, Error>) -> Void
    ) -> Bool {
        guard startResult else { return false }
        startCalls.append((downloadURL.absoluteString, expectedSHA256))
        isInstalling = true
        progressHandler = progress
        self.completion = completion
        return true
    }

    func succeed(version: String) {
        isInstalling = false
        let result = AppUpdateResult(
            version: version,
            destinationAppURL: URL(fileURLWithPath: "/tmp/x/Orange Beam.app"),
            backupURL: URL(fileURLWithPath: "/tmp/x/backup"),
            logURL: URL(fileURLWithPath: "/tmp/x/install.log"),
            workingDirectory: URL(fileURLWithPath: "/tmp/x/work"),
            helperPID: 42,
            helperExitStatus: nil,
            replacementCompleted: false
        )
        completion?(.success(result))
    }

    func fail(_ error: Error) {
        isInstalling = false
        completion?(.failure(error))
    }
}

/// Characterizes the self-update flow with a fake installer: direct install,
/// Homebrew choice, fallbacks, reentrancy and failure safety.
func runUpdateSelfUpdateTests() {
    let page = UpdateChecker.releasesPage
    let asset = "https://github.com/woyin/OrangeBeam/releases/download/v1.2.3/Orange-Beam-macos-arm64.zip"
    let digest = String(repeating: "ab", count: 32)

    func makeFlow(
        brew: Bool = false,
        writable: Bool = true,
        bundle: Bool = true
    ) -> (UpdateCoordinator, QAUpdateChecker, QAUpdateEnvironment, QASelfUpdater) {
        let checker = QAUpdateChecker()
        let env = QAUpdateEnvironment()
        let updater = QASelfUpdater()
        let coordinator = UpdateCoordinator(
            checker: checker,
            installedWithHomebrew: { brew },
            installDirectoryWritable: { writable },
            isAppBundle: { bundle },
            selfUpdater: updater
        )
        coordinator.environment = env
        checker.availableUpdate = .init(
            version: "1.2.3",
            url: page + "/tag/v1.2.3",
            downloadURL: asset,
            sha256: digest
        )
        return (coordinator, checker, env, updater)
    }

    runTest("update checker parses release asset URL and SHA-256") {
        let json = #"""
        [{"tag_name":"v1.2.3","html_url":"https://github.com/woyin/OrangeBeam/releases/tag/v1.2.3","prerelease":false,"draft":false,"assets":[{"name":"Orange-Beam-macos-arm64.zip","browser_download_url":"\#(asset)","digest":"sha256:\#(String(repeating: "AB", count: 32))"}]}]
        """#
        let releases = try! UpdateChecker.parseReleases(Data(json.utf8))
        checkEqual(releases.count, 1)
        checkEqual(releases.first?.downloadURL, asset)
        checkEqual(releases.first?.sha256, digest)
        let outcome = UpdateChecker.Outcome.available(
            version: Version.parse("1.2.3")!,
            release: releases[0]
        )
        checkEqual(outcome.availableUpdate?.downloadURL, asset)
        checkEqual(outcome.availableUpdate?.sha256, digest)

        let noAsset = Data(
            #"[{"tag_name":"v1.2.3","html_url":"https://github.com/woyin/OrangeBeam/releases/tag/v1.2.3"}]"#.utf8
        )
        let fallback = try! UpdateChecker.parseReleases(noAsset)
        check(fallback.first?.downloadURL == nil && fallback.first?.sha256 == nil,
              "missing asset must stay nil")
        let badDigest = Data(
            #"[{"tag_name":"v1.2.3","html_url":"https://github.com/woyin/OrangeBeam/releases/tag/v1.2.3","assets":[{"name":"Orange-Beam-macos-arm64.zip","browser_download_url":"https://github.com/woyin/OrangeBeam/releases/download/v1.2.3/Orange-Beam-macos-arm64.zip","digest":"sha256:xyz"}]}]"#.utf8
        )
        let invalid = try! UpdateChecker.parseReleases(badDigest)
        check(invalid.first?.sha256 == nil, "invalid digest must be dropped")
    }

    runTest("direct update installs, restarts and blocks reentrancy") {
        let (coordinator, _, env, updater) = makeFlow()
        var scheduleChanges = 0
        coordinator.onScheduleChange = { scheduleChanges += 1 }
        env.alertChoice = 0
        coordinator.menuAction()
        checkEqual(env.alerts.last?.title, "发现新版本 1.2.3")
        checkEqual(env.alerts.last?.buttons, ["立即更新", "打开发布页", "稍后"])
        checkEqual(updater.startCalls.count, 1)
        checkEqual(updater.startCalls.first?.url, asset)
        checkEqual(updater.startCalls.first?.sha, digest)
        checkEqual(env.messages.last, "正在下载更新 1.2.3…")

        coordinator.menuAction()
        checkEqual(env.alerts.count, 1)
        checkEqual(updater.startCalls.count, 1)
        checkEqual(env.messages.last, "正在下载或安装更新，请稍候…")

        updater.progressHandler?(AppDownloadProgress(bytesReceived: 512, expectedBytes: 1024))
        checkEqual(env.messages.last, "正在下载更新… 50%")
        updater.progressHandler?(AppDownloadProgress(bytesReceived: 1024, expectedBytes: 1024))
        checkEqual(env.messages.last, "下载完成，正在校验并安装更新…")

        updater.succeed(version: "1.2.3")
        checkEqual(env.quitForSelfUpdateCount, 1)
        check(env.messages.last?.contains("正在重启") == true, "success must request restart")
        coordinator.menuAction()
        checkEqual(env.alerts.count, 1)
        checkEqual(env.messages.last, "更新已安装，正在重启应用…")
        checkEqual(scheduleChanges, 0)
        check(coordinator.nextCheckDeadline == nil, "self update must not schedule timers")
    }

    runTest("failed self update keeps the app untouched and reports safely") {
        let (coordinator, _, env, updater) = makeFlow()
        env.alertChoice = 0
        coordinator.menuAction()
        env.alertChoice = 1
        updater.fail(MessageError("更新包 SHA-256 校验失败"))
        checkEqual(env.alerts.last?.title, "更新失败")
        check(env.alerts.last?.detail.contains("更新包 SHA-256 校验失败") == true,
              "failure detail missing")
        check(env.alerts.last?.detail.contains("原应用保持不变") == true,
              "failure must reassure the app is untouched")
        check(env.messages.last?.contains("更新失败，原应用保持不变") == true,
              "failure status missing")
        checkEqual(env.quitForSelfUpdateCount, 0)

        env.alertChoice = 0
        updater.fail(MessageError("磁盘已满"))
        checkEqual(env.opened.last, page + "/tag/v1.2.3")

        env.alertChoice = 0
        coordinator.menuAction()
        checkEqual(updater.startCalls.count, 2)
    }

    runTest("homebrew update advises brew and allows direct overwrite or page") {
        let (coordinator, _, env, updater) = makeFlow(brew: true)
        env.alertChoice = 1
        coordinator.menuAction()
        checkEqual(env.alerts.last?.buttons, ["直接覆盖更新", "打开发布页", "稍后"])
        check(env.alerts.last?.detail.contains("brew upgrade --cask orange-beam") == true,
              "brew advice missing")
        check(env.alerts.last?.detail.contains("建议") == true, "brew recommendation missing")
        checkEqual(updater.startCalls.count, 0)
        checkEqual(env.opened.last, page + "/tag/v1.2.3")

        env.alertChoice = 0
        coordinator.menuAction()
        checkEqual(updater.startCalls.count, 1)
        checkEqual(env.quitForSelfUpdateCount, 0)
        updater.succeed(version: "1.2.3")
        checkEqual(env.quitForSelfUpdateCount, 1)
    }

    runTest("self update falls back to release page when unsafe or unsupported") {
        let cases: [(writable: Bool, bundle: Bool, downloadURL: String?, sha: String?, detail: String)] = [
            (false, true, asset, digest, "不可写"),
            (true, false, asset, digest, ".app"),
            (true, true, nil, digest, "缺少 macOS 安装包"),
            (true, true, asset, nil, "SHA-256"),
            (true, true, "https://evil.example.com/x.zip", digest, "安全校验"),
        ]
        for item in cases {
            let (coordinator, checker, env, updater) = makeFlow(
                writable: item.writable,
                bundle: item.bundle
            )
            checker.availableUpdate = .init(
                version: "1.2.3",
                url: page + "/tag/v1.2.3",
                downloadURL: item.downloadURL,
                sha256: item.sha
            )
            env.alertChoice = 0
            coordinator.menuAction()
            checkEqual(env.alerts.last?.buttons, ["打开发布页", "稍后"])
            check(env.alerts.last?.detail.contains(item.detail) == true,
                  "fallback reason missing: \(item.detail) in \(env.alerts.last?.detail ?? "")")
            checkEqual(updater.startCalls.count, 0)
            checkEqual(env.opened.last, page + "/tag/v1.2.3")
        }
    }

    runTest("self update start failure is reported without installing") {
        let (coordinator, _, env, updater) = makeFlow()
        updater.startResult = false
        env.alertChoice = 0
        coordinator.menuAction()
        checkEqual(env.messages.last, "无法开始更新，请打开发布页手动下载。")
        checkEqual(env.quitForSelfUpdateCount, 0)
        updater.startResult = true
        coordinator.menuAction()
        checkEqual(updater.startCalls.count, 1)
    }
}
