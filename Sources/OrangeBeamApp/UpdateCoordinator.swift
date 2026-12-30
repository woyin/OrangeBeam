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
    /// Quit gracefully so the detached replacement helper can install the
    /// verified update and relaunch the app.
    func quitForSelfUpdate()
}

/// Downloads, verifies and installs a release into the running bundle.
/// Injected so tests can characterize the flow without touching the network
/// or the real application bundle.
protocol SelfUpdateInstalling: AnyObject {
    var isInstalling: Bool { get }
    @discardableResult
    func startInstall(
        downloadURL: URL,
        expectedSHA256: String,
        progress: @escaping (AppDownloadProgress) -> Void,
        completion: @escaping (Result<AppUpdateResult, Error>) -> Void
    ) -> Bool
}

/// Production implementation backed by `AppSelfUpdater`. The blocking
/// download/verify/replace work runs off the main thread; progress and
/// completion are delivered on the main thread.
final class AppSelfUpdateService: SelfUpdateInstalling {
    private let configuration: () -> AppSelfUpdaterConfiguration?
    private var running = false

    init(
        configuration: @escaping () -> AppSelfUpdaterConfiguration? = AppSelfUpdateService.runningAppConfiguration
    ) {
        self.configuration = configuration
    }

    var isInstalling: Bool { running }

    static func runningAppConfiguration() -> AppSelfUpdaterConfiguration? {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension.lowercased() == "app" else { return nil }
        return AppSelfUpdaterConfiguration(
            currentVersion: UpdateChecker.packageVersion,
            destinationAppURL: bundle,
            oldProcessIdentifier: getpid(),
            waitTimeout: 60
        )
    }

    @discardableResult
    func startInstall(
        downloadURL: URL,
        expectedSHA256: String,
        progress: @escaping (AppDownloadProgress) -> Void,
        completion: @escaping (Result<AppUpdateResult, Error>) -> Void
    ) -> Bool {
        guard !running, let configuration = configuration() else { return false }
        running = true
        let updater = AppSelfUpdater(configuration: configuration)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result: Result<AppUpdateResult, Error>
            do {
                result = .success(
                    try updater.update(
                        from: downloadURL,
                        expectedSHA256: expectedSHA256,
                        progress: progress
                    )
                )
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async {
                self?.running = false
                completion(result)
            }
        }
        return true
    }
}

/// Owns scheduled/manual update checks, result presentation, the self-update
/// flow and Homebrew upgrade guidance. Network and parsing stay in
/// `UpdateChecker`; verification and bundle replacement stay in
/// `AppSelfUpdater`.
final class UpdateCoordinator {
    weak var environment: UpdateEnvironment?
    private let checker: UpdateChecking
    private let installedWithHomebrew: () -> Bool
    private let installDirectoryWritable: () -> Bool
    private let isAppBundle: () -> Bool
    private let selfUpdater: SelfUpdateInstalling
    private let unixClock: () -> UInt64
    private var lastSettings: Settings?
    private var clockObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var isFinishingCheck = false
    private var isStartingSelfUpdate = false
    private var hasInstalledUpdate = false
    private var lastProgressMessage: String?

    /// Exact monotonic deadline for the next scheduled check, or nil when no
    /// wakeup is needed. Safe to read from the maintenance scheduler.
    private(set) var nextCheckDeadline: TimeInterval?
    /// Called on the main thread whenever `nextCheckDeadline` changes.
    var onScheduleChange: (() -> Void)?

    init(
        checker: UpdateChecking = UpdateChecker(),
        installedWithHomebrew: @escaping () -> Bool = UpdateChecker.installedWithHomebrew,
        installDirectoryWritable: @escaping () -> Bool = UpdateCoordinator.installDirectoryWritable,
        isAppBundle: @escaping () -> Bool = UpdateCoordinator.runningFromAppBundle,
        selfUpdater: SelfUpdateInstalling = AppSelfUpdateService(),
        unixClock: @escaping () -> UInt64 = { UInt64(Date().timeIntervalSince1970) }
    ) {
        self.checker = checker
        self.installedWithHomebrew = installedWithHomebrew
        self.installDirectoryWritable = installDirectoryWritable
        self.isAppBundle = isAppBundle
        self.selfUpdater = selfUpdater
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

    static func runningFromAppBundle() -> Bool {
        Bundle.main.bundleURL.pathExtension.lowercased() == "app"
    }

    static func installDirectoryWritable() -> Bool {
        let parent = Bundle.main.bundleURL.deletingLastPathComponent()
        return access(parent.path, W_OK | X_OK) == 0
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
        if isStartingSelfUpdate || selfUpdater.isInstalling || hasInstalledUpdate {
            environment?.setUpdateMessage(
                hasInstalledUpdate ? "更新已安装，正在重启应用…" : "正在下载或安装更新，请稍候…"
            )
            return
        }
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

    // MARK: Self-update flow

    private func offerUpdate(version: String, url: String) {
        guard let environment else { return }
        if isStartingSelfUpdate || selfUpdater.isInstalling || hasInstalledUpdate {
            environment.setUpdateMessage(
                hasInstalledUpdate ? "更新已安装，正在重启应用…" : "正在下载或安装更新，请稍候…"
            )
            return
        }
        let current = UpdateChecker.packageVersion.asString
        let destination = UpdateChecker.safeReleaseURL(url)
        let known = checker.availableUpdate
        let release = Release(
            tag: "v\(version)",
            prerelease: false,
            url: destination,
            downloadURL: known?.downloadURL,
            sha256: known?.sha256
        )
        let availability = SelfUpdateAvailability.evaluate(
            release: release,
            installedViaHomebrew: installedWithHomebrew(),
            installDirectoryWritable: installDirectoryWritable(),
            isAppBundle: isAppBundle()
        )
        switch availability {
        case let .direct(downloadURL, sha256):
            let choice = environment.updateAlert(
                title: "发现新版本 \(version)",
                detail: "当前版本 \(current)。可以立即下载、校验并自动重启完成更新；失败时会保留当前应用。",
                buttons: ["立即更新", "打开发布页", "稍后"]
            )
            switch choice {
            case 0:
                startSelfUpdate(
                    version: version,
                    destination: destination,
                    downloadURL: downloadURL,
                    sha256: sha256
                )
            case 1:
                environment.openUpdateURL(destination)
            default:
                break
            }
        case let .homebrew(downloadURL, sha256, brewCommand):
            let choice = environment.updateAlert(
                title: "发现新版本 \(version)",
                detail: "当前版本 \(current)。检测到通过 Homebrew 安装，建议在终端运行：\n\(brewCommand)\n也可以直接覆盖更新（下载后校验 SHA-256，失败会保留当前应用）。",
                buttons: ["直接覆盖更新", "打开发布页", "稍后"]
            )
            switch choice {
            case 0:
                startSelfUpdate(
                    version: version,
                    destination: destination,
                    downloadURL: downloadURL,
                    sha256: sha256
                )
            case 1:
                environment.openUpdateURL(destination)
            default:
                break
            }
        case let .openWeb(fallbackURL, reason):
            let choice = environment.updateAlert(
                title: "发现新版本 \(version)",
                detail: "当前版本 \(current)。\(fallbackText(reason))",
                buttons: ["打开发布页", "稍后"]
            )
            if choice == 0 {
                environment.openUpdateURL(UpdateChecker.safeReleaseURL(fallbackURL))
            }
        }
    }

    private func fallbackText(_ reason: SelfUpdateFallbackReason) -> String {
        switch reason {
        case .notAppBundle:
            return "当前不是通过 .app 应用包运行，无法自动安装，请打开发布页下载。"
        case .missingAsset:
            return "该版本缺少 macOS 安装包，请打开发布页下载。"
        case .untrustedDownloadURL:
            return "更新下载地址未通过安全校验，请打开发布页下载。"
        case .missingSHA256:
            return "该版本缺少 SHA-256 校验值，无法安全自动更新，请打开发布页下载。"
        case .readOnlyInstallLocation:
            return "当前应用所在目录不可写，请打开发布页下载后手动安装。"
        }
    }

    private func startSelfUpdate(
        version: String,
        destination: String,
        downloadURL: String,
        sha256: String
    ) {
        guard let environment else { return }
        guard !isStartingSelfUpdate, !selfUpdater.isInstalling, !hasInstalledUpdate else {
            environment.setUpdateMessage("正在下载或安装更新，请稍候…")
            return
        }
        guard let url = URL(string: downloadURL), isTrustedDownloadURL(downloadURL) else {
            environment.setUpdateMessage("更新下载地址未通过安全校验，请打开发布页下载。")
            environment.openUpdateURL(UpdateChecker.safeReleaseURL(destination))
            return
        }
        guard let expected = parseSHA256Digest(sha256) else {
            environment.setUpdateMessage("该版本缺少有效的 SHA-256 校验值，请打开发布页下载。")
            environment.openUpdateURL(UpdateChecker.safeReleaseURL(destination))
            return
        }
        isStartingSelfUpdate = true
        lastProgressMessage = nil
        environment.setUpdateMessage("正在下载更新 \(version)…")
        environment.refreshUpdatePresentation()
        let started = selfUpdater.startInstall(
            downloadURL: url,
            expectedSHA256: expected,
            progress: { [weak self] progress in
                guard let self else { return }
                if Thread.isMainThread {
                    self.reportProgress(progress)
                } else {
                    DispatchQueue.main.async { self.reportProgress(progress) }
                }
            },
            completion: { [weak self] result in
                self?.finishSelfUpdate(version: version, result: result)
            }
        )
        if !started {
            isStartingSelfUpdate = false
            lastProgressMessage = nil
            environment.setUpdateMessage("无法开始更新，请打开发布页手动下载。")
            environment.refreshUpdatePresentation()
        }
    }

    private func reportProgress(_ progress: AppDownloadProgress) {
        guard let environment, isStartingSelfUpdate else { return }
        let text: String
        if let expected = progress.expectedBytes, expected > 0 {
            let percent = min(100, max(0, Int((Double(progress.bytesReceived) / Double(expected) * 100).rounded())))
            if percent >= 100 {
                text = "下载完成，正在校验并安装更新…"
            } else {
                text = "正在下载更新… \(percent)%"
            }
        } else {
            let megabytes = Double(progress.bytesReceived) / (1024 * 1024)
            text = String(format: "正在下载更新… %.1f MB", megabytes)
        }
        guard text != lastProgressMessage else { return }
        lastProgressMessage = text
        environment.setUpdateMessage(text)
    }

    private func finishSelfUpdate(version: String, result: Result<AppUpdateResult, Error>) {
        isStartingSelfUpdate = false
        lastProgressMessage = nil
        guard let environment else { return }
        switch result {
        case let .success(update):
            hasInstalledUpdate = true
            environment.setUpdateMessage("更新已校验，正在重启以完成安装 \(update.version)…")
            environment.refreshUpdatePresentation()
            environment.quitForSelfUpdate()
        case let .failure(error):
            let text = errorMessage(error)
            logStandardError("SELF-UPDATE failed: \(text)")
            environment.setUpdateMessage("更新失败，原应用保持不变：\(text)")
            environment.refreshUpdatePresentation()
            let destination = UpdateChecker.safeReleaseURL(
                checker.availableUpdate?.url ?? UpdateChecker.releasesPage
            )
            let choice = environment.updateAlert(
                title: "更新失败",
                detail: "\(text)\n\n更新未完成，原应用保持不变（如已开始替换会自动回滚）。",
                buttons: ["打开发布页", "好"]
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
