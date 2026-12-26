import AppKit
import Foundation
import OrangeBeamCore

/// Narrow interface around the network checker so update UI flows can be
/// characterized without making real GitHub requests.
protocol UpdateChecking: AnyObject {
    var isChecking: Bool { get }
    var availableUpdate: UpdateChecker.AvailableUpdate? { get }
    var lastFailure: String? { get }
    var nextCheckDeadline: TimeInterval? { get }
    var onScheduleChange: (() -> Void)? { get set }
    func check(
        manual: Bool,
        completion: ((Result<UpdateChecker.Outcome, Error>) -> Void)?
    ) -> Bool
    func maybeCheck(
        now: TimeInterval,
        settings: Settings,
        unixNow: UInt64,
        isDemo: Bool,
        completion: ((Result<UpdateChecker.Outcome, Error>) -> Void)?
    ) -> Bool
    func deferNextCheck(now: TimeInterval, delay: TimeInterval)
    func rescheduleNow()
    func refreshSchedule(now: TimeInterval, settings: Settings, unixNow: UInt64, isDemo: Bool)
}

extension UpdateChecking {
    var nextCheckDeadline: TimeInterval? { nil }
    var onScheduleChange: (() -> Void)? {
        get { nil }
        set {}
    }
    func refreshSchedule(
        now: TimeInterval,
        settings: Settings,
        unixNow: UInt64,
        isDemo: Bool = false
    ) {}
}

extension UpdateChecker: UpdateChecking {}

/// AppKit-side effects the update flow needs from the application shell.
protocol UpdateEnvironment: AnyObject {
    var updateClock: TimeInterval { get }
    var updateIsDemo: Bool { get }
    var updateIsClosing: Bool { get }
    var updateLastCheck: UInt64? { get }
    func saveLastUpdateCheck(_ timestamp: UInt64)
    func refreshUpdatePresentation()
    func setUpdateMessage(_ text: String)
    func updateAlert(title: String, detail: String, buttons: [String]) -> Int
    func openUpdateURL(_ text: String)
}

/// Owns scheduled/manual update checks, result presentation and the Homebrew
/// upgrade guidance. Network and parsing stay in `UpdateChecker`.
final class UpdateCoordinator {
    weak var environment: UpdateEnvironment?
    private let checker: UpdateChecking
    private let installedWithHomebrew: () -> Bool
    private let unixClock: () -> UInt64
    private var lastSettings: Settings?
    private var clockObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var isFinishingCheck = false

    /// Exact monotonic deadline for the next scheduled check, or nil when no
    /// wakeup is needed. Safe to read from the maintenance scheduler.
    private(set) var nextCheckDeadline: TimeInterval?
    /// Called on the main thread whenever `nextCheckDeadline` changes.
    var onScheduleChange: (() -> Void)?

    init(
        checker: UpdateChecking = UpdateChecker(),
        installedWithHomebrew: @escaping () -> Bool = UpdateChecker.installedWithHomebrew,
        unixClock: @escaping () -> UInt64 = { UInt64(Date().timeIntervalSince1970) }
    ) {
        self.checker = checker
        self.installedWithHomebrew = installedWithHomebrew
        self.unixClock = unixClock
        checker.onScheduleChange = { [weak self] in self?.refreshDeadline() }
        clockObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemClockDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.rescheduleAfterClockChange()
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.rescheduleAfterClockChange()
        }
    }

    deinit {
        if let clockObserver {
            NotificationCenter.default.removeObserver(clockObserver)
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    var availableUpdate: UpdateChecker.AvailableUpdate? {
        checker.availableUpdate
    }

    /// Preserve the startup grace period before the first scheduled check.
    func start(now: TimeInterval) {
        checker.deferNextCheck(now: now, delay: 30)
        refreshDeadline()
    }

    func maybeCheck(settings: Settings) {
        guard let environment, !environment.updateIsClosing else {
            refreshDeadline()
            return
        }
        lastSettings = settings
        _ = checker.maybeCheck(
            now: environment.updateClock,
            settings: settings,
            unixNow: unixClock(),
            isDemo: environment.updateIsDemo
        ) { [weak self] result in
            self?.finish(result, manual: false)
        }
        refreshDeadline()
    }

    func menuAction() {
        if let known = checker.availableUpdate {
            offerUpdate(version: known.version, url: known.url)
            return
        }
        if !check(manual: true) {
            environment?.setUpdateMessage("正在检查更新，请稍候；结果会显示在菜单栏和本面板。")
        }
    }

    func rescheduleNow() {
        checker.rescheduleNow()
        refreshDeadline()
    }

    /// Manual checks report every outcome in an alert; scheduled ones only
    /// announce a new version. False means a check was already running.
    @discardableResult
    private func check(manual: Bool) -> Bool {
        guard let environment else { return false }
        if checker.isChecking { return false }
        if manual {
            environment.setUpdateMessage("正在检查更新…")
        }
        let started = checker.check(manual: manual) { [weak self] result in
            self?.finish(result, manual: manual)
        }
        refreshDeadline()
        return started
    }

    private func finish(
        _ result: Result<UpdateChecker.Outcome, Error>,
        manual: Bool
    ) {
        guard let environment else { return }
        isFinishingCheck = true
        defer {
            isFinishingCheck = false
            refreshDeadline()
        }
        let now = environment.updateClock
        let stamp = unixClock()
        checker.deferNextCheck(now: now, delay: UpdateChecker.duePeriod)
        switch result {
        case let .failure(error):
            let text = errorMessage(error)
            logStandardError("UPDATE check failed: \(text)")
            environment.refreshUpdatePresentation()
            if manual {
                _ = environment.updateAlert(title: "检查更新失败", detail: text, buttons: ["好"])
            }
        case let .success(outcome):
            environment.saveLastUpdateCheck(stamp)
            environment.refreshUpdatePresentation()
            switch outcome {
            case let .upToDate(version):
                if manual {
                    environment.setUpdateMessage("已是最新版本。")
                    _ = environment.updateAlert(
                        title: "已是最新版本",
                        detail: "当前版本 \(version.asString)。",
                        buttons: ["好"]
                    )
                }
            case let .available(version, release):
                environment.setUpdateMessage("发现新版本 \(version.asString)，可在菜单栏中查看。")
                if manual {
                    offerUpdate(version: version.asString, url: release.url)
                }
            }
        }
        if let settings = currentSettings() {
            checker.refreshSchedule(
                now: now,
                settings: settings,
                unixNow: stamp,
                isDemo: environment.updateIsDemo
            )
        }
    }

    private func currentSettings() -> Settings? {
        guard let environment, var settings = lastSettings else { return nil }
        settings.lastUpdateCheck = environment.updateLastCheck
        return settings
    }

    private func rescheduleAfterClockChange() {
        guard let environment else {
            refreshDeadline()
            return
        }
        if let settings = currentSettings() {
            checker.refreshSchedule(
                now: environment.updateClock,
                settings: settings,
                unixNow: unixClock(),
                isDemo: environment.updateIsDemo
            )
        }
        refreshDeadline()
    }

    private func refreshDeadline() {
        if isFinishingCheck { return }
        let value: TimeInterval?
        if let environment, environment.updateIsClosing || environment.updateIsDemo {
            value = nil
        } else {
            value = checker.nextCheckDeadline
        }
        guard value != nextCheckDeadline else { return }
        nextCheckDeadline = value
        onScheduleChange?()
    }

    private func offerUpdate(version: String, url: String) {
        guard let environment else { return }
        let current = UpdateChecker.packageVersion.asString
        let destination = UpdateChecker.safeReleaseURL(url)
        if installedWithHomebrew() {
            let choice = environment.updateAlert(
                title: "发现新版本 \(version)",
                detail: "当前版本 \(current)。通过 Homebrew 安装的，请在终端运行：\n\(UpdateChecker.brewUpgradeCommand)",
                buttons: ["复制更新命令", "查看更新内容", "稍后"]
            )
            switch choice {
            case 0:
                let board = NSPasteboard.general
                board.clearContents()
                board.setString(UpdateChecker.brewUpgradeCommand, forType: .string)
                environment.setUpdateMessage("已复制：\(UpdateChecker.brewUpgradeCommand)")
            case 1:
                environment.openUpdateURL(destination)
            default:
                break
            }
        } else {
            let choice = environment.updateAlert(
                title: "发现新版本 \(version)",
                detail: "当前版本 \(current)。",
                buttons: ["打开下载页", "稍后"]
            )
            if choice == 0 {
                environment.openUpdateURL(destination)
            }
        }
    }

    /// Panel line: installed version and when the last check succeeded.
    func statusLine() -> String {
        let current = UpdateChecker.packageVersion.asString
        let when: String
        if let failure = checker.lastFailure {
            let first = failure.split(separator: "\n").first.map(String.init) ?? ""
            when = "上次检查失败：\(first.trimmingCharacters(in: .whitespaces))"
        } else if let last = environment?.updateLastCheck {
            let now = UInt64(Date().timeIntervalSince1970)
            let days = (now > last ? now - last : 0) / 86_400
            when = days == 0 ? "上次检查：今天" : "上次检查：\(days) 天前"
        } else {
            when = "尚未检查"
        }
        if let update = checker.availableUpdate {
            return "当前 \(current) · 有新版本 \(update.version)"
        }
        return "当前 \(current) · \(when)"
    }
}
