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
/// How long a double-click switch shows the newly selected effect.
private let switchFlashSeconds: Double = 1.2

/// Connection state shown in the menu and panel status line.
private enum RemoteStatus {
    case connecting
    case connected(String)
    case reconnecting
    case waiting
}

/// How far the takeover of the short page keys has got; decides the setup hint.
private enum PageKeysState {
    case native
    case requesting
    case diverted
    case refused
}

/// Native AppKit shell. Every window, menu and drawing call stays on the main
/// thread; device I/O lives in RemoteWorker.
final class AppController: NSObject, NSApplicationDelegate, ControlPanelDelegate {
    /// NSApplication keeps its delegate weakly, so the process keeps one here.
    private static var current: AppController?

    // MARK: Stored state

    private let start = Date()
    private let initialDemo: (effect: Effect, seconds: UInt64)?
    private var settings: Settings
    private var presentation: Presentation
    private let capture = ScreenCapture()
    private var overlays: OverlayWindowController?
    private let countdownOverlay = CountdownOverlay()
    private var countdown = Countdown()
    private var pageKeys: PageKeysState = .native
    private var unrestored: Unrestored = []
    private var remote: RemoteWorker?
    private var remoteEpoch: UInt64 = 0
    /// False after a manual disconnect, so the retry timer leaves it alone.
    private var autoReconnect = true
    private var remoteStatus: RemoteStatus = .connecting
    private var battery: (level: UInt8, status: UInt8)?
    private var pointerSpeedAvailable: Bool?
    private var pointerSpeedOriginal: UInt16?
    private var pointerSpeedActual: UInt16?
    private var pointerSpeedNote: String?
    private var hotkeys: HotkeyManager?
    private let cursor = CursorHider()
    private var captureAllowed: Bool
    private var panel: ControlPanel?
    private var message = ""
    private var statusItem: NSStatusItem?
    private var statusMenuItem: NSMenuItem?
    private var effectMenuItem: NSMenuItem?
    private var effectItems: [NSMenuItem] = []
    private var timerItem: NSMenuItem?
    private var updateItem: NSMenuItem?
    private var talkTimer = PresentationTimer()
    private var timerClock: UInt64?
    private var frameTimer: Timer?
    private var fastTimer = false
    /// CADisplayLink needs macOS 14, so the stored reference stays untyped.
    private var displayLink: AnyObject?
    private var displayLinkScreenID: UInt32?
    private var screenCheckAt: Date = .distantPast
    private var panelRefreshAt: Date = .distantPast
    private var permissionRefreshAt: Date = .distantPast
    private var toast: (panel: OverlayPanel, label: NSTextField)?
    private var toastUntil: Date = .distantPast
    private var retryAt: Date = .distantPast
    private var updateChecker = UpdateChecker()
    private var availableUpdate: UpdateChecker.AvailableUpdate?
    private var updateFailure: String?
    private var updateDueAt = Date().addingTimeInterval(30)
    private var updateInFlight = false
    private var exitAfter: Date?
    private var closing = false
    private var stopSignals: StopSignals?
    private var instanceLock: InstanceLock?

    // MARK: Entry point

    /// Starts the native app; demo mode is remote-free, exempt from the
    /// single-instance lock and quits after its own duration.
    static func run(demo: (effect: Effect, seconds: UInt64)?) throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        migrateSupportDir()
        var lock: InstanceLock?
        if demo == nil {
            guard let dir = supportDir("Orange Beam") else {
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
        let loaded = AppController.loadSettings()
        self.settings = loaded
        var state = Presentation()
        state.radius = loaded.radius
        state.shade = loaded.shade
        state.zoom = loaded.zoom
        self.presentation = state
        self.captureAllowed = hasScreenCapturePermission()
        self.unrestored = AppController.loadUnrestored()
        super.init()
    }

    // MARK: NSApplicationDelegate

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMenu()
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
        countdownOverlay.onStart = { [weak self] in self?.startCountdown(seconds: $0) }
        countdownOverlay.onCancel = { [weak self] in self?.cancelCountdown() }
        if let demo = initialDemo {
            presentation.effect = demo.effect
            presentation.preview(now, seconds: Double(demo.seconds))
            exitAfter = start.addingTimeInterval(Double(demo.seconds))
            refreshMenu()
        } else {
            showControls()
            startRemote()
        }
        installTimer(fast: false)
        tick()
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
        countdownOverlay.retire()
        _ = stopRemote()
        toast?.panel.orderOut(nil)
        instanceLock?.release()
    }

    // MARK: Clock

    private var now: Double {
        Date().timeIntervalSince(start)
    }

    private func scheduleReconnect(_ delay: Double) {
        retryAt = Date().addingTimeInterval(delay)
    }

    /// Connect at launch and after a disconnect, sleep or failed start.
    /// Pairing itself is left to macOS; quitting the app releases the remote.
    private func maybeReconnect() {
        guard autoReconnect, !closing, initialDemo == nil, remote == nil, Date() >= retryAt else {
            return
        }
        startRemote()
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
        let now = self.now
        if (stopSignals?.received() ?? 0) != 0 || (exitAfter.map { Date() >= $0 } ?? false) {
            NSApplication.shared.terminate(nil)
            return
        }
        maybeReconnect()
        maybeCheckForUpdates()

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

        checkTimers()
        updateTimerUI()
        updateCountdown(now: now)
        if let toast, toast.panel.isVisible, Date() >= toastUntil {
            toast.panel.orderOut(nil)
        }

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
            captureAllowed: captureAllowed
        )
        if let error = capture.error {
            setMessage("放大镜已停止：\(error)")
        } else if active && presentation.effect == .magnify && !capture.hasFrame {
            setMessage(
                captureAllowed
                    ? "正在启动屏幕采集…"
                    : "实时放大需要屏幕录制权限；聚光和激光仍可使用。"
            )
        }
        // Escape clears what stays on screen without the remote held; while the
        // top button is down, releasing it already ends the effect.
        hotkeys?.setEscape(presentation.lingers(now))
    }

    // MARK: Menu bar

    private func setupMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        statusMenuItem = statusLine

        let effects = NSMenu()
        effects.autoenablesItems = false
        for (index, effect) in EFFECTS.enumerated() {
            let item = menuItem(
                effectName(effect),
                action: #selector(selectEffect(_:)),
                key: "",
                in: effects
            )
            item.tag = index
            effectItems.append(item)
        }
        let effectParent = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        effectParent.submenu = effects
        menu.addItem(effectParent)
        effectMenuItem = effectParent

        menu.addItem(NSMenuItem.separator())
        timerItem = menuItem("开始计时", action: #selector(toggleTimerMenu(_:)), key: "", in: menu)
        _ = menuItem(
            "课堂倒计时…",
            action: #selector(toggleCountdownMenu(_:)),
            key: "",
            in: menu
        )
        menu.addItem(NSMenuItem.separator())
        _ = menuItem(
            "控制面板…",
            action: #selector(showControlsAction(_:)),
            key: ",",
            in: menu
        )
        updateItem = menuItem(
            "检查更新…",
            action: #selector(checkUpdatesAction(_:)),
            key: "",
            in: menu
        )
        menu.addItem(NSMenuItem.separator())
        _ = menuItem(
            "退出\(orangeBeamAppName())",
            action: #selector(quitAction(_:)),
            key: "q",
            in: menu
        )
        refreshMenu()

        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = status.button {
            button.image = AppController.statusGlyph()
            button.imagePosition = .imageLeft
            button.title = ""
            button.toolTip = orangeBeamAppName()
        }
        status.menu = menu
        statusItem = status
    }

    private func menuItem(
        _ title: String,
        action: Selector,
        key: String,
        in menu: NSMenu
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        menu.addItem(item)
        return item
    }

    /// Menu bar glyph: the app icon's lamp, light cone and pool as a template
    /// image, so macOS tints it for light, dark and highlighted menu bars.
    private static func statusGlyph() -> NSImage? {
        let image = NSImage(size: NSSize(width: 18.0, height: 18.0), flipped: false) { _ in
            let ink = { (alpha: CGFloat) -> NSColor in
                NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: alpha)
            }
            ink(1.0).setFill()
            NSBezierPath(rect: NSRect(x: 8.4, y: 16.2, width: 1.2, height: 1.6)).fill()
            NSBezierPath(
                roundedRect: NSRect(x: 5.5, y: 13.4, width: 7.0, height: 3.0),
                xRadius: 1.3,
                yRadius: 1.3
            ).fill()
            let cone = NSBezierPath()
            cone.move(to: NSPoint(x: 7.0, y: 13.4))
            cone.line(to: NSPoint(x: 11.0, y: 13.4))
            cone.line(to: NSPoint(x: 15.2, y: 4.4))
            cone.line(to: NSPoint(x: 2.8, y: 4.4))
            cone.close()
            ink(0.45).setFill()
            cone.fill()
            ink(1.0).setFill()
            NSBezierPath(ovalIn: NSRect(x: 2.0, y: 1.6, width: 14.0, height: 4.6)).fill()
            return true
        }
        image.isTemplate = true
        return image
    }

    private func refreshMenu() {
        let (_, status) = remoteStatusLine()
        statusMenuItem?.title = "● \(status)"
        effectMenuItem?.title = "特效：\(effectName(presentation.effect))"
        if let update = availableUpdate {
            updateItem?.title = "有新版本 \(update.version)…"
        } else {
            updateItem?.title = "检查更新…"
        }
        let selected = EFFECTS.firstIndex(of: presentation.effect) ?? 0
        for (index, item) in effectItems.enumerated() {
            let state: NSControl.StateValue = index == selected ? .on : .off
            if item.state != state {
                item.state = state
            }
        }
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
        panel.setConnectButton(connected: remote != nil)
        panel.setEffect(presentation.effect)
        panel.setMessage(message)
        let elapsed = talkTimer.elapsed(now)
        panel.setElapsed(seconds: elapsed, running: elapsed != nil)
        panel.setUpdateStatus(updateStatusLine())
        panel.setPointerReadback(pointerReadbackText())

        var countdownActive = true
        var minutes = settings.countdownMinutes
        var remaining: UInt32?
        switch countdown {
        case .idle:
            countdownActive = false
        case let .setup(setupMinutes, _):
            minutes = setupMinutes
        case .running:
            remaining = countdown.remaining(now)
        case .finished:
            remaining = 0
        }
        panel.setCountdown(active: countdownActive, minutes: minutes, remaining: remaining)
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
        switch remoteStatus {
        case let .connected(transport):
            let suffix: String
            if let battery {
                suffix = (1...3).contains(battery.status)
                    ? " · 电量 \(battery.level)%（充电中）"
                    : " · 电量 \(battery.level)%"
            } else {
                suffix = ""
            }
            return (.systemGreen, "\(transport)已连接\(suffix)")
        case .connecting:
            return (.systemOrange, "正在连接遥控器…")
        case .reconnecting:
            return (.systemOrange, "遥控器连接中断，正在自动重连…")
        case .waiting:
            return (.systemOrange, "未找到遥控器，自动重试中")
        }
    }

    private func speedText(_ raw: UInt16) -> String {
        String(format: "%.2fx (%@)", rawToScale(raw), hex4(raw))
    }

    /// Readback line under the speed controls: what the hardware confirmed and
    /// what it will be restored to.
    private func pointerReadbackText() -> String {
        if case .connected = remoteStatus {} else {
            return "连接遥控器后生效"
        }
        if pointerSpeedAvailable == false {
            return "不可用：\(pointerSpeedNote ?? "设备未提供指针速度调节")"
        }
        guard let original = pointerSpeedOriginal, let actual = pointerSpeedActual else {
            return "正在读取硬件速度…"
        }
        let originalText = speedText(original)
        if actual == original {
            return "硬件原值：\(originalText)"
        }
        return "硬件读回：\(speedText(actual)) · 退出恢复 \(originalText)"
    }

    private func permissionGranted(slot: Int) -> Bool {
        switch slot {
        case 0: return inputMonitoringGranted()
        case 1: return CGPreflightPostEventAccess()
        default: return hasScreenCapturePermission()
        }
    }

    // MARK: Remote

    private func startRemote() {
        guard remote == nil, !closing else { return }
        remoteEpoch &+= 1
        let epoch = remoteEpoch
        do {
            let worker = try RemoteWorker.start(
                unrestored: unrestored,
                pointerSpeed: settings.effectivePointerSpeedPreset
            ) { [weak self] event in
                // Every delivery checks its epoch, so a late event from an old
                // session cannot touch the new one.
                DispatchQueue.main.async {
                    guard let self, self.remoteEpoch == epoch else { return }
                    self.handleRemote(event)
                }
            }
            remote = worker
            setRemoteStatus(.connecting)
        } catch let error {
            scheduleReconnect(3.0)
            if case .reconnecting = remoteStatus {} else {
                setRemoteStatus(.waiting)
            }
            setMessage(errorMessage(error))
        }
    }

    /// Joins the worker and keeps any controls it could not restore, so the next
    /// session can recognise and adopt its own leftover diversion.
    @discardableResult
    private func stopRemote() -> RemoteOutcome? {
        remoteEpoch &+= 1
        presentation.setRemoteHeld(false)
        guard let worker = remote else { return nil }
        remote = nil
        let outcome = worker.stop()
        if !outcome.unrestored.isEmpty {
            let list = outcome.unrestored
                .map { "\(hex4($0.cid))=\(hex4($0.reporting.flags))/\(hex4($0.reporting.mappedTo))" }
                .joined(separator: " ")
            logStandardError("REMOTE UNRESTORED \(list)")
        }
        saveUnrestored(outcome.unrestored)
        unrestored = outcome.unrestored
        if let error = outcome.error {
            logStandardError("REMOTE STOP ERROR: \(error)")
        }
        pageKeys = .native
        refreshPanel(permissions: false)
        refreshMenu()
        return outcome
    }

    private func setRemoteStatus(_ status: RemoteStatus) {
        remoteStatus = status
        if case .connected = status {} else {
            battery = nil
            pointerSpeedAvailable = nil
            pointerSpeedOriginal = nil
            pointerSpeedActual = nil
            pointerSpeedNote = nil
        }
        refreshMenu()
        refreshPanel(permissions: false)
    }

    private func handleRemote(_ event: RemoteEvent) {
        guard !closing else { return }
        switch event {
        case let .connected(transport, warning, record):
            // The worker sends the complete record, including leftovers it
            // could not resolve. Keep it in memory too: the page-key takeover
            // appends to this list.
            saveUnrestored(record)
            unrestored = record
            pointerSpeedAvailable = nil
            pointerSpeedOriginal = nil
            pointerSpeedActual = nil
            pointerSpeedNote = nil
            setRemoteStatus(.connected(transport))
            setMessage(
                "按住顶键显示特效，双击顶键切换。" + (warning ?? "")
            )
            // A setup that began without a remote may take the keys over now.
            if pageKeys == .refused && countdown.wantsPageKeys() {
                pageKeys = .native
            }

        case let .pageKeys(outcome, pageRecord):
            // Replace only the short page-key entries, so a forced quit during
            // setup is recoverable and no other control's original is dropped.
            mergeRecord(record: &unrestored, cids: SHORT_PAGE_KEYS, entries: pageRecord)
            saveUnrestored(unrestored)
            switch outcome {
            case .diverted: pageKeys = .diverted
            case .refused: pageKeys = .refused
            case .released: pageKeys = .native
            }
            tick()

        case let .gesture(gesture):
            logStandardError("REMOTE GESTURE \(gesture)")
            switch gesture {
            case .doubleClick:
                cycleEffect()
            case .nextHold:
                let action = settings.nextHold
                if holdAllowed(action) {
                    performHold(action)
                }
            case .backHold:
                let action = settings.backHold
                if holdAllowed(action) {
                    performHold(action)
                }
            case .nextShort:
                adjustCountdown(1)
            case .backShort:
                adjustCountdown(-1)
            }

        case let .message(text):
            setMessage(text)

        case let .battery(level, status):
            battery = (level, status)
            refreshPanel(permissions: false)
            refreshMenu()

        case .pageTurn:
            if presentation.hasBox() {
                presentation.clearBox()
                tick()
            }

        case let .vibrationFailed(reminder):
            logStandardError("TIMER vibration failed for \(reminder)")
            // Always already showed it when the timer fired.
            if settings.screenReminder == .onVibrationFailure {
                showToast(reminder)
            }
            setMessage("\(reminder)（振动失败）")

        case let .topHeld(down):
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

        case let .pointerSpeed(actual, original):
            pointerSpeedAvailable = true
            pointerSpeedNote = nil
            pointerSpeedActual = actual
            pointerSpeedOriginal = original
            refreshPanel(permissions: false)

        case let .pointerSpeedUnavailable(note):
            pointerSpeedAvailable = false
            pointerSpeedNote = note
            pointerSpeedActual = nil
            pointerSpeedOriginal = nil
            refreshPanel(permissions: false)

        case .disconnected:
            // The worker restored every lease it still held.
            pageKeys = .native
            let outcome = stopRemote()
            scheduleReconnect(2.0)
            setRemoteStatus(.reconnecting)
            if outcome?.error != nil {
                setMessage("遥控器可能已休眠或超出范围；唤醒后会自动连上。")
            }
            tick()
        }
    }

    // MARK: Effects

    private func setEffect(_ effect: Effect) {
        // Every effect change drops a kept rectangle; it belonged to Box mode.
        if presentation.effect != effect {
            presentation.clearBox()
        }
        presentation.effect = effect
        refreshPanel(permissions: false)
        refreshMenu()
    }

    private func cycleEffect() {
        let current = presentation.effect
        guard let next = settings.nextEffect(current: current, magnifyAllowed: captureAllowed) else {
            setMessage("双击切换没有可用特效：请在控制面板勾选；实时放大还需要屏幕录制权限。")
            return
        }
        setEffect(next)
        presentation.flash(now, seconds: switchFlashSeconds)
        setMessage("双击切换：\(effectName(next))")
        tick()
    }

    /// Magnifier needs screen recording; pixel zoom is skipped until granted.
    @discardableResult
    private func allowEffect(_ effect: Effect) -> Bool {
        guard effect == .magnify else { return true }
        let allowed = ensureScreenCapturePermission()
        captureAllowed = allowed
        if allowed { return true }
        setMessage(
            "请在系统设置 → 隐私与安全性 → 屏幕录制中允许\(orangeBeamAppName())，然后重新打开程序。聚光与激光无需此权限。"
        )
        showControls()
        return false
    }

    private func previewEffect(_ effect: Effect) {
        guard allowEffect(effect) else { return }
        setEffect(effect)
        presentation.preview(now, seconds: 10.0)
        setMessage("移动鼠标查看效果；预览会在 10 秒后自动结束。")
        tick()
    }

    /// Posting keys to another app needs Accessibility permission.
    private func ensurePostAccess() -> Bool {
        if CGPreflightPostEventAccess() || CGRequestPostEventAccess() {
            return true
        }
        setMessage(
            "长按翻页键发送快捷键需要“辅助功能”权限：系统设置 → 隐私与安全性 → 辅助功能，允许\(orangeBeamAppName())后重新打开程序。"
        )
        return false
    }

    private func performHold(_ action: HoldAction) {
        switch action {
        case .none:
            break
        case .countdown:
            toggleCountdown()
        case .blackScreen:
            presentation.blackout.toggle()
            setMessage(
                presentation.blackout
                    ? "屏幕已变黑；再次长按或 ⌃⌥⌘H 恢复。"
                    : "屏幕已恢复。"
            )
            tick()
        case .playFromCurrent, .endShow:
            guard let app = NSWorkspace.shared.frontmostApplication else { return }
            let bundle = app.bundleIdentifier ?? ""
            // kVK codes: P=0x23, Return=0x24, Escape=0x35.
            let shortcut: (key: CGKeyCode, flags: CGEventFlags)?
            switch (action, bundle) {
            case (.playFromCurrent, "com.apple.iWork.Keynote"):
                shortcut = (0x23, [.maskAlternate, .maskCommand])
            case (.playFromCurrent, "com.microsoft.Powerpoint"):
                shortcut = (0x24, [.maskShift, .maskCommand])
            case (.endShow, _):
                shortcut = (0x35, [])
            default:
                shortcut = nil
            }
            guard let (key, flags) = shortcut else {
                setMessage("“从当前页播放”目前支持 Keynote 和 PowerPoint；请先切换到演示文稿窗口。")
                return
            }
            guard ensurePostAccess() else { return }
            // Delivered directly to the frontmost app's event queue.
            for down in [true, false] {
                if let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down) {
                    event.flags = flags
                    event.postToPid(app.processIdentifier)
                }
            }
            logStandardError("REMOTE ACTION \(action) sent to \(bundle)")
            setMessage("\(action.label)：已发送到 \(bundle)")
        }
    }

    // MARK: Talk timers

    private func toggleTalkTimer() {
        if talkTimer.elapsed(now) != nil {
            talkTimer.stop()
            setMessage("计时已停止。")
        } else {
            // The panel fields are authoritative when the panel has been opened.
            if let panel {
                do {
                    settings.timers = try panel.parsedTimerMinutes()
                } catch let error {
                    setMessage(errorMessage(error))
                    return
                }
            }
            saveSettings()
            if settings.timers.allSatisfy({ $0 == nil }) {
                setMessage("请至少设定一个定时（分钟）。")
                showControls()
                return
            }
            talkTimer.start(now)
            let list = settings.timers.compactMap { $0.map { "\($0) 分钟" } }
            setMessage("计时开始：\(list.joined(separator: "、")) 时振动提醒。")
            if remote == nil {
                setMessage("计时开始，但遥控器未连接：到点只能在屏幕上提示。")
            }
        }
        updateTimerUI()
        refreshPanel(permissions: false)
    }

    private func updateTimerUI() {
        let seconds = talkTimer.elapsed(now).map { UInt64($0) }
        // Titles can change only with the whole second; otherwise skip the work.
        if timerClock == seconds { return }
        timerClock = seconds
        let clock = seconds.map { String(format: "%02d:%02d", $0 / 60, $0 % 60) }
        if let item = timerItem {
            let title = clock.map { "停止计时（\($0)）" } ?? "开始计时"
            if item.title != title {
                item.title = title
            }
        }
        if let button = statusItem?.button {
            let status = clock.map { " \($0)" } ?? ""
            if button.title != status {
                button.title = status
            }
        }
    }

    private func checkTimers() {
        let timers = settings.timers
        let due = talkTimer.due(now, timers: timers)
        for slot in due {
            let minutes = timers[slot] ?? 0
            let reminder = "⏱ 第 \(slot + 1) 个定时：\(minutes) 分钟"
            let vibrated = remote.map { $0.vibrate(reminder: reminder) } ?? false
            logStandardError("TIMER \(slot + 1) (\(minutes) min) due vibrated=\(vibrated)")
            if settings.screenReminder.shows(vibrated: vibrated) {
                showToast(reminder)
            }
            setMessage(
                "第 \(slot + 1) 个定时到：\(minutes) 分钟"
                    + (vibrated ? "，已振动。" : "（遥控器未连接，未振动）。")
            )
        }
    }

    // MARK: Countdown

    /// Long press configured as the classroom countdown and the menu item share
    /// this entry: idle starts setup, anything else returns to idle.
    private func toggleCountdown() {
        let before = countdown.wantsPageKeys()
        countdown.toggle(now, lastMinutes: settings.countdownMinutes)
        let after = countdown.wantsPageKeys()
        if !before && after && pageKeys == .refused {
            // A new setup retries a takeover the device refused last time.
            pageKeys = .native
        }
        syncPageKeys()
        refreshPanel(permissions: false)
        tick()
    }

    /// Short page-key press during setup. Every other state ignores it, so the
    /// same keys keep turning slides once the countdown runs.
    private func adjustCountdown(_ delta: Int32) {
        countdown.adjust(delta, now: now)
        refreshPanel(permissions: false)
        tick()
    }

    /// The emergency hide also ends setup or a running countdown, so the page
    /// keys stop being diverted at the same moment.
    private func cancelCountdown() {
        countdown.cancel()
        countdownOverlay.hide()
        syncPageKeys()
        refreshPanel(permissions: false)
    }

    /// The device thread diverts the short page keys exactly while setup asks
    /// for them, so one change means one command.
    private func syncPageKeys() {
        let want = countdown.wantsPageKeys()
        switch (want, pageKeys) {
        case (true, .native):
            let queued = remote.map { $0.setPageKeysDiverted(true) } ?? false
            // Without a remote the setup still runs; only adjustment is lost.
            pageKeys = queued ? .requesting : .refused
        case (false, .requesting), (false, .diverted):
            _ = remote?.setPageKeysDiverted(false)
            pageKeys = .native
        case (false, .refused):
            pageKeys = .native
        default:
            break
        }
    }

    private var adjustHint: AdjustHint {
        switch pageKeys {
        case .diverted: return .available
        case .refused: return .unavailable
        case .native, .requesting: return .pending
        }
    }

    /// Advances the countdown, keeps the takeover in step and repaints panels.
    private func updateCountdown(now: Double) {
        if let change = countdown.tick(now) {
            countdownChanged(change)
        }
        syncPageKeys()
        countdownOverlay.update(state: countdown, now: now, adjust: adjustHint)
    }

    private func countdownChanged(_ change: Change) {
        switch change {
        case let .started(minutes):
            logStandardError("COUNTDOWN started minutes=\(minutes)")
            if settings.countdownMinutes != minutes {
                settings.countdownMinutes = minutes
                saveSettings()
            }
        case .timeUp:
            let vibrated = remote.map { $0.vibrate(reminder: "⏰ 课堂倒计时：时间到") } ?? false
            logStandardError("COUNTDOWN time up vibrated=\(vibrated)")
            setMessage(
                vibrated
                    ? "课堂倒计时：时间到（已振动）。"
                    : "课堂倒计时：时间到（遥控器未连接，未振动）。"
            )
        case .closed:
            break
        }
    }

    /// While the countdown is being set, the other hold key must do nothing: a
    /// stray black screen or a closed show would surprise the presenter.
    private func holdAllowed(_ action: HoldAction) -> Bool {
        action == .countdown || !countdown.wantsPageKeys()
    }

    // MARK: Hot keys

    private func hotkeyAction(_ id: UInt32) {
        guard id == HotkeyManager.emergencyHideID || id == HotkeyManager.escapeID else { return }
        presentation.hide()
        if id == HotkeyManager.emergencyHideID {
            cancelCountdown()
        }
        tick()
        setMessage("效果已隐藏。")
    }

    // MARK: Toast

    private func showToast(_ text: String) {
        // The primary display (with the menu bar) is usually the presenter's
        // laptop in extended mode; in mirrored mode the audience sees it too.
        guard let screen = NSScreen.screens.first else { return }
        let size = NSSize(width: 360.0, height: 64.0)
        let frame = screen.frame
        let origin = NSPoint(
            x: frame.origin.x + frame.size.width - size.width - 24.0,
            y: frame.origin.y + frame.size.height - size.height - 24.0
        )
        if toast == nil {
            let panel = OverlayPanel(
                contentRect: NSRect(origin: origin, size: size),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: true
            )
            panel.isReleasedWhenClosed = false
            panel.isOpaque = false
            panel.backgroundColor = NSColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 0.85)
            panel.hasShadow = true
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            // Above the black screen too, so a reminder is never hidden.
            panel.level = overlayAboveScreenSaverLevel
            panel.collectionBehavior = [
                .canJoinAllSpaces,
                .fullScreenAuxiliary,
                .stationary,
                .ignoresCycle,
            ]
            panel.animationBehavior = .none
            let label = NSTextField(labelWithString: "")
            label.font = NSFont.boldSystemFont(ofSize: 22.0)
            label.textColor = .white
            label.alignment = .center
            label.frame = NSRect(x: 12.0, y: 16.0, width: size.width - 24.0, height: 32.0)
            panel.contentView?.addSubview(label)
            toast = (panel, label)
        }
        if let toast {
            toast.label.stringValue = text
            toast.panel.setFrameOrigin(origin)
            toast.panel.orderFrontRegardless()
        }
        toastUntil = Date().addingTimeInterval(5.0)
    }

    // MARK: Updates

    private func maybeCheckForUpdates() {
        guard initialDemo == nil, !closing, !updateInFlight, Date() >= updateDueAt else { return }
        // Never retry faster than the due period, whether the check never
        // started or failed.
        updateDueAt = Date().addingTimeInterval(UpdateChecker.duePeriod)
        let due = settings.updateCheck.isDue(
            lastCheck: settings.lastUpdateCheck,
            now: UInt64(Date().timeIntervalSince1970)
        )
        if due {
            _ = checkForUpdates(manual: false)
        }
    }

    /// Manual checks report every outcome in an alert; scheduled ones only
    /// announce a new version. False means a check was already running.
    @discardableResult
    private func checkForUpdates(manual: Bool) -> Bool {
        if updateInFlight { return false }
        updateInFlight = true
        if manual {
            setMessage("正在检查更新…")
        }
        let started = updateChecker.check(manual: manual) { [weak self] result in
            self?.finishUpdateCheck(result, manual: manual)
        }
        if !started {
            updateInFlight = false
            return false
        }
        return true
    }

    private func finishUpdateCheck(
        _ result: Result<UpdateChecker.Outcome, Error>,
        manual: Bool
    ) {
        updateInFlight = false
        updateDueAt = Date().addingTimeInterval(UpdateChecker.duePeriod)
        switch result {
        case let .failure(error):
            let text = errorMessage(error)
            logStandardError("UPDATE check failed: \(text)")
            updateFailure = text
            refreshMenu()
            refreshPanel(permissions: false)
            if manual {
                _ = alert("检查更新失败", text, ["好"])
            }
        case let .success(outcome):
            settings.lastUpdateCheck = UInt64(Date().timeIntervalSince1970)
            saveSettings()
            updateFailure = nil
            availableUpdate = outcome.availableUpdate
            refreshMenu()
            refreshPanel(permissions: false)
            switch outcome {
            case let .upToDate(version):
                if manual {
                    setMessage("已是最新版本。")
                    _ = alert("已是最新版本", "当前版本 \(version.asString)。", ["好"])
                }
            case let .available(version, release):
                setMessage("发现新版本 \(version.asString)，可在菜单栏中查看。")
                if manual {
                    offerUpdate(version: version.asString, url: release.url)
                }
            }
        }
    }

    private func updateMenuAction() {
        if let known = availableUpdate {
            offerUpdate(version: known.version, url: known.url)
            return
        }
        if !checkForUpdates(manual: true) {
            setMessage("正在检查更新，请稍候；结果会显示在菜单栏和本面板。")
        }
    }

    private func offerUpdate(version: String, url: String) {
        let current = UpdateChecker.packageVersion.asString
        if UpdateChecker.installedWithHomebrew() {
            let choice = alert(
                "发现新版本 \(version)",
                "当前版本 \(current)。通过 Homebrew 安装的，请在终端运行：\n\(UpdateChecker.brewUpgradeCommand)",
                ["复制更新命令", "查看更新内容", "稍后"]
            )
            switch choice {
            case 0:
                let board = NSPasteboard.general
                board.clearContents()
                board.setString(UpdateChecker.brewUpgradeCommand, forType: .string)
                setMessage("已复制：\(UpdateChecker.brewUpgradeCommand)")
            case 1:
                openURL(url)
            default:
                break
            }
        } else {
            let choice = alert(
                "发现新版本 \(version)",
                "当前版本 \(current)。",
                ["打开下载页", "稍后"]
            )
            if choice == 0 {
                openURL(url.isEmpty ? UpdateChecker.releasesPage : url)
            }
        }
    }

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

    /// Panel line: installed version and when the last check succeeded.
    private func updateStatusLine() -> String {
        let current = UpdateChecker.packageVersion.asString
        let when: String
        if let failure = updateFailure {
            let first = failure.split(separator: "\n").first.map(String.init) ?? ""
            when = "上次检查失败：\(first.trimmingCharacters(in: .whitespaces))"
        } else if let last = settings.lastUpdateCheck {
            let now = UInt64(Date().timeIntervalSince1970)
            let days = (now > last ? now - last : 0) / 86_400
            when = days == 0 ? "上次检查：今天" : "上次检查：\(days) 天前"
        } else {
            when = "尚未检查"
        }
        if let update = availableUpdate {
            return "当前 \(current) · 有新版本 \(update.version)"
        }
        return "当前 \(current) · \(when)"
    }

    // MARK: Menu and panel actions

    @objc private func selectEffect(_ sender: NSMenuItem) {
        let effect: Effect
        switch sender.tag {
        case 1: effect = .laser
        case 2: effect = .magnify
        case 3: effect = .box
        default: effect = .spotlight
        }
        guard allowEffect(effect) else { return }
        setEffect(effect)
        tick()
    }

    @objc private func showControlsAction(_ sender: Any?) {
        showControls()
    }

    @objc private func showControlsNotification(_ notification: Notification) {
        showControls()
    }

    @objc private func toggleTimerMenu(_ sender: Any?) {
        toggleTalkTimer()
    }

    @objc private func toggleCountdownMenu(_ sender: Any?) {
        panelOpenCountdown()
    }

    @objc private func checkUpdatesAction(_ sender: Any?) {
        updateMenuAction()
    }

    @objc private func quitAction(_ sender: Any?) {
        NSApplication.shared.terminate(nil)
    }

    // MARK: ControlPanelDelegate

    func panelConnectToggled() {
        if remote != nil {
            // A manual disconnect must stick: without this the retry timer
            // would reconnect on the next frame.
            autoReconnect = false
            _ = stopRemote()
            setRemoteStatus(.waiting)
            setMessage("已断开遥控器；按键设置已恢复。")
        } else {
            autoReconnect = true
            startRemote()
        }
    }

    func panelCycleChanged(slot: Int, enabled: Bool) {
        guard EFFECTS.indices.contains(slot) else { return }
        if enabled && EFFECTS[slot] == .magnify {
            // Prompt now; the effect stays selected but is skipped until allowed.
            allowEffect(.magnify)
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
        previewEffect(presentation.effect)
    }

    func panelEffectSelected(_ effect: Effect) {
        guard allowEffect(effect) else { return }
        setEffect(effect)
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
            _ = ensurePostAccess()
        }
        saveSettings()
    }

    func panelReminderChanged(_ mode: ScreenReminder) {
        settings.screenReminder = mode
        saveSettings()
        if mode != .off {
            showToast("⏱ 屏幕提醒示例：显示 5 秒")
        }
    }

    func panelToggleTimer() {
        toggleTalkTimer()
    }

    func panelOpenCountdown() {
        countdownOverlay.open(minutes: settings.countdownMinutes)
    }

    private func startCountdown(seconds: UInt32) {
        countdown = .running(deadline: now + Double(seconds))
        if seconds % 60 == 0 { countdownChanged(.started(seconds / 60)) }
        syncPageKeys()
        refreshPanel(permissions: false)
        tick()
    }

    func panelPointerSpeedChanged(_ preset: PointerSpeedPreset) {
        settings.pointerSpeedPreset = preset
        if case let .custom(percent) = preset {
            settings.pointerSpeedCustom = clampSpeedPercent(percent)
        }
        saveSettings()
        guard let remote else {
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
        updateMenuAction()
    }

    func panelUpdateFrequencyChanged(_ mode: UpdateCheck) {
        settings.updateCheck = mode
        saveSettings()
        // Re-evaluate soon, so switching to a shorter interval takes effect.
        updateDueAt = Date()
    }

    // MARK: Persistence

    /// Support directory with one override: ORANGE_BEAM_SUPPORT_DIR redirects
    /// settings, the crash-recovery record and the instance lock, which keeps
    /// offline checks and a portable copy from touching the installed app.
    private static func supportDir(_ product: String) -> URL? {
        if let override = ProcessInfo.processInfo.environment["ORANGE_BEAM_SUPPORT_DIR"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent(product, isDirectory: true)
    }

    private static var settingsURL: URL? {
        supportDir("Orange Beam")?.appendingPathComponent("settings.conf")
    }

    private static var unrestoredURL: URL? {
        supportDir("Orange Beam")?.appendingPathComponent("diverted-controls.txt")
    }

    /// Carry settings and leftover records over from the former product name.
    private static func migrateSupportDir() {
        guard let old = supportDir("Spotlight RS"),
              let new = supportDir("Orange Beam")
        else { return }
        do {
            if try migrateDir(old: old, new: new) {
                logStandardError("SETTINGS migrated from \(old.path)")
            }
        } catch let error {
            logStandardError("SETTINGS migration failed: \(errorMessage(error))")
        }
    }

    private static func loadSettings() -> Settings {
        guard let url = settingsURL,
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return Settings() }
        return Settings.parse(text)
    }

    private func saveSettings() {
        guard let url = AppController.settingsURL else { return }
        let text = settings.serialize()
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch let error {
            setMessage("设置未能保存：\(errorMessage(error))")
        }
    }

    private static func loadUnrestored() -> Unrestored {
        guard let url = unrestoredURL,
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return [] }
        return parseUnrestored(text)
    }

    private func saveUnrestored(_ items: Unrestored) {
        guard let url = AppController.unrestoredURL else { return }
        let manager = FileManager.default
        do {
            if items.isEmpty {
                if manager.fileExists(atPath: url.path) {
                    try manager.removeItem(at: url)
                }
            } else {
                try manager.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try formatUnrestored(items).write(to: url, atomically: true, encoding: .utf8)
            }
        } catch let error {
            logStandardError("REMOTE could not record diverted controls: \(errorMessage(error))")
        }
    }
}
