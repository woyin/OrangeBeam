import AppKit
import OrangeBeamCore

protocol XiaomiPanelDelegate: AnyObject {
    func xiaomiPanelEnabledChanged(_ enabled: Bool)
    func xiaomiPanelProfileChanged(_ profile: XiaomiRemoteProfile)
    func xiaomiPanelResetDefaults()
    func xiaomiPanelOpenVoiceSettings()
}

final class XiaomiPanelView: NSView {
    weak var delegate: XiaomiPanelDelegate?

    private var settings: XiaomiRemoteSettings
    private var model: String?
    private var voiceKeyDisplayName = "Fn/地球键"
    private let titleLabel = NSTextField(labelWithString: "小米遥控器")
    private let enabledCheckbox = NSButton(checkboxWithTitle: "启用小米遥控器按键映射", target: nil, action: nil)
    private let statusLabel = NSTextField(labelWithString: "")
    private let doubleCaption = NSTextField(labelWithString: "双击间隔")
    private let doubleStepper = NSStepper()
    private let doubleValueLabel = NSTextField(labelWithString: "300 ms")
    private let longCaption = NSTextField(labelWithString: "长按阈值")
    private let longStepper = NSStepper()
    private let longValueLabel = NSTextField(labelWithString: "550 ms")
    private let editButton = NSButton(title: "编辑按键映射…", target: nil, action: nil)
    private let resetButton = NSButton(title: "恢复默认", target: nil, action: nil)
    private let hintLabel = NSTextField(labelWithString: "映射启用时会独占小米遥控器并中和原生按键；语音键在下方「语音输入」中设置；退出或关闭映射时恢复。")
    private var editor: XiaomiMappingEditorWindowController?

    init(settings: XiaomiRemoteSettings, delegate: XiaomiPanelDelegate?) {
        self.settings = settings
        self.delegate = delegate
        super.init(frame: .zero)
        build()
        apply(settings: settings)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func build() {
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 440.0).isActive = true

        titleLabel.font = NSFont.boldSystemFont(ofSize: 13.0)

        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusLabel.widthAnchor.constraint(equalToConstant: 440.0),
            statusLabel.heightAnchor.constraint(equalToConstant: 20.0),
        ])

        doubleStepper.minValue = 50.0
        doubleStepper.maxValue = 500.0
        doubleStepper.increment = 50.0
        doubleStepper.doubleValue = 300.0
        doubleStepper.target = self
        doubleStepper.action = #selector(doubleStepperChanged(_:))

        longStepper.minValue = 300.0
        longStepper.maxValue = 1000.0
        longStepper.increment = 50.0
        longStepper.doubleValue = 550.0
        longStepper.target = self
        longStepper.action = #selector(longStepperChanged(_:))

        for label in [doubleValueLabel, longValueLabel] {
            label.font = NSFont.monospacedDigitSystemFont(ofSize: 12.0, weight: .regular)
            label.alignment = .right
            label.translatesAutoresizingMaskIntoConstraints = false
            label.widthAnchor.constraint(equalToConstant: 60.0).isActive = true
        }

        enabledCheckbox.target = self
        enabledCheckbox.action = #selector(enabledChanged(_:))
        editButton.target = self
        editButton.action = #selector(editMapping(_:))
        resetButton.target = self
        resetButton.action = #selector(resetDefaults(_:))

        hintLabel.font = NSFont.systemFont(ofSize: 12.0)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.lineBreakMode = .byWordWrapping
        hintLabel.maximumNumberOfLines = 0
        hintLabel.preferredMaxLayoutWidth = 440.0
        hintLabel.toolTip = hintLabel.stringValue
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        hintLabel.widthAnchor.constraint(equalToConstant: 440.0).isActive = true

        let doubleRow = makeRow([doubleCaption, doubleStepper, doubleValueLabel])
        let longRow = makeRow([longCaption, longStepper, longValueLabel])
        let buttonRow = makeRow([editButton, resetButton])

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10.0
        stack.edgeInsets = NSEdgeInsets(top: 0.0, left: 0.0, bottom: 0.0, right: 0.0)
        stack.translatesAutoresizingMaskIntoConstraints = false

        for view in [titleLabel, enabledCheckbox, statusLabel, doubleRow, longRow, buttonRow, hintLabel] as [NSView] {
            stack.addArrangedSubview(view)
        }

        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    private func makeRow(_ views: [NSView]) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 20.0
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: 440.0).isActive = true
        for view in views {
            view.translatesAutoresizingMaskIntoConstraints = false
            row.addArrangedSubview(view)
        }
        return row
    }

    func apply(settings: XiaomiRemoteSettings) {
        self.settings = settings
        enabledCheckbox.state = settings.enabled ? .on : .off

        let doubleValue = min(max(settings.profile.doubleClickMilliseconds, 50), 500)
        doubleStepper.doubleValue = Double(doubleValue)
        doubleValueLabel.stringValue = "\(doubleValue) ms"

        let longValue = min(max(settings.profile.longPressMilliseconds, 300), 1000)
        longStepper.doubleValue = Double(longValue)
        longValueLabel.stringValue = "\(longValue) ms"

        if let editor = editor, editor.isOpen {
            editor.apply(profile: settings.profile)
        }
    }

    func setStatus(_ text: String) {
        statusLabel.stringValue = text
        statusLabel.toolTip = text
    }

    /// Master switch in the System page; subordinate controls stay visible
    /// for reference but cannot change a stopped service.
    func setMasterEnabled(_ enabled: Bool) {
        enabledCheckbox.isEnabled = enabled
        doubleStepper.isEnabled = enabled
        longStepper.isEnabled = enabled
        editButton.isEnabled = enabled
        resetButton.isEnabled = enabled
    }

    func setModel(_ model: String?) {
        self.model = model
        if let editor = editor {
            editor.setModel(model)
        }
    }

    func setVoiceKeyDisplayName(_ name: String) {
        voiceKeyDisplayName = name
        if let editor = editor, editor.isOpen {
            editor.setVoiceKeyText(name)
        }
    }

    @objc private func enabledChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        settings.enabled = enabled
        delegate?.xiaomiPanelEnabledChanged(enabled)
    }

    @objc private func doubleStepperChanged(_ sender: NSStepper) {
        let value = min(max(Int(sender.doubleValue.rounded()), 50), 500)
        sender.doubleValue = Double(value)
        settings.profile.doubleClickMilliseconds = value
        doubleValueLabel.stringValue = "\(value) ms"
        delegate?.xiaomiPanelProfileChanged(settings.profile)
    }

    @objc private func longStepperChanged(_ sender: NSStepper) {
        let value = min(max(Int(sender.doubleValue.rounded()), 300), 1000)
        sender.doubleValue = Double(value)
        settings.profile.longPressMilliseconds = value
        longValueLabel.stringValue = "\(value) ms"
        delegate?.xiaomiPanelProfileChanged(settings.profile)
    }

    @objc private func resetDefaults(_ sender: NSButton) {
        delegate?.xiaomiPanelResetDefaults()
    }

    @objc private func editMapping(_ sender: NSButton) {
        if let editor = editor {
            editor.apply(profile: settings.profile)
            editor.setModel(model)
            editor.setVoiceKeyText(voiceKeyDisplayName)
            editor.showWindow(nil)
            editor.window?.makeKeyAndOrderFront(nil)
            return
        }
        let controller = XiaomiMappingEditorWindowController(
            profile: settings.profile,
            model: model,
            voiceKeyText: voiceKeyDisplayName
        )
        controller.onProfileChanged = { [weak self] profile in
            guard let self = self else { return }
            self.settings.profile = profile
            self.delegate?.xiaomiPanelProfileChanged(profile)
        }
        controller.onOpenVoiceSettings = { [weak self] in
            self?.delegate?.xiaomiPanelOpenVoiceSettings()
        }
        editor = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }
}
