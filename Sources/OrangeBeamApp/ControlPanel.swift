import AppKit
import CoreGraphics
import Foundation
import OrangeBeamCore

/// One row width keeps every section aligned inside the native tab bezel.
private let PANEL_CONTENT_WIDTH: CGFloat = 440.0
private let PANEL_WINDOW_WIDTH: CGFloat = 528.0
private let PANEL_TAB_HEIGHT: CGFloat = 390.0
private let CAPTION_WIDTH: CGFloat = 76.0
private let SPEED_STEP: Int = 5
private let SPEED_DEBOUNCE_SECONDS: TimeInterval = 0.12

/// (name, why it is needed, System Settings anchor)
let panelPermissions: [(name: String, purpose: String, anchor: String)] = [
    ("输入监控", "读取遥控器按键", "Privacy_ListenEvent"),
    ("辅助功能", "长按翻页发送播放快捷键", "Privacy_Accessibility"),
    ("屏幕录制", "实时放大", "Privacy_ScreenCapture"),
]

/// Everything the panel can ask the controller to do. The panel owns no app
/// state, so every control reads and writes through this.
protocol ControlPanelDelegate: AnyObject {
    func panelConnectToggled()
    func panelCycleChanged(slot: Int, enabled: Bool)
    func panelRadiusChanged(_ radius: Double)
    func panelShadeChanged(_ shade: Double)
    func panelZoomChanged(_ zoom: Double)
    func panelPreviewRequested()
    func panelEffectSelected(_ effect: Effect)
    func panelHideRequested()
    func panelHoldChanged(slot: Int, action: HoldAction)
    func panelReminderChanged(_ mode: ScreenReminder)
    func panelToggleTimer()
    func panelOpenCountdown()
    func panelPointerSpeedChanged(_ preset: PointerSpeedPreset)
    func panelOpenPrivacy(slot: Int)
    func panelCheckUpdates()
    func panelUpdateFrequencyChanged(_ mode: UpdateCheck)
}

/// Flipped container keeps each tab page anchored cleanly to the top.
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

private func panelLabel(_ text: String) -> NSTextField {
    NSTextField(labelWithString: text)
}

private func panelSecondary(_ text: String) -> NSTextField {
    let field = panelLabel(text)
    field.textColor = .secondaryLabelColor
    field.font = NSFont.systemFont(ofSize: 12.0)
    return field
}

private func panelHeading(_ text: String) -> NSTextField {
    let field = panelLabel(text)
    field.font = NSFont.boldSystemFont(ofSize: 13.0)
    return field
}

/// Native AppKit control panel with persistent connection status and four settings pages.
final class ControlPanel: NSObject {
    weak var delegate: ControlPanelDelegate?
    let window: NSWindow

    private let statusDot = panelLabel("●")
    private let statusText = panelLabel("")
    private let effectLabel = panelSecondary("")
    private let effectSegment: NSSegmentedControl
    private let messageLabel: NSTextField
    private let connectButton: NSButton
    private var cycleButtons: [NSButton] = []
    private let radiusSlider: NSSlider
    private let shadeSlider: NSSlider
    private let zoomPopup: NSPopUpButton
    private let speedSegment: NSSegmentedControl
    private let speedSlider: NSSlider
    private let speedValueLabel: NSTextField
    private let speedReadbackLabel: NSTextField
    private var holdPopups: [NSPopUpButton] = []
    private let reminderPopup: NSPopUpButton
    private var timerFields: [NSTextField] = []
    private let timerButton: NSButton
    private let elapsedLabel: NSTextField
    private let countdownButton: NSButton
    private let countdownValueLabel: NSTextField
    private var permissionStates: [NSTextField] = []
    private var permissionButtons: [NSButton] = []
    private let updatePopup: NSPopUpButton
    private let updateButton: NSButton
    private let updateStatusLabel: NSTextField

    /// Custom percentage shown by the slider, kept while switching presets.
    private var customPercent: Int
    private var speedWork: DispatchWorkItem?

    init(settings: Settings) {
        let custom = clampSpeedPercent(settings.pointerSpeedCustom)
        self.customPercent = custom

        let message = panelSecondary("")
        message.lineBreakMode = .byTruncatingTail
        message.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            message.widthAnchor.constraint(equalToConstant: PANEL_CONTENT_WIDTH),
            // Long diagnostics are available in full in the tooltip.
            message.heightAnchor.constraint(equalToConstant: 20.0),
        ])
        messageLabel = message

        effectSegment = NSSegmentedControl(
            labels: EFFECTS.map { effectShortName($0) },
            trackingMode: .selectOne,
            target: nil,
            action: nil
        )
        effectSegment.translatesAutoresizingMaskIntoConstraints = false

        connectButton = NSButton(title: "连接遥控器", target: nil, action: nil)
        radiusSlider = NSSlider(
            value: settings.radius,
            minValue: MIN_RADIUS,
            maxValue: MAX_RADIUS,
            target: nil,
            action: nil
        )
        radiusSlider.isContinuous = true
        radiusSlider.translatesAutoresizingMaskIntoConstraints = false
        radiusSlider.widthAnchor.constraint(equalToConstant: 140.0).isActive = true

        shadeSlider = NSSlider(
            value: settings.shade,
            minValue: 0.2,
            maxValue: 0.9,
            target: nil,
            action: nil
        )
        shadeSlider.isContinuous = true
        shadeSlider.translatesAutoresizingMaskIntoConstraints = false
        shadeSlider.widthAnchor.constraint(equalToConstant: 110.0).isActive = true

        zoomPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        for level in ZOOM_LEVELS {
            zoomPopup.addItem(withTitle: String(format: "%g×", level))
        }

        speedSegment = NSSegmentedControl(
            labels: ["保持原值", "25%", "50%", "75%", "100%", "自定义"],
            trackingMode: .selectOne,
            target: nil,
            action: nil
        )
        speedSegment.translatesAutoresizingMaskIntoConstraints = false

        speedSlider = NSSlider(
            value: Double(custom),
            minValue: Double(MIN_SPEED_PERCENT),
            maxValue: Double(MAX_SPEED_PERCENT),
            target: nil,
            action: nil
        )
        speedSlider.isContinuous = true
        speedSlider.numberOfTickMarks = (MAX_SPEED_PERCENT - MIN_SPEED_PERCENT) / SPEED_STEP + 1
        speedSlider.allowsTickMarkValuesOnly = true
        speedSlider.translatesAutoresizingMaskIntoConstraints = false
        speedSlider.widthAnchor.constraint(equalToConstant: 190.0).isActive = true

        speedValueLabel = panelLabel("")
        speedValueLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12.0, weight: .regular)
        speedValueLabel.alignment = .right
        speedValueLabel.translatesAutoresizingMaskIntoConstraints = false
        speedValueLabel.widthAnchor.constraint(equalToConstant: 60.0).isActive = true

        speedReadbackLabel = panelSecondary("连接遥控器后生效")
        speedReadbackLabel.lineBreakMode = .byTruncatingTail
        speedReadbackLabel.translatesAutoresizingMaskIntoConstraints = false
        speedReadbackLabel.widthAnchor.constraint(equalToConstant: PANEL_CONTENT_WIDTH).isActive = true

        reminderPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        for mode in ScreenReminder.all {
            reminderPopup.addItem(withTitle: mode.label)
        }

        timerButton = NSButton(title: "开始计时", target: nil, action: nil)
        elapsedLabel = panelSecondary("")

        countdownButton = NSButton(title: "打开倒计时", target: nil, action: nil)
        countdownValueLabel = panelSecondary("")

        updatePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        for mode in UpdateCheck.all {
            updatePopup.addItem(withTitle: mode.label)
        }
        updateButton = NSButton(title: "立即检查", target: nil, action: nil)
        updateStatusLabel = panelSecondary("")
        updateStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        updateStatusLabel.widthAnchor.constraint(equalToConstant: PANEL_CONTENT_WIDTH).isActive = true
        updateStatusLabel.lineBreakMode = .byTruncatingTail

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: PANEL_WINDOW_WIDTH, height: 520),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        // Closing hides the panel; the menu bar icon reopens it. A
        // menu-bar-only app gains no Dock tile either way.
        window.isReleasedWhenClosed = false
        window.title = orangeBeamAppName()
        self.window = window

        super.init()

        build(settings: settings)
        apply(settings: settings)
    }

    // MARK: Construction

    private func row(leading: [NSView], trailing: [NSView] = []) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8.0
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: PANEL_CONTENT_WIDTH).isActive = true
        for view in leading {
            row.addView(view, in: .leading)
        }
        for view in trailing {
            row.addView(view, in: .trailing)
        }
        return row
    }

    private func caption(_ text: String) -> NSTextField {
        let field = panelLabel(text)
        field.translatesAutoresizingMaskIntoConstraints = false
        field.widthAnchor.constraint(equalToConstant: CAPTION_WIDTH).isActive = true
        return field
    }

    private func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        box.widthAnchor.constraint(equalToConstant: PANEL_CONTENT_WIDTH).isActive = true
        return box
    }

    private func popup(_ titles: [String], selected: Int, action: Selector) -> NSPopUpButton {
        let control = NSPopUpButton(frame: .zero, pullsDown: false)
        for title in titles {
            control.addItem(withTitle: title)
        }
        if !titles.isEmpty {
            control.selectItem(at: min(max(selected, 0), titles.count - 1))
        }
        control.target = self
        control.action = action
        return control
    }

    private func button(_ title: String, action: Selector) -> NSButton {
        let control = NSButton(title: title, target: self, action: action)
        return control
    }

    private func checkbox(_ title: String, action: Selector, tag: Int) -> NSButton {
        let control = NSButton(checkboxWithTitle: title, target: self, action: action)
        control.tag = tag
        return control
    }

    private func makeTabPage(_ views: [NSView]) -> NSView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14.0
        stack.edgeInsets = NSEdgeInsets(top: 12.0, left: 12.0, bottom: 12.0, right: 12.0)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = FlippedView()
        container.autoresizingMask = [.width, .height]
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
        ])
        return container
    }

    private func build(settings: Settings) {
        // Persistent header: status, active effect, connect toggle and message.
        statusText.lineBreakMode = .byTruncatingTail
        statusText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusText.translatesAutoresizingMaskIntoConstraints = false
        statusText.widthAnchor.constraint(equalToConstant: 240.0).isActive = true
        effectLabel.lineBreakMode = .byTruncatingTail
        connectButton.target = self
        connectButton.action = #selector(connectToggled(_:))
        connectButton.bezelStyle = .rounded
        connectButton.translatesAutoresizingMaskIntoConstraints = false

        let headerViews: [NSView] = [
            row(leading: [statusDot, statusText], trailing: [connectButton]),
            row(leading: [effectLabel]),
            messageLabel,
        ]

        // Tab 1: Presentation effects.
        var effectsViews: [NSView] = []
        effectsViews.append(panelHeading("特效"))
        effectSegment.target = self
        effectSegment.action = #selector(effectSelected(_:))
        effectsViews.append(
            row(
                leading: [caption("当前特效"), effectSegment],
                trailing: [button("立即隐藏", action: #selector(hideRequested(_:)))]
            )
        )
        var cycleRow: [NSView] = [caption("双击切换")]
        for (slot, effect) in EFFECTS.enumerated() {
            let control = checkbox(effectName(effect), action: #selector(cycleChanged(_:)), tag: slot)
            cycleButtons.append(control)
            cycleRow.append(control)
        }
        effectsViews.append(row(leading: cycleRow))

        radiusSlider.target = self
        radiusSlider.action = #selector(radiusChanged(_:))
        shadeSlider.target = self
        shadeSlider.action = #selector(shadeChanged(_:))
        effectsViews.append(
            row(
                leading: [caption("光圈半径"), radiusSlider]
            )
        )

        effectsViews.append(row(leading: [caption("背景遮罩"), shadeSlider]))

        let zoomIndex = ZOOM_LEVELS.firstIndex(of: settings.zoom) ?? 1
        zoomPopup.selectItem(at: zoomIndex)
        zoomPopup.target = self
        zoomPopup.action = #selector(zoomChanged(_:))
        effectsViews.append(
            row(
                leading: [caption("放大倍数"), zoomPopup],
                trailing: [button("预览当前特效", action: #selector(previewRequested(_:)))]
            )
        )
        effectsViews.append(separator())
        effectsViews.append(panelSecondary("⌃⌥⌘H 随时立即隐藏，停留特效也可按 Esc 取消。"))

        // Tab 2: Remote controls and pointer speed.
        var remoteViews: [NSView] = [panelHeading("指针速度")]
        speedSegment.target = self
        speedSegment.action = #selector(speedSegmentChanged(_:))
        remoteViews.append(row(leading: [caption("速度挡位")]))
        remoteViews.append(row(leading: [speedSegment]))
        speedSlider.target = self
        speedSlider.action = #selector(speedSliderChanged(_:))
        remoteViews.append(row(leading: [caption("自定义"), speedSlider, speedValueLabel]))
        remoteViews.append(speedReadbackLabel)
        remoteViews.append(
            row(
                leading: [
                    panelSecondary("10–150%，按设备原值计算，退出或断开时恢复。")
                ]
            )
        )

        remoteViews.append(separator())
        remoteViews.append(panelHeading("遥控器按键"))
        let holdTitles = HoldAction.all.map { $0.label }
        let actions: [(String, HoldAction)] = [
            ("长按下一页", settings.nextHold),
            ("长按上一页", settings.backHold),
        ]
        for (slot, entry) in actions.enumerated() {
            let selected = HoldAction.all.firstIndex(of: entry.1) ?? 0
            let control = popup(holdTitles, selected: selected, action: #selector(holdChanged(_:)))
            control.tag = slot
            control.translatesAutoresizingMaskIntoConstraints = false
            control.widthAnchor.constraint(equalToConstant: 220.0).isActive = true
            holdPopups.append(control)
            remoteViews.append(row(leading: [caption(entry.0), control]))
        }

        // Tab 3: Presentation timer and classroom countdown.
        var controlsViews: [NSView] = []
        controlsViews.append(row(leading: [panelHeading("演讲计时")], trailing: [elapsedLabel]))
        for slot in 0..<MAX_TIMERS {
            let field = NSTextField(string: "")
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: 56.0).isActive = true
            field.alignment = .right
            timerFields.append(field)
            let hint = panelSecondary(slot == 0 ? "到点遥控器振动；留空表示不用" : "")
            controlsViews.append(
                row(
                    leading: [caption("定时 \(slot + 1)"), field, panelLabel("分钟")],
                    trailing: [hint]
                )
            )
        }
        let reminderIndex = ScreenReminder.all.firstIndex(of: settings.screenReminder) ?? 1
        reminderPopup.selectItem(at: reminderIndex)
        reminderPopup.target = self
        reminderPopup.action = #selector(reminderChanged(_:))
        timerButton.target = self
        timerButton.action = #selector(toggleTimer(_:))
        controlsViews.append(
            row(
                leading: [caption("屏幕提醒"), reminderPopup],
                trailing: [timerButton]
            )
        )
        controlsViews.append(separator())

        controlsViews.append(row(leading: [panelHeading("课堂倒计时"), countdownValueLabel],
                                 trailing: [countdownButton]))
        countdownButton.target = self
        countdownButton.action = #selector(openCountdown(_:))
        controlsViews.append(panelSecondary("可将窗口拖到投影屏，输入分钟或分:秒后按回车开始。"))

        // Tab 4: Permissions, updates and about.
        var systemViews: [NSView] = []
        systemViews.append(panelHeading("权限"))
        for (slot, entry) in panelPermissions.enumerated() {
            let state = panelLabel(entry.name)
            state.translatesAutoresizingMaskIntoConstraints = false
            state.widthAnchor.constraint(equalToConstant: 110.0).isActive = true
            permissionStates.append(state)
            let open = button("去设置", action: #selector(openPrivacy(_:)))
            open.tag = slot
            permissionButtons.append(open)
            systemViews.append(
                row(
                    leading: [state, panelSecondary(entry.purpose)],
                    trailing: [open]
                )
            )
        }
        systemViews.append(separator())

        systemViews.append(panelHeading("更新"))
        let modeIndex = UpdateCheck.all.firstIndex(of: settings.updateCheck) ?? 2
        updatePopup.selectItem(at: modeIndex)
        updatePopup.target = self
        updatePopup.action = #selector(updateFrequencyChanged(_:))
        updateButton.target = self
        updateButton.action = #selector(checkUpdates(_:))
        systemViews.append(
            row(
                leading: [caption("自动检查"), updatePopup],
                trailing: [updateButton]
            )
        )
        systemViews.append(updateStatusLabel)
        systemViews.append(separator())

        systemViews.append(panelHeading("关于"))
        systemViews.append(panelLabel("\(orangeBeamAppName()) · \(orangeBeamVersion)"))

        let tabView = NSTabView()
        tabView.tabViewType = .topTabsBezelBorder
        tabView.translatesAutoresizingMaskIntoConstraints = false

        let tabSpecs: [(id: String, label: String, views: [NSView])] = [
            ("effects", "演示特效", effectsViews),
            ("remote", "遥控器", remoteViews),
            ("timers", "计时", controlsViews),
            ("system", "通用", systemViews),
        ]
        for spec in tabSpecs {
            let item = NSTabViewItem(identifier: spec.id)
            item.label = spec.label
            item.view = makeTabPage(spec.views)
            tabView.addTabViewItem(item)
        }

        let root = NSStackView(views: headerViews + [tabView])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10.0
        root.edgeInsets = NSEdgeInsets(top: 14.0, left: 18.0, bottom: 16.0, right: 18.0)
        root.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)
        NSLayoutConstraint.activate([
            tabView.widthAnchor.constraint(equalToConstant: PANEL_CONTENT_WIDTH + 52.0),
            tabView.heightAnchor.constraint(greaterThanOrEqualToConstant: PANEL_TAB_HEIGHT),
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])

        window.contentView = content
        window.layoutIfNeeded()
        let fitting = root.fittingSize
        window.setContentSize(NSSize(width: max(fitting.width, PANEL_WINDOW_WIDTH), height: fitting.height))
        window.center()
    }

    // MARK: Applying settings

    /// Seeds every control from stored settings. Only called on construction or
    /// when the controller changes settings from outside the panel.
    func apply(settings: Settings) {
        for (slot, control) in cycleButtons.enumerated() where slot < settings.cycle.count {
            control.state = settings.cycle[slot] ? .on : .off
        }
        radiusSlider.doubleValue = settings.radius
        shadeSlider.doubleValue = settings.shade
        if let index = ZOOM_LEVELS.firstIndex(of: settings.zoom) {
            zoomPopup.selectItem(at: index)
        }
        nextHoldPopup().selectItem(at: HoldAction.all.firstIndex(of: settings.nextHold) ?? 0)
        backHoldPopup().selectItem(at: HoldAction.all.firstIndex(of: settings.backHold) ?? 0)
        reminderPopup.selectItem(at: ScreenReminder.all.firstIndex(of: settings.screenReminder) ?? 1)
        updatePopup.selectItem(at: UpdateCheck.all.firstIndex(of: settings.updateCheck) ?? 2)
        for (slot, field) in timerFields.enumerated() where slot < settings.timers.count {
            field.stringValue = settings.timers[slot].map { String($0) } ?? ""
        }

        let preset = settings.effectivePointerSpeedPreset
        let percent = preset.percent
        customPercent = clampSpeedPercent(settings.pointerSpeedCustom)
        if case .custom = preset {
            customPercent = clampSpeedPercent(percent)
        }
        speedSlider.doubleValue = Double(customPercent)
        speedSegment.selectedSegment = Self.segmentIndex(for: preset)
        updateSpeedValue(customPercent)
        window.title = orangeBeamAppName()
    }

    // MARK: Live updates

    func show() {
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func setStatus(color: NSColor, text: String) {
        statusDot.textColor = color
        setField(statusText, text)
        statusText.toolTip = text
    }

    func setConnectButton(connected: Bool) {
        setButtonTitle(connectButton, connected ? "断开遥控器" : "连接遥控器")
    }

    func setEffect(_ effect: Effect) {
        setField(effectLabel, "当前特效：\(effectName(effect))")
        if let index = EFFECTS.firstIndex(of: effect) {
            if effectSegment.selectedSegment != index {
                effectSegment.selectedSegment = index
            }
        }
    }

    func setMessage(_ text: String) {
        setField(messageLabel, text)
        messageLabel.toolTip = text
    }

    func setElapsed(seconds: Double?, running: Bool) {
        if let seconds {
            setField(
                elapsedLabel,
                String(format: "已用 %02d:%02d", Int(seconds) / 60, Int(seconds) % 60)
            )
        } else {
            setField(elapsedLabel, "")
        }
        setButtonTitle(timerButton, running ? "停止计时" : "开始计时")
    }

    func setPermissions(_ granted: [Bool]) {
        for (slot, state) in permissionStates.enumerated() where slot < granted.count {
            let ok = granted[slot]
            setField(state, "\(ok ? "✓" : "✗") \(panelPermissions[slot].name)")
            state.textColor = ok ? .labelColor : .systemRed
            permissionButtons[slot].isHidden = ok
        }
    }

    func setUpdateStatus(_ text: String) {
        setField(updateStatusLabel, text)
        updateStatusLabel.toolTip = text
    }

    func setPointerReadback(_ text: String) {
        speedReadbackLabel.toolTip = text
        // The controller supplies raw hexadecimal readings in its diagnostic string.
        let readings = text.matches(of: #/\(([0-9a-fA-F]{4})\)/#).compactMap {
            UInt16($0.output.1, radix: 16)
        }
        if text.hasPrefix("硬件原值："), readings.count == 1 {
            setField(speedReadbackLabel, "当前速度：100%（设备原值）")
        } else if text.hasPrefix("硬件读回："), readings.count == 2, readings[1] > 0 {
            let percent = Int((Double(readings[0]) / Double(readings[1]) * 100).rounded())
            setField(speedReadbackLabel, "当前速度：\(percent)% · 断开后恢复 100%")
        } else {
            setField(speedReadbackLabel, text)
        }
    }

    func setCountdown(active: Bool, minutes: UInt32, remaining: UInt32?) {
        setButtonTitle(countdownButton, active ? "显示倒计时" : "打开倒计时")
        if active {
            if let remaining {
                setField(
                    countdownValueLabel,
                    String(format: "剩余 %02d:%02d", Int(remaining) / 60, Int(remaining) % 60)
                )
            } else {
                setField(countdownValueLabel, "设置中：\(minutes) 分钟")
            }
        } else {
            setField(countdownValueLabel, "")
        }
    }

    /// Timer fields are authoritative while the panel is open, as in the
    /// reference app. Throws with the field text in the message.
    func parsedTimerMinutes() throws -> [UInt32?] {
        try timerFields.map { try parseMinutes($0.stringValue) }
    }

    // MARK: Actions

    @objc private func connectToggled(_ sender: Any?) {
        delegate?.panelConnectToggled()
    }

    @objc private func cycleChanged(_ sender: NSButton) {
        delegate?.panelCycleChanged(slot: sender.tag, enabled: sender.state == .on)
    }

    @objc private func radiusChanged(_ sender: NSSlider) {
        delegate?.panelRadiusChanged(sender.doubleValue)
    }

    @objc private func shadeChanged(_ sender: NSSlider) {
        delegate?.panelShadeChanged(sender.doubleValue)
    }

    @objc private func zoomChanged(_ sender: NSPopUpButton) {
        let index = min(max(sender.indexOfSelectedItem, 0), ZOOM_LEVELS.count - 1)
        delegate?.panelZoomChanged(ZOOM_LEVELS[index])
    }

    @objc private func previewRequested(_ sender: Any?) {
        delegate?.panelPreviewRequested()
    }

    @objc private func effectSelected(_ sender: NSSegmentedControl) {
        let index = min(max(sender.selectedSegment, 0), EFFECTS.count - 1)
        delegate?.panelEffectSelected(EFFECTS[index])
    }

    @objc private func hideRequested(_ sender: Any?) {
        delegate?.panelHideRequested()
    }

    @objc private func speedSegmentChanged(_ sender: NSSegmentedControl) {
        let index = sender.selectedSegment
        if index == 5 {
            let percent = sliderPercent(speedSlider.doubleValue)
            speedSlider.doubleValue = Double(percent)
            customPercent = percent
            updateSpeedValue(percent)
            sendSpeed(.custom(percent), debounce: false)
        } else {
            // Keep the slider where the presenter left it for a later switch back.
            speedSlider.doubleValue = Double(customPercent)
            updateSpeedValue(customPercent)
            sendSpeed(Self.preset(forSegment: index, customPercent: customPercent), debounce: false)
        }
    }

    @objc private func speedSliderChanged(_ sender: NSSlider) {
        let percent = sliderPercent(sender.doubleValue)
        if sender.doubleValue != Double(percent) {
            sender.doubleValue = Double(percent)
        }
        customPercent = percent
        if speedSegment.selectedSegment != 5 {
            speedSegment.selectedSegment = 5
        }
        updateSpeedValue(percent)
        // Dragging is continuous; only the settled value reaches the device.
        sendSpeed(.custom(percent), debounce: true)
    }

    @objc private func holdChanged(_ sender: NSPopUpButton) {
        let index = min(max(sender.indexOfSelectedItem, 0), HoldAction.all.count - 1)
        delegate?.panelHoldChanged(slot: sender.tag, action: HoldAction.all[index])
    }

    @objc private func reminderChanged(_ sender: NSPopUpButton) {
        let index = min(max(sender.indexOfSelectedItem, 0), ScreenReminder.all.count - 1)
        delegate?.panelReminderChanged(ScreenReminder.all[index])
    }

    @objc private func toggleTimer(_ sender: Any?) {
        delegate?.panelToggleTimer()
    }

    @objc private func openCountdown(_ sender: Any?) {
        delegate?.panelOpenCountdown()
    }

    @objc private func openPrivacy(_ sender: NSButton) {
        delegate?.panelOpenPrivacy(slot: sender.tag)
    }

    @objc private func checkUpdates(_ sender: Any?) {
        delegate?.panelCheckUpdates()
    }

    @objc private func updateFrequencyChanged(_ sender: NSPopUpButton) {
        let index = min(max(sender.indexOfSelectedItem, 0), UpdateCheck.all.count - 1)
        delegate?.panelUpdateFrequencyChanged(UpdateCheck.all[index])
    }

    // MARK: Helpers

    private func nextHoldPopup() -> NSPopUpButton {
        holdPopups[0]
    }

    private func backHoldPopup() -> NSPopUpButton {
        holdPopups[1]
    }

    private func sliderPercent(_ value: Double) -> Int {
        let stepped = (value / Double(SPEED_STEP)).rounded() * Double(SPEED_STEP)
        return clampSpeedPercent(Int(stepped))
    }

    private func updateSpeedValue(_ percent: Int) {
        setField(speedValueLabel, "\(percent)%")
    }

    private func sendSpeed(_ preset: PointerSpeedPreset, debounce: Bool) {
        speedWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.delegate?.panelPointerSpeedChanged(preset)
        }
        if debounce {
            speedWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + SPEED_DEBOUNCE_SECONDS, execute: work)
        } else {
            speedWork = nil
            work.perform()
        }
    }

    private static func segmentIndex(for preset: PointerSpeedPreset) -> Int {
        switch preset {
        case .default: return 0
        case .slow25: return 1
        case .half50: return 2
        case .medium75: return 3
        case .full100: return 4
        case .custom: return 5
        }
    }

    private static func preset(forSegment index: Int, customPercent: Int) -> PointerSpeedPreset {
        switch index {
        case 0: return .default
        case 1: return .slow25
        case 2: return .half50
        case 3: return .medium75
        case 4: return .full100
        default: return .custom(clampSpeedPercent(customPercent))
        }
    }
}

/// Short labels for the panel's effect selector; the full names go to the
/// menu and status messages.
func effectShortName(_ effect: Effect) -> String {
    switch effect {
    case .spotlight: return "聚光"
    case .laser: return "激光"
    case .magnify: return "放大"
    case .box: return "方框"
    }
}

/// Effect names shared by the menu, panel and status messages.
func effectName(_ effect: Effect) -> String {
    switch effect {
    case .spotlight: return "聚光"
    case .laser: return "数字激光"
    case .magnify: return "实时放大"
    case .box: return "方框高亮"
    }
}

private func setField(_ field: NSTextField, _ text: String) {
    if field.stringValue != text {
        field.stringValue = text
    }
}

private func setButtonTitle(_ button: NSButton, _ title: String) {
    if button.title != title {
        button.title = title
    }
}
