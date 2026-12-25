import AppKit
import CoreGraphics
import Foundation
import OrangeBeamCore

/// One row width keeps every section aligned inside the native tab bezel.
private let PANEL_CONTENT_WIDTH: CGFloat = 440.0
private let PANEL_WINDOW_WIDTH: CGFloat = 528.0
private let PANEL_TAB_HEIGHT: CGFloat = 520.0
private let CAPTION_WIDTH: CGFloat = 76.0
private let SPEED_STEP: Int = 5
private let SPEED_DEBOUNCE_SECONDS: TimeInterval = 0.12

/// (name, why it is needed, System Settings anchor)
let panelPermissions: [(name: String, purpose: String, anchor: String)] = [
    ("输入监控", "读取 Spotlight 与小米遥控器按键", "Privacy_ListenEvent"),
    (accessibilityPermissionDisplayName, "发送快捷键与语音按键", usesSystemAppProtectionOverride ? "" : "Privacy_Accessibility"),
    ("屏幕录制", "实时放大", "Privacy_ScreenCapture"),
    ("蓝牙", "连接小米遥控器并接收语音", "Privacy_Bluetooth"),
]

/// Everything the panel can ask the controller to do. The panel owns no app
/// state, so every control reads and writes through this.
protocol ControlPanelDelegate: AnyObject {
    func panelCycleChanged(slot: Int, enabled: Bool)
    func panelRadiusChanged(_ radius: Double)
    func panelShadeChanged(_ shade: Double)
    func panelZoomChanged(_ zoom: Double)
    func panelLaserSizeChanged(_ size: Double)
    func panelBoxBorderChanged(_ width: Double)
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
    func panelSpotlightEnabledChanged(_ enabled: Bool)
    func panelXiaomiEnabledChanged(_ enabled: Bool)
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

private func spotlightDeviceIcon() -> NSImage? {
    if let url = Bundle.module.url(forResource: "Spotlight-remote-photo", withExtension: "png"),
       let image = NSImage(contentsOf: url) {
        return image
    }
    if let icon = NSImage(named: NSImage.applicationIconName), icon.isValid {
        return icon
    }
    return NSImage(systemSymbolName: "light.max", accessibilityDescription: "Spotlight")
}

private func xiaomiDeviceIcon() -> NSImage? {
    if let url = Bundle.module.url(forResource: "RC001-remote-photo", withExtension: "png"),
       let image = NSImage(contentsOf: url) {
        return image
    }
    return NSImage(systemSymbolName: "av.remote", accessibilityDescription: "小米遥控器")
        ?? NSImage(systemSymbolName: "light.max", accessibilityDescription: "小米遥控器")
}

private final class DeviceIconView: NSImageView {
    override var intrinsicContentSize: NSSize { NSSize(width: 28.0, height: 28.0) }
}

/// Compact header card with a device picture, short state and a tooltip that
/// carries the full diagnostics.
private final class DeviceStatusCard: NSView {
    private let iconView = DeviceIconView()
    private let nameLabel: NSTextField
    private let dot = panelLabel("●")
    private let statusLabel = panelLabel("")
    private var statusColor: NSColor = .secondaryLabelColor
    private var baseTooltip = ""
    var onClick: (() -> Void)? {
        didSet { refreshTooltip() }
    }

    init(name: String, image: NSImage?, iconBackground: NSColor) {
        nameLabel = panelLabel(name)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 216.0).isActive = true
        wantsLayer = true
        layer?.cornerRadius = 8.0
        layer?.borderWidth = 1.0
        layer?.masksToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityHelp("点击切换开启或关闭")

        iconView.image = image
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.imageAlignment = .alignCenter
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = 6.0
        iconView.layer?.masksToBounds = true
        iconView.layer?.backgroundColor = iconBackground.cgColor
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.widthAnchor.constraint(equalToConstant: 28.0).isActive = true
        iconView.heightAnchor.constraint(equalToConstant: 28.0).isActive = true

        nameLabel.font = NSFont.boldSystemFont(ofSize: 12.0)
        nameLabel.lineBreakMode = .byTruncatingTail
        statusLabel.font = NSFont.systemFont(ofSize: 11.0)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 156.0).isActive = true

        let statusRow = NSStackView(views: [dot, statusLabel])
        statusRow.orientation = .horizontal
        statusRow.alignment = .centerY
        statusRow.spacing = 4.0
        statusRow.translatesAutoresizingMaskIntoConstraints = false
        let textStack = NSStackView(views: [nameLabel, statusRow])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2.0
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [iconView, textStack])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8.0
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8.0),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8.0),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 6.0),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6.0),
        ])
        addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(handleClick)))
        applyCardStyle()
    }

    @objc private func handleClick() {
        onClick?()
    }

    override func accessibilityPerformPress() -> Bool {
        guard let onClick else { return false }
        onClick()
        return true
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if onClick != nil {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    private func refreshTooltip() {
        let text = onClick == nil ? baseTooltip : baseTooltip + "\n点击切换开启/关闭"
        toolTip = text
        iconView.toolTip = text
        nameLabel.toolTip = text
        statusLabel.toolTip = text
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyCardStyle()
    }

    private func applyCardStyle() {
        let color = statusColor
        let highlighted = color != .secondaryLabelColor && color != .labelColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if highlighted {
                layer?.backgroundColor = color.withAlphaComponent(0.14).cgColor
                layer?.borderColor = color.withAlphaComponent(0.45).cgColor
            } else {
                layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.55).cgColor
                layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func set(color: NSColor, shortText: String, tooltip: String) {
        statusColor = color
        dot.textColor = color
        statusLabel.textColor = (color == .secondaryLabelColor || color == .labelColor) ? .secondaryLabelColor : color
        applyCardStyle()
        statusLabel.stringValue = shortText
        baseTooltip = tooltip
        refreshTooltip()
        setAccessibilityLabel("\(nameLabel.stringValue)：\(shortText)")
    }
}

/// Native AppKit control panel with persistent device status and three settings pages.
final class ControlPanel: NSObject {
    weak var delegate: ControlPanelDelegate?
    let window: NSWindow

    private let spotlightCard = DeviceStatusCard(
        name: "Spotlight",
        image: spotlightDeviceIcon(),
        iconBackground: .clear
    )
    private let xiaomiCard = DeviceStatusCard(
        name: "小米遥控器",
        image: xiaomiDeviceIcon(),
        iconBackground: .white
    )
    private let effectSegment: NSSegmentedControl
    private let messageLabel: NSTextField
    private var cycleButtons: [NSButton] = []
    private let radiusCaption = panelLabel("光圈半径")
    private let radiusSlider: NSSlider
    private let shadeSlider: NSSlider
    private let zoomPopup: NSPopUpButton
    private let laserSizeSlider: NSSlider
    private let laserSizeValueLabel = panelLabel("")
    private let boxBorderSlider: NSSlider
    private let boxBorderValueLabel = panelLabel("")
    private let effectHintLabel = panelSecondary("")
    private var radiusRow: NSStackView!
    private var shadeRow: NSStackView!
    private var zoomRow: NSStackView!
    private var laserSizeRow: NSStackView!
    private var boxBorderRow: NSStackView!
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
    private let spotlightEnabledCheckbox = NSButton(checkboxWithTitle: "启用 Spotlight", target: nil, action: nil)
    private let xiaomiEnabledCheckbox = NSButton(checkboxWithTitle: "启用小米遥控器", target: nil, action: nil)
    private let xiaomiPanel: XiaomiPanelView
    private let voicePanel: VoicePanelView
    private let tabView = NSTabView()
    private var spotlightTabItem: NSTabViewItem?
    private var xiaomiTabItem: NSTabViewItem?
    private var systemTabItem: NSTabViewItem?

    /// Custom percentage shown by the slider, kept while switching presets.
    private var customPercent: Int
    private var speedWork: DispatchWorkItem?

    init(settings: Settings,
         xiaomi: XiaomiRemoteSettings = .defaultSettings,
         voice: VoiceInputSettings = .defaultSettings,
         xiaomiDelegate: XiaomiPanelDelegate? = nil,
         voiceDelegate: VoicePanelDelegate? = nil) {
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
        laserSizeSlider = NSSlider(
            value: clampLaserSize(settings.laserSize),
            minValue: MIN_LASER_SIZE,
            maxValue: MAX_LASER_SIZE,
            target: nil,
            action: nil
        )
        laserSizeSlider.isContinuous = true
        laserSizeSlider.translatesAutoresizingMaskIntoConstraints = false
        laserSizeSlider.widthAnchor.constraint(equalToConstant: 140.0).isActive = true
        boxBorderSlider = NSSlider(
            value: clampBoxBorder(settings.boxBorder),
            minValue: MIN_BOX_BORDER,
            maxValue: MAX_BOX_BORDER,
            target: nil,
            action: nil
        )
        boxBorderSlider.isContinuous = true
        boxBorderSlider.translatesAutoresizingMaskIntoConstraints = false
        boxBorderSlider.widthAnchor.constraint(equalToConstant: 140.0).isActive = true
        for label in [laserSizeValueLabel, boxBorderValueLabel] {
            label.font = NSFont.monospacedDigitSystemFont(ofSize: 12.0, weight: .regular)
            label.alignment = .right
            label.translatesAutoresizingMaskIntoConstraints = false
            label.widthAnchor.constraint(equalToConstant: 44.0).isActive = true
        }
        effectHintLabel.lineBreakMode = .byTruncatingTail
        effectHintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        speedSegment = NSSegmentedControl(
            labels: ["25%", "50%", "75%", "原速 100%", "自定义"],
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

        speedReadbackLabel = panelSecondary("连接 Spotlight 后生效")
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
        self.xiaomiPanel = XiaomiPanelView(settings: xiaomi, delegate: xiaomiDelegate)
        self.voicePanel = VoicePanelView(settings: voice, delegate: voiceDelegate)

        super.init()

        spotlightCard.onClick = { [weak self] in
            self?.toggleSpotlightFromCard()
        }
        xiaomiCard.onClick = { [weak self] in
            self?.toggleXiaomiFromCard()
        }
        xiaomiPanel.setVoiceKeyDisplayName(voice.voiceKeyDisplayName)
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
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.autoresizingMask = [.width, .height]
        scroll.documentView = container
        container.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            container.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
        ])
        return scroll
    }

    private func build(settings: Settings) {
        // Compact device header with pictures and short states; full
        // diagnostics stay in the tooltip and message line.
        let headerRow = NSStackView(views: [spotlightCard, xiaomiCard])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8.0
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerRow.widthAnchor.constraint(equalToConstant: PANEL_CONTENT_WIDTH).isActive = true
        let headerViews: [NSView] = [headerRow, messageLabel]

        // In Spotlight: presentation effects, pointer settings and timers.
        var effectsViews: [NSView] = []
        effectsViews.append(panelHeading("演示效果"))
        effectSegment.target = self
        effectSegment.action = #selector(effectSelected(_:))
        effectsViews.append(
            row(
                leading: [caption("当前特效"), effectSegment],
                trailing: [button("立即隐藏", action: #selector(hideRequested(_:)))]
            )
        )
        radiusSlider.target = self
        radiusSlider.action = #selector(radiusChanged(_:))
        radiusRow = row(leading: [radiusCaption, radiusSlider])
        effectsViews.append(radiusRow)

        shadeSlider.target = self
        shadeSlider.action = #selector(shadeChanged(_:))
        shadeRow = row(leading: [caption("背景遮罩"), shadeSlider])
        effectsViews.append(shadeRow)

        let zoomIndex = ZOOM_LEVELS.firstIndex(of: settings.zoom) ?? 1
        zoomPopup.selectItem(at: zoomIndex)
        zoomPopup.target = self
        zoomPopup.action = #selector(zoomChanged(_:))
        zoomRow = row(leading: [caption("放大倍数"), zoomPopup])
        effectsViews.append(zoomRow)

        laserSizeSlider.target = self
        laserSizeSlider.action = #selector(laserSizeChanged(_:))
        laserSizeRow = row(leading: [caption("光点大小"), laserSizeSlider, laserSizeValueLabel])
        effectsViews.append(laserSizeRow)

        boxBorderSlider.target = self
        boxBorderSlider.action = #selector(boxBorderChanged(_:))
        boxBorderRow = row(leading: [caption("边框粗细"), boxBorderSlider, boxBorderValueLabel])
        effectsViews.append(boxBorderRow)

        effectsViews.append(
            row(
                leading: [effectHintLabel],
                trailing: [button("预览当前特效", action: #selector(previewRequested(_:)))]
            )
        )
        effectsViews.append(panelSecondary("⌃⌥⌘H 随时立即隐藏，停留特效也可按 Esc 取消。"))

        // Spotlight: presenter and pointer speed.
        var remoteViews: [NSView] = [
            panelHeading("Spotlight 翻页器"),
            panelSecondary("Logitech Spotlight · 指针速度与长按翻页行为"),
            panelHeading("指针速度"),
        ]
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
        remoteViews.append(panelHeading("Spotlight 按键"))
        var cycleRow: [NSView] = [caption("双击顶键切换")]
        for (slot, effect) in EFFECTS.enumerated() {
            let control = checkbox(effectName(effect), action: #selector(cycleChanged(_:)), tag: slot)
            cycleButtons.append(control)
            cycleRow.append(control)
        }
        remoteViews.append(row(leading: cycleRow))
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

        // Spotlight: presentation timer and classroom countdown.
        var controlsViews: [NSView] = []
        controlsViews.append(row(leading: [panelHeading("演讲计时")], trailing: [elapsedLabel]))
        for slot in 0..<MAX_TIMERS {
            let field = NSTextField(string: "")
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: 56.0).isActive = true
            field.alignment = .right
            timerFields.append(field)
            let hint = panelSecondary(slot == 0 ? "到点 Spotlight 振动；留空表示不用" : "")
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

        // System: device features, permissions, updates and about.
        var systemViews: [NSView] = []
        systemViews.append(panelHeading("设备功能"))
        spotlightEnabledCheckbox.target = self
        spotlightEnabledCheckbox.action = #selector(spotlightEnabledChanged(_:))
        xiaomiEnabledCheckbox.target = self
        xiaomiEnabledCheckbox.action = #selector(xiaomiEnabledChanged(_:))
        systemViews.append(row(leading: [spotlightEnabledCheckbox]))
        systemViews.append(row(leading: [panelSecondary("关闭后停止后台连接与重试，并释放 Spotlight 设备控制。")]))
        systemViews.append(row(leading: [xiaomiEnabledCheckbox]))
        systemViews.append(row(leading: [panelSecondary("关闭后停止 HID 监听与蓝牙语音连接，并恢复原生按键。")]))
        systemViews.append(separator())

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

        tabView.tabViewType = .topTabsBezelBorder
        tabView.translatesAutoresizingMaskIntoConstraints = false

        var spotlightViews = remoteViews
        spotlightViews.append(separator())
        spotlightViews.append(contentsOf: effectsViews)
        spotlightViews.append(separator())
        spotlightViews.append(contentsOf: controlsViews)

        let tabSpecs: [(id: String, label: String, views: [NSView])] = [
            ("spotlight", "Spotlight", spotlightViews),
            ("xiaomi", "小米遥控器", [xiaomiPanel, separator(), voicePanel]),
            ("system", "系统", systemViews),
        ]
        for spec in tabSpecs {
            let item = NSTabViewItem(identifier: spec.id)
            item.label = spec.label
            item.view = makeTabPage(spec.views)
            switch spec.id {
            case "spotlight": spotlightTabItem = item
            case "xiaomi": xiaomiTabItem = item
            case "system": systemTabItem = item
            default: break
            }
        }

        let root = NSStackView(views: headerViews + [tabView])
        root.orientation = .vertical
        root.alignment = .centerX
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
        let laser = clampLaserSize(settings.laserSize)
        laserSizeSlider.doubleValue = laser
        updateLaserSizeValue(laser)
        let border = clampBoxBorder(settings.boxBorder)
        boxBorderSlider.doubleValue = border
        updateBoxBorderValue(border)
        let selectedEffect: Effect = EFFECTS.indices.contains(effectSegment.selectedSegment)
            ? EFFECTS[effectSegment.selectedSegment]
            : .spotlight
        updateEffectOptions(for: selectedEffect)
        nextHoldPopup().selectItem(at: HoldAction.all.firstIndex(of: settings.nextHold) ?? 0)
        backHoldPopup().selectItem(at: HoldAction.all.firstIndex(of: settings.backHold) ?? 0)
        reminderPopup.selectItem(at: ScreenReminder.all.firstIndex(of: settings.screenReminder) ?? 1)
        updatePopup.selectItem(at: UpdateCheck.all.firstIndex(of: settings.updateCheck) ?? 2)
        for (slot, field) in timerFields.enumerated() where slot < settings.timers.count {
            field.stringValue = settings.timers[slot].map { String($0) } ?? ""
        }

        spotlightEnabledCheckbox.state = settings.spotlightEnabled ? .on : .off
        xiaomiEnabledCheckbox.state = settings.xiaomiEnabled ? .on : .off
        updateDeviceFeatureAvailability()
        updateDeviceFeatureTabs()

        let preset = settings.effectivePointerSpeedPreset
        let percent = preset.percent
        customPercent = clampSpeedPercent(settings.pointerSpeedCustom)
        if case .custom = preset {
            customPercent = clampSpeedPercent(percent)
        }
        speedSlider.doubleValue = Double(customPercent)
        speedSegment.selectedSegment = ControlPanelSpeed.segmentIndex(for: preset)
        updateSpeedValue(customPercent)
        window.title = orangeBeamAppName()
    }

    // MARK: Live updates

    func show() {
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func setXiaomiModel(_ model: String?) {
        xiaomiPanel.setModel(model)
    }

    func selectTab(identifier: String) {
        let item = tabView.tabViewItems.first(where: { ($0.identifier as? String) == identifier })
            ?? tabView.tabViewItems.first(where: { ($0.identifier as? String) == "system" })
        if let item {
            tabView.selectTabViewItem(item)
        }
        show()
    }

    /// Reveals the voice controls inside the Xiaomi page. Mapping cards use
    /// this instead of jumping to a separate page.
    func selectVoiceSettings() {
        selectTab(identifier: "xiaomi")
        window.layoutIfNeeded()
        if tabView.tabViewItems.contains(where: { ($0.identifier as? String) == "xiaomi" }) {
            voicePanel.scrollToVisible(voicePanel.bounds)
        }
    }

    func setStatus(color: NSColor, text: String, shortText: String? = nil) {
        spotlightCard.set(color: color, shortText: shortText ?? text, tooltip: text)
    }

    func setXiaomiHeaderStatus(color: NSColor, text: String, shortText: String? = nil) {
        xiaomiCard.set(color: color, shortText: shortText ?? text, tooltip: text)
    }

    func setEffect(_ effect: Effect) {
        if let index = EFFECTS.firstIndex(of: effect) {
            if effectSegment.selectedSegment != index {
                effectSegment.selectedSegment = index
            }
            updateEffectOptions(for: effect)
        }
    }

    private func updateEffectOptions(for effect: Effect) {
        radiusCaption.stringValue = effect == .magnify ? "镜头半径" : "光圈半径"
        radiusRow.isHidden = !(effect == .spotlight || effect == .magnify)
        shadeRow.isHidden = !(effect == .spotlight || effect == .magnify || effect == .box)
        zoomRow.isHidden = effect != .magnify
        laserSizeRow.isHidden = effect != .laser
        boxBorderRow.isHidden = effect != .box
        let hint: String
        switch effect {
        case .spotlight:
            hint = "按住顶键移动；松开或切换后隐藏。"
        case .laser:
            hint = "按住顶键显示红色激光点。"
        case .magnify:
            hint = "按住顶键放大指针附近；需要屏幕录制权限。"
        case .box:
            hint = "第一次按住顶键定起点，第二次按住拖动拉出方框。"
        }
        effectHintLabel.stringValue = hint
        effectHintLabel.toolTip = hint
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

    func applyXiaomi(_ settings: XiaomiRemoteSettings) {
        xiaomiPanel.apply(settings: settings)
    }

    func applyVoice(_ settings: VoiceInputSettings) {
        voicePanel.apply(settings: settings)
        xiaomiPanel.setVoiceKeyDisplayName(settings.voiceKeyDisplayName)
    }

    func setVoiceKeyDisplayName(_ name: String) {
        xiaomiPanel.setVoiceKeyDisplayName(name)
    }

    func setXiaomiStatus(_ text: String) {
        xiaomiPanel.setStatus(text)
    }

    func setVoiceStatus(_ text: String) {
        voicePanel.setStatus(text)
    }

    func setVoiceDriverStatus(_ text: String, actionTitle: String?, actionEnabled: Bool) {
        voicePanel.setDriverStatus(text, actionTitle: actionTitle, actionEnabled: actionEnabled)
    }

    func setVoiceDevices(_ devices: [AudioOutputDevice], selectedUID: String?) {
        voicePanel.setDevices(devices, selectedUID: selectedUID)
    }

    func setVoiceInputSources(_ sources: [VoiceInputSource], selectedID: String?) {
        voicePanel.setInputSources(sources, selectedID: selectedID)
    }

    func setPointerReadback(_ detail: String, actual: UInt16? = nil, original: UInt16? = nil) {
        speedReadbackLabel.toolTip = detail
        guard let actual, let original, original > 0 else {
            setField(speedReadbackLabel, detail)
            return
        }
        let percent = Int((Double(actual) / Double(original) * 100).rounded())
        setField(speedReadbackLabel, actual == original ? "当前速度：100%（设备原值）" : "当前速度：\(percent)% · 断开后恢复 100%")
    }

    func setCountdown(_ state: Countdown, now: Double) {
        setButtonTitle(countdownButton, state == .idle ? "打开倒计时" : "显示倒计时")
        let label: String
        switch state {
        case .idle: label = ""
        case let .setup(minutes, _): label = "设置中 · \(minutes) 分钟"
        case .running: label = "剩余 " + CountdownLook.digits(state.remaining(now) ?? 0)
        case .paused: label = "暂停 " + CountdownLook.digits(state.remaining(now) ?? 0)
        case .overtime: label = "超时 " + CountdownLook.digits(state.overtime(now) ?? 0)
        case .finished: label = "时间到"
        }
        setField(countdownValueLabel, label)
    }

    /// Timer fields are authoritative while the panel is open, as in the
    /// reference app. Throws with the field text in the message.
    func parsedTimerMinutes() throws -> [UInt32?] {
        try timerFields.map { try parseMinutes($0.stringValue) }
    }

    // MARK: Actions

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

    @objc private func laserSizeChanged(_ sender: NSSlider) {
        let value = clampLaserSize(sender.doubleValue.rounded())
        sender.doubleValue = value
        updateLaserSizeValue(value)
        delegate?.panelLaserSizeChanged(value)
    }

    @objc private func boxBorderChanged(_ sender: NSSlider) {
        let value = clampBoxBorder(sender.doubleValue.rounded())
        sender.doubleValue = value
        updateBoxBorderValue(value)
        delegate?.panelBoxBorderChanged(value)
    }

    private func updateLaserSizeValue(_ value: Double) {
        setField(laserSizeValueLabel, "\(Int(value.rounded()))")
    }

    private func updateBoxBorderValue(_ value: Double) {
        setField(boxBorderValueLabel, "\(Int(value.rounded()))")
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

    @objc private func spotlightEnabledChanged(_ sender: NSButton) {
        updateDeviceFeatureTabs()
        delegate?.panelSpotlightEnabledChanged(sender.state == .on)
    }

    @objc private func xiaomiEnabledChanged(_ sender: NSButton) {
        updateDeviceFeatureAvailability()
        updateDeviceFeatureTabs()
        delegate?.panelXiaomiEnabledChanged(sender.state == .on)
    }

    private func toggleSpotlightFromCard() {
        let enabled = spotlightEnabledCheckbox.state != .on
        spotlightEnabledCheckbox.state = enabled ? .on : .off
        spotlightEnabledChanged(spotlightEnabledCheckbox)
    }

    private func toggleXiaomiFromCard() {
        let enabled = xiaomiEnabledCheckbox.state != .on
        xiaomiEnabledCheckbox.state = enabled ? .on : .off
        xiaomiEnabledChanged(xiaomiEnabledCheckbox)
    }

    private func updateDeviceFeatureAvailability() {
        let xiaomiOn = xiaomiEnabledCheckbox.state == .on
        xiaomiPanel.setMasterEnabled(xiaomiOn)
        voicePanel.setMasterEnabled(xiaomiOn)
    }

    /// Only enabled devices get a tab; 系统 is always present. Preserve the
    /// current selection when possible, otherwise fall back to 系统.
    private func updateDeviceFeatureTabs() {
        guard let systemTab = systemTabItem else { return }
        let selectedID = tabView.selectedTabViewItem?.identifier as? String
        let hadSelection = tabView.selectedTabViewItem != nil
        var visible: [NSTabViewItem] = []
        if spotlightEnabledCheckbox.state == .on, let spotlightTabItem { visible.append(spotlightTabItem) }
        if xiaomiEnabledCheckbox.state == .on, let xiaomiTabItem { visible.append(xiaomiTabItem) }
        visible.append(systemTab)
        let currentIDs = tabView.tabViewItems.compactMap { $0.identifier as? String }
        let visibleIDs = visible.compactMap { $0.identifier as? String }
        if currentIDs != visibleIDs {
            for item in tabView.tabViewItems {
                tabView.removeTabViewItem(item)
            }
            for item in visible {
                tabView.addTabViewItem(item)
            }
        }
        if let selectedID,
           let selected = visible.first(where: { ($0.identifier as? String) == selectedID }) {
            if tabView.selectedTabViewItem !== selected {
                tabView.selectTabViewItem(selected)
            }
        } else if hadSelection {
            if tabView.selectedTabViewItem !== systemTab {
                tabView.selectTabViewItem(systemTab)
            }
        } else if let first = visible.first {
            tabView.selectTabViewItem(first)
        }
    }

    @objc private func speedSegmentChanged(_ sender: NSSegmentedControl) {
        let index = sender.selectedSegment
        if index == ControlPanelSpeed.speedChoices.count {
            let percent = sliderPercent(speedSlider.doubleValue)
            speedSlider.doubleValue = Double(percent)
            customPercent = percent
            updateSpeedValue(percent)
            sendSpeed(.custom(percent), debounce: false)
        } else {
            // Keep the slider where the presenter left it for a later switch back.
            speedSlider.doubleValue = Double(customPercent)
            updateSpeedValue(customPercent)
            sendSpeed(ControlPanelSpeed.preset(forSegment: index, customPercent: customPercent), debounce: false)
        }
    }

    @objc private func speedSliderChanged(_ sender: NSSlider) {
        let percent = sliderPercent(sender.doubleValue)
        if sender.doubleValue != Double(percent) {
            sender.doubleValue = Double(percent)
        }
        customPercent = percent
        if speedSegment.selectedSegment != ControlPanelSpeed.speedChoices.count {
            speedSegment.selectedSegment = ControlPanelSpeed.speedChoices.count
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

}

enum ControlPanelSpeed {
    static let speedChoices: [PointerSpeedPreset] = [.slow25, .half50, .medium75, .default]

    static func segmentIndex(for preset: PointerSpeedPreset) -> Int {
        speedChoices.firstIndex(of: preset == .full100 ? .default : preset) ?? speedChoices.count
    }

    static func preset(forSegment index: Int, customPercent: Int) -> PointerSpeedPreset {
        speedChoices.indices.contains(index) ? speedChoices[index] : .custom(clampSpeedPercent(customPercent))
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
