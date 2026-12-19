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
    private let preferences: UserDefaults?
    private static let presetKey = "OrangeBeamClockPresets"
    private static let soundKey = "OrangeBeamClockSound"
    private static let overtimeKey = "OrangeBeamClockOvertime"
    private static let frameName = "OrangeBeamClassClock"
    private var standardFrame: NSRect?
    private let stop = NSButton(title: "结束计时", target: nil, action: nil)
    private var current: CountdownLook?
    private var editing = false
    private let instruction = "输入分钟或分:秒，按回车开始"

    init(rememberFrame: Bool = true) {
        preferences = rememberFrame ? .standard : nil
        super.init()
        panel.title = "课堂倒计时"
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.contentMinSize = NSSize(width: 480, height: 270)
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
    }

    private var timeCenter: NSLayoutConstraint?

    func windowDidResize(_ notification: Notification) { fitDigits() }

    private func fitDigits() {
        guard let size = panel.contentView?.bounds.size else { return }
        let footer: CGFloat = editing ? 143 : 78
        timeCenter?.constant = -footer / 2
        let sample = NSFont.monospacedDigitSystemFont(ofSize: 100, weight: .semibold)
        let width = (time.stringValue as NSString).size(withAttributes: [.font: sample]).width
        let fontSize = min((size.width - 40) * 100 / max(width, 1), (size.height - footer - 24) / 1.35)
        time.font = .monospacedDigitSystemFont(ofSize: max(14, fontSize.rounded(.down)), weight: .semibold)
    }

    func open(minutes: UInt32, seconds: UInt32? = nil) {
        if current == nil && !editing {
            input.stringValue = seconds.map(CountdownLook.digits) ?? String(minutes)
            showEditor()
        }
        if panel.isMiniaturized { panel.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        if editing { input.selectText(nil) }
    }

    private func showEditor() {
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
    }

    func controlTextDidChange(_ obj: Notification) { preview() }

    private func preview() {
        let seconds = Countdown.parseDuration(input.stringValue)
        time.stringValue = CountdownLook.running(seconds: seconds ?? 0).text
        hint.stringValue = seconds == nil ? "请输入 1–99 分钟，或 00:01–99:59" : instruction
        fitDigits()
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
        } else if let screen = panel.screen ?? NSScreen.main {
            standardFrame = panel.frame
            panel.setFrameAutosaveName("")
            panel.setFrame(screen.frame, display: true)
        }
        updateTools()
    }

    private func restoreWindowFrame() {
        guard let frame = standardFrame else { return }
        standardFrame = nil
        panel.setFrame(frame, display: true)
        if preferences != nil { panel.setFrameAutosaveName(Self.frameName) }
    }

    private func updateTools(inside: Bool? = nil) {
        let pointerInside = panel.frame.contains(NSEvent.mouseLocation)
        if case .setup? = current {
            tools.isHidden = false
        } else {
            tools.isHidden = current == nil || !(inside ?? pointerInside)
        }
    }

    @objc private func reset() {
        onCancel?()
        showEditor()
        panel.makeKeyAndOrderFront(nil)
        input.selectText(nil)
    }

    func windowWillClose(_ notification: Notification) {
        restoreWindowFrame()
        if current != nil { onCancel?() }
        editing = false
        current = nil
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
        editing = false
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
        hint.isHidden = look.hint == nil
        fitDigits()
        if wasIdle && !panel.isVisible { panel.orderFrontRegardless() }
        updateTools()
    }

    func hide() {
        editing = false
        current = nil
        restoreWindowFrame()
        panel.orderOut(nil)
    }

    func retire() {
        restoreWindowFrame()
        panel.delegate = nil
        panel.close()
    }
}
