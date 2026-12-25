import AppKit
import CoreGraphics
import Foundation
import OrangeBeamCore

/// Whether the setup panel may promise that the page keys adjust minutes.
enum AdjustHint: Equatable {
    /// Takeover asked for, device has not answered: promise nothing yet.
    case pending
    case available
    /// Refused by the device or another client; setup still runs.
    case unavailable
}

enum CountdownLook: Equatable {
    case setup(minutes: UInt32, adjust: AdjustHint)
    case running(seconds: UInt32)
    case paused(seconds: UInt32)
    case overtime(seconds: UInt32)
    case up

    var text: String {
        switch self {
        case let .setup(minutes, _):
            return "\(minutes) 分钟"
        case let .running(seconds), let .paused(seconds):
            return Self.digits(seconds)
        case let .overtime(seconds):
            return "+" + Self.digits(seconds)
        case .up:
            return "时间到"
        }
    }

    /// Second line of the setup panel; it follows whether the device accepted
    /// the takeover of the short page keys. A takeover in progress must not
    /// look like a failure, so it only promises the automatic start.
    var hint: String? {
        switch self {
        case let .setup(minutes, adjust):
            switch adjust {
            case .available:
                return "下一页 +1 分钟 · 上一页 −1 分钟 · 3 秒后开始"
            case .unavailable:
                return "无法用翻页键调整，3 秒后按 \(minutes) 分钟开始"
            case .pending:
                return "3 秒后开始"
            }
        case .paused:
            return "已暂停"
        default:
            return nil
        }
    }

    var red: Bool {
        switch self {
        case let .running(seconds), let .paused(seconds): return seconds <= 10
        case .overtime: return true
        default: return false
        }
    }

    static func digits(_ seconds: UInt32) -> String {
        String(format: "%02d:%02d", Int(seconds / 60), Int(seconds % 60))
    }
}

private final class ClockSurface: NSView {
    var onHoverChange: ((Bool) -> Void)?
    private var hoverArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { onHoverChange?(true) }
    override func mouseExited(with event: NSEvent) { onHoverChange?(false) }
}

/// Keep one audience clock at the position and size chosen by the presenter.
final class CountdownOverlay: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    var onStart: ((UInt32) -> Void)?
    var onCancel: (() -> Void)?
    var onTogglePause: (() -> Void)?
    var onRestart: (() -> Void)?
    var onAdjustMinutes: ((Int32) -> Void)?
    var countsOvertime: Bool { overtimeOption.state == .on }

    func playEndSound() {
        if soundOption.state == .on { NSSound.beep() }
    }
    let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 330),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable],
                         backing: .buffered, defer: false)
    let time = NSTextField(labelWithString: "00:00")
    let hint = NSTextField(labelWithString: "")
    let input = NSTextField(string: "")
    private let quick = NSStackView()
    private let editor = NSStackView()
    private let tools = NSStackView()
    private let options = NSStackView()
    private let soundOption = NSButton(checkboxWithTitle: "结束提示音", target: nil, action: nil)
    private let overtimeOption = NSButton(checkboxWithTitle: "超时正计时", target: nil, action: nil)
    private let pause = NSButton(title: "暂停", target: nil, action: nil)
    private let restart = NSButton(title: "重开", target: nil, action: nil)
    private let subtract = NSButton(title: "−1 分钟", target: nil, action: nil)
    private let add = NSButton(title: "+1 分钟", target: nil, action: nil)
    private let presentationPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let preferences: UserDefaults?
    private static let presetKey = "OrangeBeamClockPresets"
    private static let soundKey = "OrangeBeamClockSound"
    private static let overtimeKey = "OrangeBeamClockOvertime"
    private static let frameName = "OrangeBeamClassClock"
    private static let presentationScreenKey = "OrangeBeamPresentationScreenID"
    private static let compactSize = NSSize(width: 380, height: 150)
    private var standardFrame: NSRect?
    private var expandedFrame: NSRect?
    private var hudFrame: NSRect?
    private var compact = false
    private var active = false
    private var screenObserver: NSObjectProtocol?
    private var preferredPresentationID: UInt32?
    private var resolvedPresentationID: UInt32?
    private var resolvedPresenterID: UInt32?
    private(set) var audienceWindow: OverlayPanel?
    private var audienceView: CountdownAudienceView?
    private var auxiliaryWindows: [UInt32: (window: OverlayPanel, view: CountdownAudienceView)] = [:]
    private let stop = NSButton(title: "结束计时", target: nil, action: nil)
    private var current: CountdownLook?
    private var editing = false
    private let instruction = "输入分钟或分:秒，按回车开始"

    init(rememberFrame: Bool = true) {
        preferences = rememberFrame ? .standard : nil
        if let number = preferences?.object(forKey: Self.presentationScreenKey) as? NSNumber,
           number.uint32Value != 0 {
            preferredPresentationID = number.uint32Value
        }
        super.init()
        panel.title = "课堂倒计时"
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.contentMinSize = NSSize(width: 540, height: 270)
        panel.isMovableByWindowBackground = true
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = NSColor(srgbRed: 0.065, green: 0.085, blue: 0.12, alpha: 1)
        panel.level = overlayAboveScreenSaverLevel
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.center()
        if rememberFrame { panel.setFrameAutosaveName(Self.frameName) }
        time.alignment = .center
        time.textColor = .white
        hint.textColor = .secondaryLabelColor
        hint.alignment = .center
        input.placeholderString = "15 或 02:30"
        input.setAccessibilityLabel("倒计时时长")
        input.alignment = .center
        input.delegate = self
        input.widthAnchor.constraint(equalToConstant: 150).isActive = true
        let start = NSButton(title: "开始", target: self, action: #selector(startTimer))
        start.keyEquivalent = "\r"
        editor.addArrangedSubview(input)
        editor.addArrangedSubview(start)
        reloadPresets()
        let customize = NSButton(title: "编辑快捷时长…", target: self, action: #selector(editPresets))
        options.addArrangedSubview(customize)
        for option in [soundOption, overtimeOption] {
            option.target = self
            option.action = #selector(saveOptions)
            options.addArrangedSubview(option)
        }
        presentationPopup.target = self
        presentationPopup.action = #selector(presentationScreenChanged(_:))
        presentationPopup.toolTip = "选择投影/观众屏；演示屏全屏半透明，本机屏显示小浮窗"
        presentationPopup.translatesAutoresizingMaskIntoConstraints = false
        presentationPopup.widthAnchor.constraint(equalToConstant: 168.0).isActive = true
        options.addArrangedSubview(presentationPopup)
        soundOption.state = preferences?.bool(forKey: Self.soundKey) == true ? .on : .off
        overtimeOption.state = preferences?.bool(forKey: Self.overtimeKey) == true ? .on : .off
        for (button, action) in [(pause, #selector(togglePause)), (restart, #selector(restartTimer)),
                                 (subtract, #selector(adjustTime(_:))), (add, #selector(adjustTime(_:))),
                                 (stop, #selector(reset))] {
            button.target = self
            button.action = action
            tools.addArrangedSubview(button)
        }
        subtract.tag = -1
        add.tag = 1
        let bottom = NSStackView(views: [hint, quick, editor, options, tools])
        bottom.orientation = .vertical
        bottom.alignment = .centerX
        bottom.spacing = 10
        let content = ClockSurface(frame: panel.contentView!.bounds)
        panel.contentView = content
        content.onHoverChange = { [weak self] inside in self?.updateTools(inside: inside) }
        let doubleClick = NSClickGestureRecognizer(target: self, action: #selector(toggleScreenSize))
        doubleClick.numberOfClicksRequired = 2
        time.addGestureRecognizer(doubleClick)
        for view in [time, bottom] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        let center = time.centerYAnchor.constraint(equalTo: content.centerYAnchor, constant: -50)
        timeCenter = center
        NSLayoutConstraint.activate([
            bottom.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            bottom.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -22),
            time.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            center
        ])
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.screenConfigurationChanged()
        }
        refreshScreenLayout(showWindows: false)
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }

    private var timeCenter: NSLayoutConstraint?

    func windowDidResize(_ notification: Notification) { fitDigits() }

    func windowDidMove(_ notification: Notification) {
        if compact && standardFrame == nil {
            hudFrame = panel.frame
        }
    }

    private func fitDigits() {
        guard let size = panel.contentView?.bounds.size else { return }
        let footer: CGFloat = compact ? 48 : (editing ? 143 : 78)
        timeCenter?.constant = -footer / 2
        let sample = NSFont.monospacedDigitSystemFont(ofSize: 100, weight: .semibold)
        let width = (time.stringValue as NSString).size(withAttributes: [.font: sample]).width
        let fontSize = min((size.width - 40) * 100 / max(width, 1), (size.height - footer - 24) / 1.35)
        time.font = .monospacedDigitSystemFont(ofSize: max(14, fontSize.rounded(.down)), weight: .semibold)
    }

    // MARK: Screen roles

    private var screenSpecs: [CountdownScreenSpec] {
        NSScreen.screens.enumerated().map { index, screen in
            CountdownScreenSpec(
                id: screenDisplayID(screen),
                name: screen.localizedName,
                frame: screen.frame,
                isPrimary: index == 0
            )
        }
    }

    private func screen(withID id: UInt32?) -> NSScreen? {
        guard let id else { return nil }
        return NSScreen.screens.first(where: { screenDisplayID($0) == id })
    }

    private func presenterScreen() -> NSScreen {
        screen(withID: resolvedPresenterID)
            ?? NSScreen.screens.first
            ?? NSScreen.main
            ?? NSScreen.screens[0]
    }

    private func refreshPresentationPopup(_ specs: [CountdownScreenSpec]) {
        presentationPopup.removeAllItems()
        presentationPopup.addItem(withTitle: "演示屏幕：自动")
        presentationPopup.lastItem?.representedObject = NSNumber(value: UInt32(0))
        if specs.count <= 1 {
            presentationPopup.isEnabled = false
            presentationPopup.selectItem(at: 0)
            return
        }
        presentationPopup.isEnabled = true
        for spec in specs {
            presentationPopup.addItem(withTitle: "演示屏幕：\(spec.name)")
            presentationPopup.lastItem?.representedObject = NSNumber(value: spec.id)
        }
        let preferred = preferredPresentationID ?? 0
        if let index = (0..<presentationPopup.numberOfItems).first(where: {
            (presentationPopup.item(at: $0)?.representedObject as? NSNumber)?.uint32Value == preferred
        }) {
            presentationPopup.selectItem(at: index)
        } else {
            presentationPopup.selectItem(at: 0)
        }
    }

    private func refreshScreenLayout(showWindows: Bool = true) {
        let specs = screenSpecs
        refreshPresentationPopup(specs)
        applyScreenLayout(specs, showWindows: showWindows)
    }

    /// Applies a screen layout; tests supply synthetic specs to exercise the
    /// multi-display window roles without extra physical monitors.
    func applyScreenLayout(_ specs: [CountdownScreenSpec], showWindows: Bool = true) {
        let presentation = CountdownScreenLayout.presentationScreenID(
            specs: specs,
            preferredID: preferredPresentationID
        )
        let presenter = CountdownScreenLayout.presenterScreenID(specs: specs, presentationID: presentation)
        resolvedPresentationID = presentation
        resolvedPresenterID = presenter
        clampPresenterWindowToPresenterScreen()
        guard showWindows && active else {
            if !active { hideScreenWindows() }
            return
        }
        ensureScreenWindows(specs: specs)
        syncAudienceContent()
    }

    var auxiliaryWindowCount: Int { auxiliaryWindows.count }

    private func clampPresenterWindowToPresenterScreen() {
        let screen = presenterScreen()
        let visible = screen.visibleFrame
        let frame = panel.frame
        if !frame.intersects(visible) {
            let size = compact ? Self.compactSize : NSSize(width: 580, height: 330)
            let centered = NSRect(
                x: visible.midX - size.width / 2,
                y: visible.midY - size.height / 2,
                width: size.width,
                height: size.height
            )
            panel.setFrame(constrain(centered, to: visible), display: true)
        } else if compact && standardFrame == nil {
            hudFrame = constrain(frame, to: visible)
        }
    }

    private func constrain(_ frame: NSRect, to visible: NSRect) -> NSRect {
        var result = frame
        result.size.width = min(result.size.width, visible.width)
        result.size.height = min(result.size.height, visible.height)
        result.origin.x = min(max(result.origin.x, visible.minX), visible.maxX - result.size.width)
        result.origin.y = min(max(result.origin.y, visible.minY), visible.maxY - result.size.height)
        return result
    }

    private func defaultHUDFrame() -> NSRect {
        let visible = presenterScreen().visibleFrame
        let size = Self.compactSize
        return NSRect(
            x: visible.maxX - size.width - 24,
            y: visible.maxY - size.height - 24,
            width: size.width,
            height: size.height
        )
    }

    @objc private func presentationScreenChanged(_ sender: NSPopUpButton) {
        let id = (sender.selectedItem?.representedObject as? NSNumber)?.uint32Value ?? 0
        preferredPresentationID = id == 0 ? nil : id
        if let preferences {
            if id == 0 {
                preferences.removeObject(forKey: Self.presentationScreenKey)
            } else {
                preferences.set(Int(id), forKey: Self.presentationScreenKey)
            }
        }
        refreshScreenLayout()
    }

    private func screenConfigurationChanged() {
        refreshScreenLayout()
    }

    private func makeCountdownWindow(compact: Bool) -> (OverlayPanel, CountdownAudienceView) {
        let window = OverlayPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = compact
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.level = overlayAboveScreenSaverLevel
        window.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle,
        ]
        window.animationBehavior = .none
        window.title = "课堂倒计时"
        let view = CountdownAudienceView(compact: compact)
        window.contentView = view
        return (window, view)
    }

    private func ensureScreenWindows(specs: [CountdownScreenSpec]? = nil) {
        guard active else { return }
        let specs = specs ?? screenSpecs
        if let presentationID = resolvedPresentationID,
           let spec = specs.first(where: { $0.id == presentationID }) {
            if audienceWindow == nil {
                let pair = makeCountdownWindow(compact: false)
                audienceWindow = pair.0
                audienceView = pair.1
            }
            audienceWindow?.setFrame(spec.frame, display: true)
            audienceWindow?.orderFrontRegardless()
            audienceWindow?.contentView?.layoutSubtreeIfNeeded()
        } else {
            audienceWindow?.orderOut(nil)
        }

        let auxiliaryIDs = CountdownScreenLayout.auxiliaryScreenIDs(
            specs: specs,
            presentationID: resolvedPresentationID,
            presenterID: resolvedPresenterID
        )
        for id in Array(auxiliaryWindows.keys) where !auxiliaryIDs.contains(id) {
            if let pair = auxiliaryWindows.removeValue(forKey: id) {
                pair.window.orderOut(nil)
                pair.window.close()
            }
        }
        for id in auxiliaryIDs {
            guard let spec = specs.first(where: { $0.id == id }) else { continue }
            let pair: (window: OverlayPanel, view: CountdownAudienceView)
            if let existing = auxiliaryWindows[id] {
                pair = existing
            } else {
                pair = makeCountdownWindow(compact: true)
                auxiliaryWindows[id] = pair
            }
            let size = NSSize(width: 280, height: 112)
            let frame = NSRect(
                x: spec.frame.midX - size.width / 2,
                y: spec.frame.maxY - size.height - 48,
                width: size.width,
                height: size.height
            )
            pair.window.setFrame(frame, display: true)
            pair.window.orderFrontRegardless()
            pair.view.layoutSubtreeIfNeeded()
        }
    }

    private func hideScreenWindows() {
        audienceWindow?.orderOut(nil)
        for pair in auxiliaryWindows.values {
            pair.window.orderOut(nil)
        }
    }

    private func syncAudienceContent() {
        guard active else {
            hideScreenWindows()
            return
        }
        if resolvedPresentationID != nil && audienceWindow == nil {
            ensureScreenWindows()
        }
        let red = time.textColor == .systemRed
        let setup: Bool
        if editing {
            setup = true
        } else if case .setup? = current {
            setup = true
        } else {
            setup = false
        }
        let subtitle: String?
        if editing {
            subtitle = hint.isHidden ? nil : hint.stringValue
        } else if let current {
            subtitle = current.hint
        } else {
            subtitle = nil
        }
        let audienceAlpha: CGFloat = setup ? 0.38 : (red ? 0.55 : 0.50)
        audienceView?.apply(
            text: time.stringValue,
            subtitle: subtitle,
            red: red,
            alpha: audienceAlpha
        )
        audienceView?.layoutSubtreeIfNeeded()
        for pair in auxiliaryWindows.values {
            pair.view.apply(text: time.stringValue, subtitle: subtitle, red: red, alpha: 0.78)
            pair.view.layoutSubtreeIfNeeded()
        }
    }

    // MARK: Compact presenter HUD

    private func enterCompactMode() {
        guard !compact else { return }
        if standardFrame != nil { restoreWindowFrame() }
        expandedFrame = panel.frame
        compact = true
        panel.setFrameAutosaveName("")
        panel.styleMask.insert(.fullSizeContentView)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.titlebarSeparatorStyle = .none
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(button)?.isHidden = true
        }
        panel.contentMinSize = NSSize(width: 300, height: 120)
        hint.isHidden = true
        tools.isHidden = true
        let target = hudFrame ?? defaultHUDFrame()
        panel.setFrame(constrain(target, to: presenterScreen().visibleFrame), display: true)
        panel.layoutIfNeeded()
        fitDigits()
        updateTools()
    }

    private func enterExpandedMode() {
        guard compact else { return }
        if standardFrame != nil { restoreWindowFrame() }
        hudFrame = panel.frame
        compact = false
        panel.styleMask.remove(.fullSizeContentView)
        panel.titleVisibility = .visible
        panel.titlebarAppearsTransparent = false
        panel.titlebarSeparatorStyle = .automatic
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(button)?.isHidden = false
        }
        panel.contentMinSize = NSSize(width: 540, height: 270)
        if let frame = expandedFrame {
            panel.setFrame(constrain(frame, to: presenterScreen().visibleFrame), display: true)
            expandedFrame = nil
        }
        if preferences != nil { panel.setFrameAutosaveName(Self.frameName) }
        panel.layoutIfNeeded()
        fitDigits()
    }

    func open(minutes: UInt32, seconds: UInt32? = nil) {
        active = true
        if current == nil && !editing {
            input.stringValue = seconds.map(CountdownLook.digits) ?? String(minutes)
            showEditor()
        }
        refreshScreenLayout()
        if panel.isMiniaturized { panel.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        if editing { input.selectText(nil) }
        syncAudienceContent()
    }

    private func showEditor() {
        enterExpandedMode()
        editing = true
        current = nil
        tools.isHidden = true
        options.isHidden = false
        editor.isHidden = false
        quick.isHidden = false
        hint.isHidden = false
        hint.stringValue = instruction
        time.textColor = .white
        preview()
        fitDigits()
        syncAudienceContent()
    }

    func controlTextDidChange(_ obj: Notification) { preview() }

    private func preview() {
        let seconds = Countdown.parseDuration(input.stringValue)
        time.stringValue = CountdownLook.running(seconds: seconds ?? 0).text
        hint.stringValue = seconds == nil ? "请输入 1–99 分钟，或 00:01–99:59" : instruction
        fitDigits()
        syncAudienceContent()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard command == #selector(NSResponder.insertNewline(_:)) else { return false }
        startTimer()
        return true
    }

    @objc private func startTimer() {
        guard editing, let seconds = Countdown.parseDuration(input.stringValue) else {
            preview()
            NSSound.beep()
            return
        }
        panel.makeFirstResponder(nil)
        onStart?(seconds)
    }

    private var presetDurations: [UInt32] = []

    private func reloadPresets() {
        presetDurations = preferences?.string(forKey: Self.presetKey).flatMap(Countdown.parsePresets)
            ?? [60, 180, 300, 600, 900, 1200]
        renderPresets()
    }

    private func renderPresets() {
        for button in quick.arrangedSubviews { button.removeFromSuperview() }
        for seconds in presetDurations {
            let button = NSButton(title: CountdownLook.digits(seconds), target: self, action: #selector(preset(_:)))
            button.tag = Int(seconds)
            quick.addArrangedSubview(button)
        }
    }

    @objc private func editPresets() {
        let alert = NSAlert()
        alert.messageText = "编辑快捷时长"
        alert.informativeText = "输入 1–6 个不同的时长（分钟或分:秒），用逗号隔开。"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 285, height: 24))
        field.stringValue = presetDurations.map(CountdownLook.digits).joined(separator: ", ")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: panel) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            guard let values = Countdown.parsePresets(field.stringValue) else {
                self.hint.stringValue = "快捷时长需为 1–6 个不同的有效时长"
                return
            }
            self.presetDurations = values
            self.preferences?.set(field.stringValue, forKey: Self.presetKey)
            self.renderPresets()
            self.preview()
        }
    }

    @objc private func saveOptions() {
        preferences?.set(soundOption.state == .on, forKey: Self.soundKey)
        preferences?.set(countsOvertime, forKey: Self.overtimeKey)
    }

    @objc private func preset(_ sender: NSButton) {
        panel.makeFirstResponder(nil)
        input.stringValue = CountdownLook.digits(UInt32(sender.tag))
        startTimer()
    }

    @objc private func togglePause() { onTogglePause?() }
    @objc private func restartTimer() { onRestart?() }
    @objc private func adjustTime(_ sender: NSButton) { onAdjustMinutes?(Int32(sender.tag)) }

    @objc private func toggleScreenSize() {
        if standardFrame != nil {
            restoreWindowFrame()
        } else {
            let screen = compact ? presenterScreen() : (panel.screen ?? presenterScreen())
            standardFrame = panel.frame
            if compact { hudFrame = panel.frame }
            panel.setFrameAutosaveName("")
            panel.setFrame(screen.frame, display: true)
            if compact { panel.styleMask.insert(.fullSizeContentView) }
        }
        fitDigits()
        updateTools()
    }

    private func restoreWindowFrame() {
        guard let frame = standardFrame else { return }
        standardFrame = nil
        panel.setFrame(frame, display: true)
        if compact {
            hudFrame = frame
        } else if preferences != nil {
            panel.setFrameAutosaveName(Self.frameName)
        }
        fitDigits()
    }

    func updateTools(inside: Bool? = nil) {
        let pointerInside = panel.frame.contains(NSEvent.mouseLocation)
        if case .setup? = current {
            tools.isHidden = false
        } else {
            tools.isHidden = current == nil || !(inside ?? pointerInside)
        }
    }

    @objc private func reset() {
        onCancel?()
        active = true
        showEditor()
        refreshScreenLayout()
        panel.makeKeyAndOrderFront(nil)
        input.selectText(nil)
    }

    func windowWillClose(_ notification: Notification) {
        restoreWindowFrame()
        if current != nil { onCancel?() }
        active = false
        hideScreenWindows()
        editing = false
        current = nil
        enterExpandedMode()
    }

    func update(state: Countdown, now: Double, adjust: AdjustHint = .pending) {
        switch state {
        case .idle: if current != nil { hide() }
        case let .setup(minutes, _):
            input.stringValue = String(minutes)
            render(.setup(minutes: minutes, adjust: adjust))
        case .running: render(.running(seconds: state.remaining(now) ?? 0))
        case .paused: render(.paused(seconds: state.remaining(now) ?? 0))
        case .overtime: render(.overtime(seconds: state.overtime(now) ?? 0))
        case .finished: render(.up)
        }
    }

    func render(_ look: CountdownLook) {
        guard current != look else { return }
        let wasIdle = current == nil
        current = look
        active = true
        editing = false
        if case .setup = look {
            enterExpandedMode()
        } else {
            enterCompactMode()
        }
        editor.isHidden = true
        quick.isHidden = true
        options.isHidden = true
        let canAdjust: Bool
        switch look {
        case .paused:
            pause.title = "继续"
            canAdjust = true
        case .running:
            pause.title = "暂停"
            canAdjust = true
        default:
            canAdjust = false
        }
        pause.isHidden = !canAdjust
        subtract.isHidden = !canAdjust
        add.isHidden = !canAdjust
        if case .setup = look {
            restart.isHidden = true
        } else {
            restart.isHidden = false
        }
        time.stringValue = look.text
        time.textColor = look.red ? .systemRed : .white
        hint.stringValue = look.hint ?? ""
        hint.isHidden = look.hint == nil || compact
        fitDigits()
        if wasIdle && !panel.isVisible { panel.orderFrontRegardless() }
        if audienceWindow == nil, resolvedPresentationID != nil { ensureScreenWindows() }
        updateTools()
        syncAudienceContent()
    }

    func hide() {
        editing = false
        current = nil
        active = false
        restoreWindowFrame()
        panel.orderOut(nil)
        hideScreenWindows()
        enterExpandedMode()
        hint.isHidden = true
    }

    func retire() {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        restoreWindowFrame()
        hideScreenWindows()
        audienceWindow?.close()
        audienceWindow = nil
        audienceView = nil
        for pair in auxiliaryWindows.values {
            pair.window.close()
        }
        auxiliaryWindows.removeAll()
        panel.delegate = nil
        panel.close()
    }
}
