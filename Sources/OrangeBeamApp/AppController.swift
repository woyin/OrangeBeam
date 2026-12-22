import AppKit
import Carbon
import CoreGraphics
import Foundation
import OrangeBeamCore
import QuartzCore

/// Localized product name: 橙现 for Chinese, Orange Beam otherwise (Finder
/// uses the bundle's InfoPlist.strings for the menu bar title).
func orangeBeamAppName() -> String {
    let chinese = Locale.preferredLanguages.first?.hasPrefix("zh") ?? false
    return chinese ? "橙现" : "Orange Beam"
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
    private var presentation: Presentation
    private let capture = ScreenCapture()
    private var overlays: OverlayWindowController?
    private let countdown = CountdownCoordinator()
    private let effects = EffectsCoordinator(captureAllowed: hasScreenCapturePermission())
    private let remote = RemoteSessionCoordinator(unrestored: AppStorage.loadUnrestored())
    private var hotkeys: HotkeyManager?
    private let cursor = CursorHider()
    private var panel: ControlPanel?
    private var message = ""
    private var menuBar: MenuBarController?
    private let talkTimer = TalkTimerCoordinator()
    private var frameTimer: Timer?
    private var fastTimer = false
    /// CADisplayLink needs macOS 14, so the stored reference stays untyped.
    private var displayLink: AnyObject?
    private var displayLinkScreenID: UInt32?
    private var screenCheckAt: Date = .distantPast
    private var panelRefreshAt: Date = .distantPast
    private var permissionRefreshAt: Date = .distantPast
    private let toast = ToastPresenter()
    private let updates = UpdateCoordinator()
    private var exitAfter: Double?
    private var closing = false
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
        self.presentation = state
        super.init()
        effects.environment = self
        remote.environment = self
        countdown.environment = self
        updates.environment = self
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
            showControls()
            remote.start()
        }
        installTimer(fast: false)
        tick()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard remote.shouldDelayTermination else { return .terminateNow }
        closing = true
        frameTimer?.invalidate()
        stopDisplayLink()
        cursor.setHidden(false)
        remote.stop()
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        closing = true
        frameTimer?.invalidate()
        frameTimer = nil
        stopDisplayLink()
        cursor.setHidden(false)
        hotkeys = nil
        capture.stop()
        if let overlays {
            for overlay in overlays.overlays {
                overlay.retire()
            }
        }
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

    private func installTimer(fast: Bool) {
        frameTimer?.invalidate()
        frameTimer = nil
        stopDisplayLink()
        if fast && startDisplayLink() {
            fastTimer = true
            return
        }
        let interval: TimeInterval = fast ? 1.0 / 60.0 : 0.25
        let timer = Timer(
            timeInterval: interval,
            target: self,
            selector: #selector(onFrameTimer(_:)),
            userInfo: nil,
            repeats: true
        )
        RunLoop.main.add(timer, forMode: .common)
        frameTimer = timer
        fastTimer = fast
    }

    @objc private func onFrameTimer(_ timer: Timer) {
        tick()
    }

    @objc private func displayFrame(_ link: AnyObject) {
        // Follow the pointer to another display's refresh cadence.
        if let linked = displayLinkScreenID,
           let screen = pointerScreen(),
           screenDisplayID(screen) != linked {
            installTimer(fast: true)
            return
        }
        tick()
    }

    private func startDisplayLink() -> Bool {
        guard #available(macOS 14.0, *) else { return false }
        guard let screen = pointerScreen() else { return false }
        let link = screen.displayLink(target: self, selector: #selector(displayFrame(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
        displayLinkScreenID = screenDisplayID(screen)
        return true
    }

    private func stopDisplayLink() {
        if #available(macOS 14.0, *), let link = displayLink as? CADisplayLink {
            link.invalidate()
        }
        displayLink = nil
        displayLinkScreenID = nil
    }

    private func pointerScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { overlayContains(screenRect($0.frame), mouse) }
            ?? NSScreen.screens.first
    }

    /// One frame: signals, reconnect, panel, capture, timers, countdown,
    /// overlays and the hot-key Escape registration.

    private func tick() {
        guard !closing else { return }
        let now = self.now
        if (stopSignals?.received() ?? 0) != 0 || (exitAfter.map { now >= $0 } ?? false) {
            NSApplication.shared.terminate(nil)
            return
        }
        remote.maybeReconnect()
        updates.maybeCheck(settings: settings)

        if let panel, panel.window.isVisible, Date() >= panelRefreshAt {
            panelRefreshAt = Date().addingTimeInterval(1.0)
            // Privacy queries block the main thread on tccd; only refresh them
            // when no effect is on screen and at most every ten seconds.
            let effectOnScreen = presentation.active(now) || presentation.blackout
            let permissions = !effectOnScreen && Date() >= permissionRefreshAt
            if permissions {
                permissionRefreshAt = Date().addingTimeInterval(10.0)
            }
            refreshPanel(permissions: permissions)
        }

        if Date().timeIntervalSince(screenCheckAt) >= 1.0 {
            screenCheckAt = Date()
            overlays?.refreshScreens(state: presentation)
        }

        if let error = capture.error {
            presentation.hide()
            capture.stop()
            setMessage("放大镜已停止：\(error)")
        }

        talkTimer.update()
        countdown.update(now: now)
        toast.expireIfNeeded()

        let active = presentation.active(now)
        // The effect stands in for the pointer only while the remote drives it
        // (or the screen is black); mouse previews keep the pointer visible.
        cursor.setHidden(presentation.remoteShowing() || presentation.blackout)
        if active != fastTimer {
            installTimer(fast: active)
        }
        let pointer = NSEvent.mouseLocation
        overlays?.render(
            pointer: pointer,
            state: presentation,
            now: now,
            capture: capture,
            captureAllowed: effects.captureAllowed
        )
        if let error = capture.error {
            setMessage("放大镜已停止：\(error)")
        } else if active && presentation.effect == .magnify && !capture.hasFrame {
            setMessage(
                effects.captureAllowed
                    ? "正在启动屏幕采集…"
                    : "实时放大需要屏幕录制权限；聚光和激光仍可使用。"
            )
        }
        // Escape clears what stays on screen without the remote held; while the
        // top button is down, releasing it already ends the effect.
        hotkeys?.setEscape(presentation.lingers(now))
    }

    // MARK: Menu bar

    private func refreshMenu() {
        let (_, status) = remoteStatusLine()
        menuBar?.refresh(
            status: status,
            effect: presentation.effect,
            updateVersion: updates.availableUpdate?.version
        )
    }


    // MARK: Panel

    private func showControls() {
        if panel == nil {
            let created = ControlPanel(settings: settings)
            created.delegate = self
            panel = created
        }
        refreshPanel(permissions: true)
        panel?.show()
    }

    private func refreshPanel(permissions: Bool) {
        guard let panel else { return }
        let (color, text) = remoteStatusLine()
        panel.setStatus(color: color, text: text)
        panel.setConnectButton(connected: remote.hasSession)
        panel.setEffect(presentation.effect)
        panel.setMessage(message)
        let elapsed = talkTimer.elapsed(now)
        panel.setElapsed(seconds: elapsed, running: elapsed != nil)
        panel.setUpdateStatus(updates.statusLine())
        panel.setPointerReadback(pointerReadbackText(), actual: remote.pointerSpeedActual, original: remote.pointerSpeedOriginal)
        panel.setCountdown(countdown.currentState, now: now)
        if permissions {
            panel.setPermissions((0..<panelPermissions.count).map { permissionGranted(slot: $0) })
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
            autoReconnect: remote.autoReconnect
        )
    }

    private func pointerReadbackText() -> String {
        RemoteStatusPresenter.pointerReadback(
            status: remote.status,
            available: remote.pointerSpeedAvailable,
            note: remote.pointerSpeedNote,
            original: remote.pointerSpeedOriginal,
            actual: remote.pointerSpeedActual
        )
    }

    private func permissionGranted(slot: Int) -> Bool {
        switch slot {
        case 0: return inputMonitoringGranted()
        case 1: return CGPreflightPostEventAccess()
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

    func panelConnectToggled() {
        guard !closing else { return }
        remote.toggleConnection()
    }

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
            setMessage("指针速度已保存；连接遥控器后生效。")
            refreshPanel(permissions: false)
            return
        }
        if !remote.setPointerSpeed(preset: preset, customPercent: settings.pointerSpeedCustom) {
            setMessage("遥控器已断开，速度设置将在重新连接后生效。")
        }
    }

    func panelOpenPrivacy(slot: Int) {
        switch slot {
        case 0:
            requestInputMonitoring()
        case 1:
            _ = CGRequestPostEventAccess()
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
        // Re-evaluate soon, so switching to a shorter interval takes effect.
        updates.rescheduleNow()
    }

    private func saveSettings() {
        do { try AppStorage.saveSettings(settings) }
        catch { setMessage("设置未能保存：\(errorMessage(error))") }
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
    func refreshTalkTimerPanel() { refreshPanel(permissions: false) }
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
