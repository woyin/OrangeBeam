import AppKit
import Carbon
import CoreGraphics
import Dispatch
import Foundation
import OrangeBeamCore
import QuartzCore

/// Product name shown throughout the app. The UI is Chinese-only, so the
/// display name stays 橙现 on every system language (Finder and the privacy
/// lists use InfoPlist.strings for the same name).
func orangeBeamAppName() -> String {
    "橙现"
}

/// Where the shop window posts when a duplicate launch asks it to come forward.
private let showPanelNotificationName = "io.github.woyin.orangebeam.showControls"
/// Native AppKit shell. Every window, menu and drawing call stays on the main
/// thread; device I/O lives in RemoteWorker.
final class AppController: NSObject, NSApplicationDelegate, ControlPanelDelegate {
    /// NSApplication keeps its delegate weakly, so the process keeps one here.
    private static var current: AppController?

    // MARK: Stored state

    private let start = ContinuousClock.now
    private let initialDemo: (effect: Effect, seconds: UInt64)?
    private var settings: Settings
    private var xiaomiSettings: XiaomiRemoteSettings
    private var voiceSettings: VoiceInputSettings
    private var xiaomiModel: String?
    private var presentation: Presentation
    private let capture = ScreenCapture()
    private var overlays: OverlayWindowController?
    private let countdown = CountdownCoordinator()
    private let effects = EffectsCoordinator(captureAllowed: hasScreenCapturePermission())
    private let remote = RemoteSessionCoordinator(unrestored: AppStorage.loadUnrestored())

    private let xiaomi: XiaomiRemoteCoordinator
    private let voice: VoiceInputCoordinator
    private let audioDriverInstaller = AudioDriverInstaller()
    private var audioDriverBusy = false
    private var hotkeys: HotkeyManager?
    private let cursor = CursorHider()
    private let mouseScroll = MainActor.assumeIsolated { MouseScrollController() }
    private var panel: ControlPanel?
    private var message = ""
    private var menuBar: MenuBarController?
    private let talkTimer = TalkTimerCoordinator()
    private var maintenanceTimer: Timer?
    private var displayTimer: Timer?
    private var displayLoopActive = false
    private var signalSources: [DispatchSourceSignal] = []
    /// CADisplayLink needs macOS 14, so the stored reference stays untyped.
    private var displayLink: AnyObject?
    private var displayLinkScreenID: UInt32?
    private var screenObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var clockObserver: NSObjectProtocol?
    private let toast = ToastPresenter()
    private let updates = UpdateCoordinator()
    private var exitAfter: Double?
    private var closing = false
    private var launchFinished = false
    private var stopSignals: StopSignals?
    private var instanceLock: InstanceLock?

    // MARK: Entry point

    /// Starts the native app; demo mode is remote-free, exempt from the
    /// single-instance lock and quits after its own duration.
    static func run(demo: (effect: Effect, seconds: UInt64)?) throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        AppStorage.migrateSupportDir()
        var lock: InstanceLock?
        if demo == nil {
            guard let dir = AppStorage.supportDir("Orange Beam") else {
                throw MessageError("HOME is not set")
            }
            guard let acquired = try InstanceLock.acquire(
                dir.appendingPathComponent("instance.lock")
            ) else {
                // Ask the running copy to show its panel, so a second launch
                // visibly does something instead of quitting silently.
                logStandardError("INSTANCE another Orange Beam is already running; exiting")
                DistributedNotificationCenter.default().postNotificationName(
                    NSNotification.Name(showPanelNotificationName),
                    object: nil,
                    userInfo: nil,
                    deliverImmediately: true
                )
                return
            }
            lock = acquired
        }
        let controller = AppController(demo: demo)
        controller.instanceLock = lock
        controller.stopSignals = try StopSignals.install()
        current = controller
        app.delegate = controller
        app.run()
        current = nil
    }

    private init(demo: (effect: Effect, seconds: UInt64)?) {
        self.initialDemo = demo
        let loaded = AppStorage.loadSettings()
        self.settings = loaded
        var state = Presentation()
        state.radius = loaded.radius
        state.shade = loaded.shade
        state.zoom = loaded.zoom
        state.laserSize = loaded.laserSize
        state.boxBorder = loaded.boxBorder
        self.presentation = state
        let loadedXiaomi = AppStorage.loadXiaomiSettings()
        let loadedVoice = AppStorage.loadVoiceSettings()
        self.xiaomiSettings = loadedXiaomi
        self.voiceSettings = loadedVoice
        self.xiaomi = XiaomiRemoteCoordinator(
            settings: loadedXiaomi,
            recoveryURL: AppStorage.xiaomiHIDRecoveryURL
        )
        self.voice = VoiceInputCoordinator(settings: loadedVoice)
        super.init()
        xiaomi.delegate = self
        voice.delegate = self
        xiaomi.onVoiceKey = { [weak self] pressed in
            self?.voice.handleVoiceKey(pressed: pressed)
        }
        voice.onMappingNeedsUpdate = { [weak self] in
            self?.applyVoiceMapping()
        }
        voice.onSettingsChanged = { [weak self] settings in
            guard let self else { return }
            self.voiceSettings = settings
            self.saveVoiceSettings()
            self.applyVoiceMapping()
        }
        effects.environment = self
        remote.environment = self
        countdown.environment = self
        updates.environment = self
        updates.onScheduleChange = { [weak self] in self?.scheduleMaintenance() }
        remote.reconnectDeadlineChanged = { [weak self] _ in self?.scheduleMaintenance() }
        updates.start(now: now)
        talkTimer.environment = self
        talkTimer.load(timers: settings.timers)
    }

    // MARK: NSApplicationDelegate

    func applicationDidFinishLaunching(_ notification: Notification) {
        menuBar = MenuBarController(target: self)
        refreshMenu()
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(showControlsNotification(_:)),
            name: NSNotification.Name(showPanelNotificationName),
            object: nil
        )
        do {
            hotkeys = try HotkeyManager(callback: { [weak self] id in
                self?.hotkeyAction(id)
            })
        } catch let error {
            setMessage(errorMessage(error))
        }
        overlays = OverlayWindowController()
        if let demo = initialDemo {
            presentation.effect = demo.effect
            presentation.preview(now, seconds: Double(demo.seconds))
            exitAfter = now + Double(demo.seconds)
            refreshMenu()
        } else {
            MainActor.assumeIsolated { mouseScroll.apply(settings.mouseScroll) }
            showControls()
            if settings.spotlightEnabled {
                remote.start()
            } else {
                remote.setEnabled(false)
            }
            if settings.xiaomiEnabled {
                applyVoiceMapping()
                xiaomi.start()
                voice.start()
            } else {
                voice.setFeatureEnabled(false)
                xiaomi.setFeatureEnabled(false)
            }
            requestRequiredPermissionsIfNeeded()
        }
        installSignalWakeups()
        installSystemObservers()
        tick()
        launchFinished = true
    }

    static func activationQueriesPermissions(panelVisible: Bool) -> Bool {
        panelVisible
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        let panelVisible = panel?.window.isVisible == true
        MenuDiagnostics.log("appDidBecomeActive panelVisible=\(panelVisible)")
        // The user may have just toggled a privacy switch and switched back.
        // A hidden panel (for example while using the status item menu) must
        // not run synchronous TCC permission queries on the main thread.
        refreshPanel(permissions: Self.activationQueriesPermissions(panelVisible: panelVisible))
        if panelVisible && launchFinished && initialDemo == nil && !closing {
            MainActor.assumeIsolated { mouseScroll.apply(settings.mouseScroll) }
        }
    }

    /// Reopen events (for example `open` on a running app) are the reliable
    /// fallback when the status item is unreachable. Reuse showControls only
    /// after launch, outside demo and termination, and never while the panel is
    /// already visible, so startup and activation cannot show or refocus twice.
    /// Always return false because the controller handles the event itself.
    static func handleReopen(
        isDemo: Bool,
        isExiting: Bool,
        hasFinishedLaunching: Bool,
        panelVisible: Bool,
        showControls: () -> Void
    ) -> Bool {
        if !isDemo && !isExiting && hasFinishedLaunching && !panelVisible {
            showControls()
        }
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let panelVisible = panel?.window.isVisible == true
        let isExiting = closing || (stopSignals?.received() ?? 0) != 0
        MenuDiagnostics.log("reopen hasVisibleWindows=\(flag) panelVisible=\(panelVisible)")
        return Self.handleReopen(
            isDemo: initialDemo != nil,
            isExiting: isExiting,
            hasFinishedLaunching: launchFinished,
            panelVisible: panelVisible,
            showControls: { [weak self] in self?.showControls() }
        )
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated { mouseScroll.stop() }
        xiaomi.stop()
        voice.stop()
        guard remote.shouldDelayTermination else { return .terminateNow }
        closing = true
        stopTimers()
        cursor.setHidden(false)
        remote.stop()
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        closing = true
        MainActor.assumeIsolated { mouseScroll.stop() }
        stopTimers()
        retireSignalWakeups()
        retireSystemObservers()
        cursor.setHidden(false)
        hotkeys = nil
        capture.stop()
        if let overlays {
            for overlay in overlays.overlays {
                overlay.retire()
            }
        }
        xiaomi.stop()
        voice.stop()
        countdown.retire()
        toast.retire()
        menuBar?.retire()
        instanceLock?.release()
    }

    // MARK: Clock

    var now: Double {
        let elapsed = start.duration(to: .now).components
        return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
    }

    // MARK: Frame

    private func stopTimers() {
        maintenanceTimer?.invalidate()
        maintenanceTimer = nil
        stopDisplayLoop()
    }

    private func installSignalWakeups() {
        guard signalSources.isEmpty else { return }
        for number in [SIGINT, SIGTERM, SIGHUP] {
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in
                guard let self, !self.closing else { return }
                NSApplication.shared.terminate(nil)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private func retireSignalWakeups() {
        for source in signalSources {
            source.cancel()
        }
        signalSources.removeAll()
    }

    private func installSystemObservers() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.screenParametersChanged()
        }
        clockObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemClockDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.tick()
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.systemDidWake()
        }
    }

    private func retireSystemObservers() {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        if let clockObserver {
            NotificationCenter.default.removeObserver(clockObserver)
            self.clockObserver = nil
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    private func screenParametersChanged() {
        guard !closing else { return }
        stopDisplayLoop()
        overlays?.refreshScreens(state: presentation)
        tick()
    }

    private func systemDidWake() {
        guard !closing else { return }
        stopDisplayLoop()
        overlays?.refreshScreens(state: presentation)
        tick()
    }

    private func checkTermination() -> Bool {
        guard !closing else { return false }
        let now = self.now
        if (stopSignals?.received() ?? 0) != 0 || (exitAfter.map { now >= $0 } ?? false) {
            NSApplication.shared.terminate(nil)
            return true
        }
        return false
    }

    /// Arm one maintenance wakeup at the earliest exact deadline. With no
    /// pending deadline the timer is left invalidated so an idle app sleeps.
    private func scheduleMaintenance() {
        maintenanceTimer?.invalidate()
        maintenanceTimer = nil
        guard !closing else { return }
        guard let delay = maintenanceDelay() else { return }
        let timer = Timer(timeInterval: max(delay, 0), repeats: false) { [weak self] _ in
            self?.maintenanceTimerFired()
        }
        timer.tolerance = min(FrameSchedule.maintenanceTolerance, max(delay * 0.05, 0))
        RunLoop.main.add(timer, forMode: .common)
        maintenanceTimer = timer
    }

    private func maintenanceDelay() -> TimeInterval? {
        let now = self.now
        let dateNow = Date()
        var deadlines: [Double?] = [exitAfter]
        deadlines.append(FrameSchedule.nextCountdownDeadline(countdown.currentState, now: now))
        deadlines.append(FrameSchedule.nextTalkTimerDeadline(
            now: now,
            elapsed: talkTimer.elapsed(now),
            timers: settings.timers
        ))
        if toast.isShowing {
            deadlines.append(FrameSchedule.monotonicDeadline(toast.expiresAt, dateNow: dateNow, now: now))
        }
        deadlines.append(updates.nextCheckDeadline)
        deadlines.append(FrameSchedule.monotonicDeadline(remote.nextReconnectAt, dateNow: dateNow, now: now))
        deadlines.append(presentation.nextVisibilityDeadline(after: now))
        return FrameSchedule.nextDelay(now: now, deadlines: deadlines)
    }

    private func maintenanceTimerFired() {
        maintenanceTimer = nil
        guard !closing else { return }
        let now = self.now
        runMaintenance(now: now, dateNow: Date())
    }

    /// Low-frequency work: termination, reconnect/update policy, panel and
    /// display-layout refreshes, timers, countdown, reminders and scheduling.
    private func runMaintenance(now: Double, dateNow: Date) {
        guard !closing else { return }
        if checkTermination() { return }
        remote.maybeReconnect()
        updates.maybeCheck(settings: settings)

        if let panel, panel.window.isVisible {
            // Countdown/timer deadlines wake this path once per second while
            // dynamic; otherwise panel updates are driven by events.
            refreshPanel(permissions: false)
        }

        if let error = capture.error {
            presentation.hide()
            capture.stop()
            capture.clearError()
            setMessage("放大镜已停止：\(error)")
        }

        talkTimer.update()
        countdown.update(now: now)
        toast.expireIfNeeded(now: dateNow)
        cursor.setHidden(presentation.remoteShowing() || presentation.blackout)
        hotkeys?.setEscape(presentation.lingers(now))
        updateDisplayLoop(now: now)
        scheduleMaintenance()
    }

    /// Event-driven full refresh: run both phases once so UI changes apply
    /// immediately, then reschedule the next maintenance wakeup.
    private func tick() {
        guard !closing else { return }
        if checkTermination() { return }
        let now = self.now
        let dateNow = Date()
        runMaintenance(now: now, dateNow: dateNow)
        runDisplay(now: now)
    }

    private func updateDisplayLoop(now: Double) {
        guard !closing else {
            stopDisplayLoop()
            return
        }
        if presentation.active(now) {
            startDisplayLoopIfNeeded()
        } else if displayLoopActive {
            stopDisplayLoop()
            runDisplay(now: now)
        }
    }

    private func startDisplayLoopIfNeeded() {
        guard !displayLoopActive else { return }
        let screen = pointerScreen()
        let screenID = screen.map(screenDisplayID)
        let refreshRate = Double(screen?.maximumFramesPerSecond ?? 60)
        if #available(macOS 14.0, *), let screen {
            let link = screen.displayLink(target: self, selector: #selector(displayFrame(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
            displayLinkScreenID = screenID
            displayLoopActive = true
            return
        }
        let interval = FrameSchedule.displayInterval(refreshRate: refreshRate)
        let timer = Timer(
            timeInterval: interval,
            target: self,
            selector: #selector(onDisplayTimer(_:)),
            userInfo: nil,
            repeats: true
        )
        RunLoop.main.add(timer, forMode: .common)
        displayTimer = timer
        displayLinkScreenID = screenID
        displayLoopActive = true
    }

    private func stopDisplayLoop() {
        displayTimer?.invalidate()
        displayTimer = nil
        stopDisplayLink()
        displayLoopActive = false
    }

    private func stopDisplayLink() {
        if #available(macOS 14.0, *), let link = displayLink as? CADisplayLink {
            link.invalidate()
        }
        displayLink = nil
        displayLinkScreenID = nil
    }

    @objc private func onDisplayTimer(_ timer: Timer) {
        displayFrameTick()
    }

    @objc private func displayFrame(_ link: AnyObject) {
        displayFrameTick()
    }

    private func displayFrameTick() {
        guard !closing else { return }
        // Follow the pointer to another display's refresh cadence.
        if let linked = displayLinkScreenID,
           let screen = pointerScreen(),
           screenDisplayID(screen) != linked {
            stopDisplayLoop()
            startDisplayLoopIfNeeded()
            return
        }
        if checkTermination() { return }
        let now = self.now
        if !presentation.active(now) {
            runDisplay(now: now)
            stopDisplayLoop()
            return
        }
        runDisplay(now: now)
    }

    /// High-rate display work only: overlays, capture status and cursor/escape
    /// presentation. No panel, reconnect, update or timer maintenance here.
    private func runDisplay(now: Double) {
        let active = presentation.active(now)
        let pointer = NSEvent.mouseLocation
        overlays?.render(
            pointer: pointer,
            state: presentation,
            now: now,
            capture: capture,
            captureAllowed: effects.captureAllowed
        )
        cursor.setHidden(presentation.remoteShowing() || presentation.blackout)
        hotkeys?.setEscape(presentation.lingers(now))
        if let error = capture.error {
            setMessage("放大镜已停止：\(error)")
        } else if active && presentation.effect == .magnify && !capture.hasFrame {
            setMessage(
                effects.captureAllowed
                    ? "正在启动屏幕采集…"
                    : "实时放大需要屏幕录制权限；聚光和激光仍可使用。"
            )
        }
    }

    private func pointerScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { overlayContains(screenRect($0.frame), mouse) }
            ?? NSScreen.screens.first
    }

    // MARK: Menu bar

    private func refreshMenu() {
        let (spotlightColor, status) = remoteStatusLine()
        menuBar?.refresh(
            status: status,
            spotlightColor: spotlightColor,
            xiaomiStatus: xiaomi.statusText,
            xiaomiColor: xiaomi.isConnected ? .systemGreen : .secondaryLabelColor,
            effect: presentation.effect,
            updateVersion: updates.availableUpdate?.version,
            spotlightConnected: remote.isConnected
        )
    }


    // MARK: Panel

    private func showControls() {
        if panel == nil {
            let created = ControlPanel(
                settings: settings,
                xiaomi: xiaomiSettings,
                voice: voiceSettings,
                xiaomiDelegate: self,
                voiceDelegate: self
            )
            created.delegate = self
            created.onMouseScrollChanged = { [weak self] settings in
                guard let self, self.initialDemo == nil, !self.closing else { return }
                self.settings.mouseScroll = settings
                MainActor.assumeIsolated { self.mouseScroll.apply(settings) }
                self.saveSettings()
            }
            created.setXiaomiModel(xiaomiModel)
            panel = created
        }
        panel?.show()
        MenuDiagnostics.log("showControls")
        refreshPanel(permissions: true)
    }

    private func refreshPanel(permissions: Bool) {
        guard let panel else { return }
        let (color, text) = remoteStatusLine()
        panel.setStatus(
            color: color,
            text: text,
            shortText: RemoteStatusPresenter.shortLine(
                status: remote.status,
                battery: remote.battery,
                stoppingRemote: remote.isStopping,
                autoReconnect: remote.autoReconnect,
                enabled: remote.isEnabled
            )
        )
        panel.setEffect(presentation.effect)
        panel.setMessage(message)
        let elapsed = talkTimer.elapsed(now)
        panel.setElapsed(seconds: elapsed, running: elapsed != nil)
        panel.setUpdateStatus(updates.statusLine())
        panel.setPointerReadback(pointerReadbackText(), actual: remote.pointerSpeedActual, original: remote.pointerSpeedOriginal)
        panel.setCountdown(countdown.currentState, now: now)
        panel.setXiaomiStatus(xiaomi.statusText)
        panel.setXiaomiHeaderStatus(
            color: xiaomi.isConnected ? .systemGreen : .secondaryLabelColor,
            text: xiaomi.statusText,
            shortText: xiaomi.shortStatusText
        )
        panel.setVoiceStatus(voice.statusText)
        let selectedVoiceUID = voiceSettings.driverMode == .bundled
            ? nil
            : (voiceSettings.deviceUID.isEmpty ? nil : voiceSettings.deviceUID)
        panel.setVoiceDevices(voice.audioDevices, selectedUID: selectedVoiceUID)
        panel.setVoiceInputSources(
            voice.inputSources,
            selectedID: voiceSettings.targetInputSourceID.isEmpty ? nil : voiceSettings.targetInputSourceID
        )
        updateVoiceDriverUI()
        if permissions {
            let started = ProcessInfo.processInfo.systemUptime
            panel.setPermissions((0..<panelPermissions.count).map { permissionGranted(slot: $0) })
            xiaomi.refreshPermissionState()
            MenuDiagnostics.log(String(format: "permissionRefresh ms=%.1f", (ProcessInfo.processInfo.systemUptime - started) * 1000))
        }
    }

    private func requestRequiredPermissionsIfNeeded() {
        guard settings.xiaomiEnabled else { return }
        let needsInputMonitoring = xiaomiSettings.enabled || voiceSettings.enabled
        if needsInputMonitoring && !inputMonitoringGranted() {
            let granted = requestInputMonitoring()
            logStandardError("PERMISSION request inputMonitoring granted=\(granted)")
        }
        let needsAccessibility = xiaomiSettings.enabled ||
            (voiceSettings.enabled && (voiceSettings.voiceKeyMode.requiresAccessibility || voiceSettings.requiresFunctionTap))
        if needsAccessibility && !KeyboardInjector.hasAccessibilityPermission() {
            let granted = KeyboardInjector.requestAccessibilityPermission()
            logStandardError("PERMISSION request accessibility granted=\(granted)")
        }
    }

    private func updateVoiceDriverUI() {
        guard let panel, !audioDriverBusy else { return }
        let devices = voice.audioDevices
        switch voiceSettings.driverMode {
        case .existing:
            let existing = VirtualAudioOutput.existingDevices(from: devices)
            if existing.isEmpty {
                panel.setVoiceDriverStatus(
                    "未找到现有虚拟音频设备；请安装 BlackHole 2ch 或 MiRemoteV 2ch。",
                    actionTitle: "安装说明…",
                    actionEnabled: true
                )
            } else {
                let selected = existing.first(where: { $0.uid == voiceSettings.deviceUID }) ?? existing[0]
                panel.setVoiceDriverStatus("现有驱动：\(selected.name)", actionTitle: nil, actionEnabled: false)
            }
        case .bundled:
            if let bundled = VirtualAudioOutput.bundledDevice(from: devices) {
                panel.setVoiceDriverStatus(
                    "橙现驱动已安装并加载：\(bundled.name)",
                    actionTitle: "卸载驱动…",
                    actionEnabled: true
                )
            } else if audioDriverInstaller.isInstalled {
                panel.setVoiceDriverStatus(
                    "橙现驱动已安装但尚未加载；请重启音频服务或 Mac。",
                    actionTitle: "卸载驱动…",
                    actionEnabled: true
                )
            } else {
                panel.setVoiceDriverStatus(
                    "橙现自带驱动未安装（全开源，内置在应用中）。",
                    actionTitle: "安装驱动…",
                    actionEnabled: true
                )
            }
        }
    }

    private func scheduleVoiceDeviceRefresh() {
        for delay in [0.4, 1.0, 2.0, 4.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.voice.refreshAudioDevices()
                self.refreshPanel(permissions: false)
            }
        }
    }

    private func installBundledAudioDriver() {
        guard !audioDriverBusy else { return }
        audioDriverBusy = true
        panel?.setVoiceDriverStatus("正在安装橙现驱动；请在系统提示中输入管理员密码（可能显示为 osascript）…", actionTitle: nil, actionEnabled: false)
        let installer = audioDriverInstaller
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result: Result<String, Error>
            do {
                result = .success(try installer.install())
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.audioDriverBusy = false
                switch result {
                case .success(let output):
                    let summary = output.replacingOccurrences(of: "\n", with: " · ")
                    self.setMessage(summary.isEmpty ? "橙现音频驱动已安装" : summary)
                    self.voice.refreshAudioDevices()
                    self.scheduleVoiceDeviceRefresh()
                case .failure(let error):
                    self.setMessage("安装橙现音频驱动失败：\(error)")
                }
                self.refreshPanel(permissions: false)
            }
        }
    }

    private func uninstallBundledAudioDriver() {
        guard !audioDriverBusy else { return }
        let alert = NSAlert()
        alert.messageText = "卸载橙现音频驱动？"
        alert.informativeText = "卸载后会移除 OrangeBeam 2ch 虚拟音频设备；正在使用它的语音工具需要改选其他输入。"
        alert.addButton(withTitle: "卸载")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        audioDriverBusy = true
        panel?.setVoiceDriverStatus("正在卸载橙现驱动；请在系统提示中输入管理员密码（可能显示为 osascript）…", actionTitle: nil, actionEnabled: false)
        let installer = audioDriverInstaller
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result: Result<String, Error>
            do {
                result = .success(try installer.uninstall())
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.audioDriverBusy = false
                switch result {
                case .success(let output):
                    let summary = output.replacingOccurrences(of: "\n", with: " · ")
                    self.setMessage(summary.isEmpty ? "橙现音频驱动已卸载" : summary)
                    self.voice.refreshAudioDevices()
                    self.scheduleVoiceDeviceRefresh()
                case .failure(let error):
                    self.setMessage("卸载橙现音频驱动失败：\(error)")
                }
                self.refreshPanel(permissions: false)
            }
        }
    }

    private func setMessage(_ text: String) {
        if message == text { return }
        message = text
        panel?.setMessage(text)
    }

    private func remoteStatusLine() -> (NSColor, String) {
        RemoteStatusPresenter.line(
            status: remote.status,
            battery: remote.battery,
            stoppingRemote: remote.isStopping,
            autoReconnect: remote.autoReconnect,
            enabled: remote.isEnabled
        )
    }

    private func pointerReadbackText() -> String {
        RemoteStatusPresenter.pointerReadback(
            status: remote.status,
            available: remote.pointerSpeedAvailable,
            note: remote.pointerSpeedNote,
            original: remote.pointerSpeedOriginal,
            actual: remote.pointerSpeedActual,
            enabled: remote.isEnabled
        )
    }

    private func permissionGranted(slot: Int) -> Bool {
        switch slot {
        case 0: return inputMonitoringGranted()
        case 1: return KeyboardInjector.hasAccessibilityPermission()
        case 3: return bluetoothGranted()
        default: return hasScreenCapturePermission()
        }
    }

    // MARK: Hot keys

    private func hotkeyAction(_ id: UInt32) {
        guard id == HotkeyManager.emergencyHideID || id == HotkeyManager.escapeID else { return }
        presentation.hide()
        if id == HotkeyManager.emergencyHideID {
            countdown.cancel()
        }
        tick()
        setMessage("效果已隐藏。")
    }

    // MARK: Dialogs

    /// Modal alert; returns the index of the chosen button.
    private func alert(_ title: String, _ detail: String, _ buttons: [String]) -> Int {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        for button in buttons {
            alert.addButton(withTitle: button)
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        // First button returns 1000 (alertFirstButtonReturn), then 1001, ...
        return max(alert.runModal().rawValue - 1000, 0)
    }

    private func openURL(_ text: String) {
        guard let url = URL(string: text) else { return }
        NSWorkspace.shared.open(url)
    }


    // MARK: Menu and panel actions

    @objc func selectEffect(_ sender: NSMenuItem) {
        let effect: Effect
        switch sender.tag {
        case 1: effect = .laser
        case 2: effect = .magnify
        case 3: effect = .box
        default: effect = .spotlight
        }
        guard effects.allowEffect(effect) else { return }
        effects.setEffect(effect)
        tick()
    }

    @objc func showControlsAction(_ sender: Any?) {
        showControls()
    }

    @objc private func showControlsNotification(_ notification: Notification) {
        showControls()
    }

    @objc func toggleTimerMenu(_ sender: Any?) {
        talkTimer.toggle()
    }

    @objc func toggleCountdownMenu(_ sender: Any?) {
        panelOpenCountdown()
    }

    @objc func checkUpdatesAction(_ sender: Any?) {
        updates.menuAction()
    }

    @objc func quitAction(_ sender: Any?) {
        NSApplication.shared.terminate(nil)
    }

    // MARK: ControlPanelDelegate

    func panelCycleChanged(slot: Int, enabled: Bool) {
        guard EFFECTS.indices.contains(slot) else { return }
        if enabled && EFFECTS[slot] == .magnify {
            // Prompt now; the effect stays selected but is skipped until allowed.
            effects.allowEffect(.magnify)
        }
        settings.cycle[slot] = enabled
        saveSettings()
    }

    func panelRadiusChanged(_ radius: Double) {
        let value = clampRadius(radius)
        presentation.radius = value
        settings.radius = value
        saveSettings()
        tick()
    }

    func panelShadeChanged(_ shade: Double) {
        let value = clampShade(shade)
        presentation.shade = value
        settings.shade = value
        saveSettings()
        tick()
    }

    func panelZoomChanged(_ zoom: Double) {
        let value = nearestZoom(zoom)
        presentation.zoom = value
        settings.zoom = value
        saveSettings()
        tick()
    }

    func panelLaserSizeChanged(_ size: Double) {
        let value = clampLaserSize(size)
        presentation.laserSize = value
        settings.laserSize = value
        saveSettings()
        tick()
    }

    func panelBoxBorderChanged(_ width: Double) {
        let value = clampBoxBorder(width)
        presentation.boxBorder = value
        settings.boxBorder = value
        saveSettings()
        tick()
    }

    func panelPreviewRequested() {
        effects.previewEffect(presentation.effect)
    }

    func panelEffectSelected(_ effect: Effect) {
        guard effects.allowEffect(effect) else { return }
        effects.setEffect(effect)
        tick()
    }

    func panelHideRequested() {
        presentation.hide()
        tick()
        setMessage("效果已隐藏。")
    }

    func panelHoldChanged(slot: Int, action: HoldAction) {
        if slot == 0 {
            settings.nextHold = action
        } else {
            settings.backHold = action
        }
        if action != .blackScreen && action != .none {
            _ = effects.ensurePostAccess()
        }
        saveSettings()
    }

    func panelReminderChanged(_ mode: ScreenReminder) {
        settings.screenReminder = mode
        saveSettings()
        if mode != .off {
            toast.show("⏱ 屏幕提醒示例：显示 5 秒")
            scheduleMaintenance()
        }
    }

    func panelToggleTimer() {
        talkTimer.toggle()
    }

    func panelOpenCountdown() {
        countdown.openOverlay()
    }

    func panelPointerSpeedChanged(_ preset: PointerSpeedPreset) {
        settings.pointerSpeedPreset = preset
        if case let .custom(percent) = preset {
            settings.pointerSpeedCustom = clampSpeedPercent(percent)
        }
        saveSettings()
        guard remote.hasSession else {
            setMessage("指针速度已保存；连接 Spotlight 后生效。")
            refreshPanel(permissions: false)
            return
        }
        if !remote.setPointerSpeed(preset: preset, customPercent: settings.pointerSpeedCustom) {
            setMessage("Spotlight 已断开，速度设置将在重新连接后生效。")
        }
    }

    func panelOpenPrivacy(slot: Int) {
        switch slot {
        case 0:
            requestInputMonitoring()
        case 1:
            _ = KeyboardInjector.requestAccessibilityPermission()
            if usesSystemAppProtectionOverride {
                openURL("x-apple.systempreferences:com.apple.preference.security")
                setMessage("请在「隐私与安全性 → 系统与 App 保护覆盖」中点 + 添加 \(orangeBeamAppName())，允许后回到本应用。")
                refreshPanel(permissions: true)
                return
            }
        case 3:
            requestBluetoothPermission()
        default:
            _ = requestScreenCapturePermission()
        }
        let index = min(max(slot, 0), panelPermissions.count - 1)
        let anchor = panelPermissions[index].anchor
        openURL("x-apple.systempreferences:com.apple.preference.security?\(anchor)")
        setMessage("授权后如状态未更新，请重新打开\(orangeBeamAppName())。")
        refreshPanel(permissions: true)
    }

    func panelCheckUpdates() {
        updates.menuAction()
    }

    func panelUpdateFrequencyChanged(_ mode: UpdateCheck) {
        settings.updateCheck = mode
        saveSettings()
        // Re-evaluate now, so switching to a shorter interval takes effect.
        updates.rescheduleNow()
        tick()
    }

    func panelSpotlightEnabledChanged(_ enabled: Bool) {
        settings.spotlightEnabled = enabled
        saveSettings()
        remote.setEnabled(enabled)
        setMessage(enabled ? "Spotlight 功能已启用，正在连接。" : "Spotlight 功能已停用。")
        refreshPanel(permissions: false)
        refreshMenu()
    }

    func panelXiaomiEnabledChanged(_ enabled: Bool) {
        settings.xiaomiEnabled = enabled
        saveSettings()
        if enabled {
            applyVoiceMapping()
            xiaomi.setFeatureEnabled(true)
            voice.setFeatureEnabled(true)
            requestRequiredPermissionsIfNeeded()
            setMessage("小米遥控器功能已启用，正在连接。")
        } else {
            voice.setFeatureEnabled(false)
            xiaomi.setFeatureEnabled(false)
            setMessage("小米遥控器功能已停用。")
        }
        refreshPanel(permissions: false)
        refreshMenu()
    }

    private func saveSettings() {
        do { try AppStorage.saveSettings(settings) }
        catch { setMessage("设置未能保存：\(errorMessage(error))") }
    }

    private func saveXiaomiSettings() {
        do { try AppStorage.saveXiaomiSettings(xiaomiSettings) }
        catch { setMessage("设置未能保存：\(errorMessage(error))") }
    }

    private func saveVoiceSettings() {
        do { try AppStorage.saveVoiceSettings(voiceSettings) }
        catch { setMessage("设置未能保存：\(errorMessage(error))") }
    }

    private func applyVoiceMapping() {
        xiaomi.updateVoiceMapping(
            voiceKeyMode: voiceSettings.voiceKeyMode,
            voiceEnabled: voiceSettings.enabled,
            functionTapEnabled: voiceSettings.requiresFunctionTap
        )
    }
}

/// AppKit-side effects for the effect coordinator.
extension AppController: EffectsEnvironment {
    var effectsCurrentEffect: Effect { presentation.effect }

    func effectsNextEffect(current: Effect, magnifyAllowed: Bool) -> Effect? {
        settings.nextEffect(current: current, magnifyAllowed: magnifyAllowed)
    }

    func effectsApply(_ change: EffectsPresentationChange) {
        switch change {
        case .clearBox:
            presentation.clearBox()
        case let .select(effect):
            presentation.effect = effect
        case let .flash(seconds):
            presentation.flash(now, seconds: seconds)
        case let .preview(seconds):
            presentation.preview(now, seconds: seconds)
        case .hide:
            presentation.hide()
        }
    }

    func effectsToggleBlackout() -> Bool {
        presentation.blackout.toggle()
        return presentation.blackout
    }

    func effectsSetMessage(_ text: String) { setMessage(text) }
    func effectsShowControls() { showControls() }

    func effectsPresentationChanged() {
        refreshPanel(permissions: false)
        refreshMenu()
    }

    func effectsTick() { tick() }
    func effectsToggleCountdown() { countdown.toggle() }
}

/// AppKit-side effects for the classroom clock coordinator.
extension AppController: CountdownEnvironment {
    var savedCountdownMinutes: UInt32 { settings.countdownMinutes }
    var savedCountdownSeconds: UInt32? { settings.countdownSeconds }

    func recordCountdownDuration(seconds: UInt32) {
        if seconds % 60 == 0 {
            let minutes = seconds / 60
            if settings.countdownMinutes != minutes || settings.countdownSeconds != nil {
                settings.countdownSeconds = nil
                settings.countdownMinutes = minutes
                saveSettings()
            }
        } else if settings.countdownSeconds != seconds {
            settings.countdownSeconds = seconds
            saveSettings()
        }
    }

    func setCountdownMessage(_ text: String) { setMessage(text) }
    func refreshCountdownPanel() { refreshPanel(permissions: false) }
    func advanceCountdownFrame() { tick() }
    func vibrateCountdown(_ reminder: String) -> Bool {
        remote.vibrate(reminder: reminder)
    }

    func setPageKeysDiverted(_ divert: Bool) -> Bool {
        remote.setPageKeysDiverted(divert)
    }
}

/// AppKit-side effects for the presentation timer.
extension AppController: TalkTimerEnvironment {
    var talkTimerNow: Double { now }
    var talkTimerRemoteConnected: Bool { remote.hasSession }
    var talkTimerReminderMode: ScreenReminder { settings.screenReminder }

    func panelTalkTimers() throws -> [UInt32?]? {
        try panel?.parsedTimerMinutes()
    }

    func saveTalkTimers(_ timers: [UInt32?]) {
        settings.timers = timers
        saveSettings()
    }

    func setTalkTimerMessage(_ text: String) { setMessage(text) }
    func showTalkTimerControls() { showControls() }
    func vibrateTalkTimer(_ reminder: String) -> Bool {
        remote.vibrate(reminder: reminder)
    }
    func showTalkTimerToast(_ text: String) { toast.show(text) }
    func refreshTalkTimerPanel() {
        refreshPanel(permissions: false)
        // Starting or stopping the timer changes the maintenance deadline.
        scheduleMaintenance()
    }
    func updateTalkTimerDisplay(seconds: UInt64?) {
        menuBar?.setTimerElapsed(seconds: seconds)
    }
}

/// AppKit-side effects for the update coordinator.
extension AppController: UpdateEnvironment {
    var updateClock: TimeInterval { now }
    var updateIsDemo: Bool { initialDemo != nil }
    var updateIsClosing: Bool { closing }
    var updateLastCheck: UInt64? { settings.lastUpdateCheck }

    func saveLastUpdateCheck(_ timestamp: UInt64) {
        settings.lastUpdateCheck = timestamp
        saveSettings()
    }

    func refreshUpdatePresentation() {
        refreshMenu()
        refreshPanel(permissions: false)
    }

    func setUpdateMessage(_ text: String) { setMessage(text) }
    func updateAlert(title: String, detail: String, buttons: [String]) -> Int {
        alert(title, detail, buttons)
    }
    func openUpdateURL(_ text: String) { openURL(text) }

    func quitForSelfUpdate() {
        logStandardError("UPDATE installed; quitting so the replacement helper can finish")
        NSApplication.shared.terminate(nil)
    }
}

/// AppKit-side effects for the remote session coordinator.
extension AppController: RemoteSessionEnvironment {
    var remoteIsClosing: Bool { closing }
    var remoteIsDemo: Bool { initialDemo != nil }
    var remotePointerSpeedPreset: PointerSpeedPreset { settings.effectivePointerSpeedPreset }

    func remoteSetMessage(_ text: String) { setMessage(text) }
    func remoteRefreshMenu() { refreshMenu() }
    func remoteRefreshPanel() { refreshPanel(permissions: false) }
    func remoteAdvanceFrame() { tick() }

    func remoteConnected(transport: String, warning: String?) {
        setMessage("按住顶键显示特效，双击顶键切换。" + (warning ?? ""))
        // A setup that began without a remote may take the keys over now.
        countdown.remoteConnected()
    }

    func remotePageKeysChanged(_ outcome: RemotePageKeysOutcome) {
        countdown.pageKeysChanged(outcome)
    }

    func remoteGesture(_ gesture: RemoteGesture) {
        logStandardError("REMOTE GESTURE \(gesture)")
        switch gesture {
        case .doubleClick:
            effects.cycleEffect()
        case .nextHold:
            let action = settings.nextHold
            if countdown.holdsAllowed(action) {
                effects.performHold(action)
            }
        case .backHold:
            let action = settings.backHold
            if countdown.holdsAllowed(action) {
                effects.performHold(action)
            }
        case .nextShort:
            countdown.adjust(1)
        case .backShort:
            countdown.adjust(-1)
        }
    }

    func remotePageTurn() {
        if presentation.hasBox() {
            presentation.clearBox()
            tick()
        }
    }

    func remoteVibrationFailed(_ reminder: String) {
        logStandardError("TIMER vibration failed for \(reminder)")
        // Always already showed it when the timer fired.
        if settings.screenReminder == .onVibrationFailure {
            toast.show(reminder)
            scheduleMaintenance()
        }
        setMessage("\(reminder)（振动失败）")
    }

    func remoteTopHeld(_ down: Bool) {
        let mouse = NSEvent.mouseLocation
        let pointer = Point(x: Double(mouse.x), y: Double(mouse.y))
        if down {
            presentation.setRemoteHeld(true)
            presentation.beginBox()
        } else {
            presentation.finishBox(pointer)
            presentation.setRemoteHeld(false)
        }
        tick()
        let visible = overlays?.overlays.filter { $0.shown }.count ?? 0
        logStandardError(
            "REMOTE TOP \(down ? "pressed" : "released") overlay_windows_visible=\(visible)"
        )
    }

    func remoteDidBeginDisconnect() {
        countdown.resetPageKeys()
        presentation.setRemoteHeld(false)
    }

    func remoteReplyToTermination() {
        NSApplication.shared.reply(toApplicationShouldTerminate: true)
    }
}

/// AppKit-side effects for the Xiaomi remote coordinator.
extension AppController: XiaomiRemoteCoordinatorDelegate {
    func xiaomiCoordinator(_ coordinator: XiaomiRemoteCoordinator, didChangeStatus status: String) {
        panel?.setXiaomiStatus(status)
        panel?.setXiaomiHeaderStatus(
            color: coordinator.isConnected ? .systemGreen : .secondaryLabelColor,
            text: status,
            shortText: coordinator.shortStatusText
        )
        refreshMenu()
    }

    func xiaomiCoordinator(_ coordinator: XiaomiRemoteCoordinator, didChangeConnection connected: Bool) {
        if connected {
            voice.handleHIDConnected()
        } else {
            voice.handleHIDDisconnect()
        }
        refreshPanel(permissions: false)
        refreshMenu()
    }
}

/// AppKit-side effects for the voice input coordinator.
extension AppController: VoiceInputCoordinatorDelegate {
    func voiceCoordinator(_ coordinator: VoiceInputCoordinator, didChangeStatus status: String) {
        panel?.setVoiceStatus(status)
    }

    func voiceCoordinator(
        _ coordinator: VoiceInputCoordinator,
        didChangeDevices devices: [AudioOutputDevice],
        selectedUID: String?
    ) {
        panel?.setVoiceDevices(devices, selectedUID: selectedUID)
        if voiceSettings.driverMode == .existing,
           let selectedUID, !selectedUID.isEmpty, voiceSettings.deviceUID != selectedUID {
            voiceSettings.deviceUID = selectedUID
            saveVoiceSettings()
            panel?.applyVoice(voiceSettings)
        }
        updateVoiceDriverUI()
    }

    func voiceCoordinator(
        _ coordinator: VoiceInputCoordinator,
        didChangeInputSources sources: [VoiceInputSource],
        selectedID: String?
    ) {
        panel?.setVoiceInputSources(sources, selectedID: selectedID)
    }

    func voiceCoordinator(_ coordinator: VoiceInputCoordinator, didChangeBLE state: XiaomiBLEState) {
        // 状态已包含在 status 文本中。
    }

    func voiceCoordinator(_ coordinator: VoiceInputCoordinator, didIdentifyModel model: String?) {
        xiaomiModel = model
        panel?.setXiaomiModel(model)
    }
}

/// Panel callbacks for the Xiaomi remote settings tab.
extension AppController: XiaomiPanelDelegate {
    func xiaomiPanelEnabledChanged(_ enabled: Bool) {
        xiaomiSettings.enabled = enabled
        saveXiaomiSettings()
        xiaomi.update(settings: xiaomiSettings)
        if enabled {
            requestRequiredPermissionsIfNeeded()
        }
        refreshPanel(permissions: false)
    }

    func xiaomiPanelProfileChanged(_ profile: XiaomiRemoteProfile) {
        xiaomiSettings.profile = profile.normalized()
        saveXiaomiSettings()
        xiaomi.update(settings: xiaomiSettings)
    }

    func xiaomiPanelResetDefaults() {
        xiaomiSettings.profile = .defaultProfile
        saveXiaomiSettings()
        xiaomi.update(settings: xiaomiSettings)
        panel?.applyXiaomi(xiaomiSettings)
    }

    func xiaomiPanelOpenVoiceSettings() {
        panel?.selectVoiceSettings()
    }
}

/// Panel callbacks for the voice input settings tab.
extension AppController: VoicePanelDelegate {
    func voicePanelSettingsChanged(_ settings: VoiceInputSettings) {
        voiceSettings = settings
        saveVoiceSettings()
        voice.update(settings: settings)
        panel?.setVoiceKeyDisplayName(settings.voiceKeyDisplayName)
        requestRequiredPermissionsIfNeeded()
        updateVoiceDriverUI()
    }

    func voicePanelRefreshDevices() {
        voice.refreshAudioDevices()
        updateVoiceDriverUI()
        refreshPanel(permissions: false)
    }

    func voicePanelRefreshInputSources() {
        voice.refreshInputSources()
    }

    func voicePanelTestTone() {
        voice.playTestTone()
    }

    func voicePanelDriverAction() {
        guard !audioDriverBusy else { return }
        switch voiceSettings.driverMode {
        case .existing:
            if VirtualAudioOutput.existingDevices(from: voice.audioDevices).isEmpty,
               let url = URL(string: "https://github.com/ExistentialAudio/BlackHole") {
                NSWorkspace.shared.open(url)
            }
        case .bundled:
            if audioDriverInstaller.isInstalled {
                uninstallBundledAudioDriver()
            } else {
                installBundledAudioDriver()
            }
        }
    }
}
