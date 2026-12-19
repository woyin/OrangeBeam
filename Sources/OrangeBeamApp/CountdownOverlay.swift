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
    case up

    var text: String {
        switch self {
        case let .setup(minutes, _):
            return "\(minutes) 分钟"
        case let .running(seconds):
            return String(format: "%02d:%02d", Int(seconds / 60), Int(seconds % 60))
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
        default:
            return nil
        }
    }

    var red: Bool {
        if case let .running(seconds) = self, seconds <= 10 {
            return true
        }
        return false
    }
}

/// Keep one audience clock at the position and size chosen by the presenter.
final class CountdownOverlay: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    var onStart: ((UInt32) -> Void)?
    var onCancel: (() -> Void)?
    let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 330),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable],
                         backing: .buffered, defer: false)
    let time = NSTextField(labelWithString: "00:00")
    let hint = NSTextField(labelWithString: "")
    let input = NSTextField(string: "")
    private let quick = NSStackView()
    private let editor = NSStackView()
    private let stop = NSButton(title: "结束计时", target: nil, action: nil)
    private var current: CountdownLook?
    private var editing = false
    private let instruction = "输入分钟或分:秒，按回车开始"

    init(rememberFrame: Bool = true) {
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
        if rememberFrame { panel.setFrameAutosaveName("OrangeBeamClassClock") }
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
        for minutes in [1, 3, 5, 10, 15, 20] {
            let button = NSButton(title: "\(minutes) 分钟", target: self, action: #selector(preset(_:)))
            button.tag = minutes
            quick.addArrangedSubview(button)
        }
        stop.target = self
        stop.action = #selector(reset)
        let bottom = NSStackView(views: [hint, quick, editor, stop])
        bottom.orientation = .vertical
        bottom.alignment = .centerX
        bottom.spacing = 10
        let content = panel.contentView!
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
        let footer: CGFloat = editing ? 112 : 62
        timeCenter?.constant = -footer / 2
        let fontSize = min((size.width - 40) / 3.5, (size.height - footer - 24) / 1.35)
        time.font = .monospacedDigitSystemFont(ofSize: max(32, fontSize.rounded(.down)), weight: .semibold)
    }

    func open(minutes: UInt32) {
        if current == nil && !editing {
            input.stringValue = String(minutes)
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
        stop.isHidden = true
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

    @objc private func preset(_ sender: NSButton) {
        input.stringValue = String(sender.tag)
        startTimer()
    }

    @objc private func reset() {
        onCancel?()
        showEditor()
        panel.makeKeyAndOrderFront(nil)
        input.selectText(nil)
    }

    func windowWillClose(_ notification: Notification) {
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
        case .finished: render(.up)
        }
    }

    func render(_ look: CountdownLook) {
        guard current != look else { return }
        if current == nil {
            editing = false
            editor.isHidden = true
            quick.isHidden = true
            stop.isHidden = false
            fitDigits()
            if !panel.isVisible { panel.orderFrontRegardless() }
        }
        current = look
        time.stringValue = look.text
        time.textColor = look.red ? .systemRed : .white
        hint.stringValue = look.hint ?? ""
        hint.isHidden = look.hint == nil
    }

    func hide() {
        editing = false
        current = nil
        panel.orderOut(nil)
    }

    func retire() {
        panel.delegate = nil
        panel.close()
    }
}
