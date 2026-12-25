import AppKit
import OrangeBeamCore

protocol VoicePanelDelegate: AnyObject {
    func voicePanelSettingsChanged(_ settings: VoiceInputSettings)
    func voicePanelRefreshDevices()
    func voicePanelRefreshInputSources()
    func voicePanelTestTone()
    func voicePanelDriverAction()
}

private let VOICE_PANEL_WIDTH: CGFloat = 440.0

private func voicePanelLabel(_ text: String) -> NSTextField {
    NSTextField(labelWithString: text)
}

final class VoicePanelView: NSView {
    weak var delegate: VoicePanelDelegate?

    private var settings: VoiceInputSettings
    private var devices: [AudioOutputDevice] = []
    private var visibleDevices: [AudioOutputDevice] = []
    private var inputSources: [VoiceInputSource] = []
    private var lastDeviceSelection: String?
    private var lastInputSelection: String?
    private var lastDriverMode: VoiceDriverMode?
    private var masterEnabled = true
    private var driverActionAvailable = false
    private var modeRow: NSStackView!

    private let toolHintLabel = voicePanelLabel("其他输入法（如微信输入法、豆包输入法）请在输入法自己的设置里选择识别模式，只需配置下方「语音触发键」。")
    private let enabledCheckbox = NSButton(checkboxWithTitle: "启用语音输入", target: nil, action: nil)
    private let toolPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let modePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let voiceKeyPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let voiceCustomRecordButton = NSButton(title: "录制快捷键…", target: nil, action: nil)
    private var customKeySheet: VoiceKeyRecorderSheetController?
    private let driverModePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let devicePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let refreshButton = NSButton(title: "刷新", target: nil, action: nil)
    private let driverActionButton = NSButton(title: "安装驱动…", target: nil, action: nil)
    private let testToneButton = NSButton(title: "发送 1 秒测试音", target: nil, action: nil)
    private let autoSwitchCheckbox = NSButton(checkboxWithTitle: "语音期间自动切换输入法", target: nil, action: nil)
    private let inputSourcePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let driverStatusLabel = voicePanelLabel("")
    private let statusLabel = voicePanelLabel("")
    private let testField = NSTextField()
    private let stackView = NSStackView()

    init(settings: VoiceInputSettings, delegate: VoicePanelDelegate?) {
        self.settings = settings
        self.delegate = delegate
        super.init(frame: .zero)
        build()
        apply(settings: settings)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Construction

    private func build() {
        translatesAutoresizingMaskIntoConstraints = false

        for control in [enabledCheckbox, toolPopup, modePopup, voiceKeyPopup,
                        voiceCustomRecordButton, driverModePopup, devicePopup, refreshButton,
                        driverActionButton, testToneButton, autoSwitchCheckbox, inputSourcePopup,
                        driverStatusLabel, statusLabel, testField, toolHintLabel] {
            control.translatesAutoresizingMaskIntoConstraints = false
        }
        toolHintLabel.font = NSFont.systemFont(ofSize: 12.0)
        toolHintLabel.textColor = .secondaryLabelColor
        toolHintLabel.lineBreakMode = .byWordWrapping
        toolHintLabel.maximumNumberOfLines = 0
        toolHintLabel.preferredMaxLayoutWidth = VOICE_PANEL_WIDTH
        toolHintLabel.widthAnchor.constraint(equalToConstant: VOICE_PANEL_WIDTH).isActive = true
        toolHintLabel.toolTip = toolHintLabel.stringValue

        for popup in [toolPopup, modePopup, voiceKeyPopup] {
            popup.widthAnchor.constraint(equalToConstant: popup === voiceKeyPopup ? 180.0 : 200.0).isActive = true
        }
        voiceCustomRecordButton.widthAnchor.constraint(equalToConstant: 120.0).isActive = true
        voiceCustomRecordButton.isHidden = true
        voiceCustomRecordButton.toolTip = "点击录制语音触发键"
        inputSourcePopup.widthAnchor.constraint(equalToConstant: 200.0).isActive = true
        testField.widthAnchor.constraint(equalToConstant: 280.0).isActive = true

        driverStatusLabel.lineBreakMode = .byTruncatingTail
        driverStatusLabel.widthAnchor.constraint(equalToConstant: VOICE_PANEL_WIDTH).isActive = true
        driverStatusLabel.heightAnchor.constraint(equalToConstant: 20.0).isActive = true
        driverActionButton.isHidden = true

        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.widthAnchor.constraint(equalToConstant: VOICE_PANEL_WIDTH).isActive = true
        statusLabel.heightAnchor.constraint(equalToConstant: 20.0).isActive = true

        testField.isEditable = true
        testField.placeholderString = "按住语音键说话，松开后检查文字"

        toolPopup.addItems(withTitles: VoiceInputTool.allCases.map(\.displayName))
        modePopup.addItems(withTitles: VoiceInputMode.allCases.map(\.displayName))
        voiceKeyPopup.addItems(withTitles: VoiceKeyMode.allCases.map(\.displayName))
        driverModePopup.addItems(withTitles: VoiceDriverMode.allCases.map(\.displayName))
        devicePopup.addItem(withTitle: "未找到")
        inputSourcePopup.addItem(withTitle: "不切换")

        enabledCheckbox.target = self
        enabledCheckbox.action = #selector(enabledChanged(_:))
        toolPopup.target = self
        toolPopup.action = #selector(toolChanged(_:))
        modePopup.target = self
        modePopup.action = #selector(modeChanged(_:))
        voiceKeyPopup.target = self
        voiceKeyPopup.action = #selector(voiceKeyChanged(_:))
        voiceCustomRecordButton.target = self
        voiceCustomRecordButton.action = #selector(recordVoiceKey(_:))
        driverModePopup.target = self
        driverModePopup.action = #selector(driverModeChanged(_:))
        devicePopup.target = self
        devicePopup.action = #selector(deviceChanged(_:))
        refreshButton.target = self
        refreshButton.action = #selector(refreshDevices(_:))
        driverActionButton.target = self
        driverActionButton.action = #selector(driverAction(_:))
        testToneButton.target = self
        testToneButton.action = #selector(testTone(_:))
        autoSwitchCheckbox.target = self
        autoSwitchCheckbox.action = #selector(autoSwitchChanged(_:))
        inputSourcePopup.target = self
        inputSourcePopup.action = #selector(inputSourceChanged(_:))

        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = 12.0
        stackView.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        stackView.translatesAutoresizingMaskIntoConstraints = false

        modeRow = row(leading: [voicePanelLabel("识别模式"), modePopup])
        stackView.addArrangedSubview(voicePanelLabel("语音输入"))
        stackView.addArrangedSubview(enabledCheckbox)
        stackView.addArrangedSubview(row(leading: [voicePanelLabel("语音工具"), toolPopup]))
        stackView.addArrangedSubview(modeRow)
        stackView.addArrangedSubview(toolHintLabel)
        stackView.addArrangedSubview(row(leading: [voicePanelLabel("语音触发键"), voiceKeyPopup, voiceCustomRecordButton]))
        stackView.addArrangedSubview(row(leading: [voicePanelLabel("音频驱动"), driverModePopup, driverActionButton]))
        stackView.addArrangedSubview(row(leading: [voicePanelLabel("虚拟音频设备"), devicePopup, refreshButton]))
        stackView.addArrangedSubview(driverStatusLabel)
        stackView.addArrangedSubview(row(leading: [testToneButton]))
        stackView.addArrangedSubview(autoSwitchCheckbox)
        stackView.addArrangedSubview(row(leading: [voicePanelLabel("目标输入法"), inputSourcePopup]))
        stackView.addArrangedSubview(statusLabel)
        stackView.addArrangedSubview(row(leading: [voicePanelLabel("测试输入框"), testField]))

        addSubview(stackView)
        NSLayoutConstraint.activate([
            stackView.leadingAnchor.constraint(equalTo: leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: trailingAnchor),
            stackView.topAnchor.constraint(equalTo: topAnchor),
            stackView.bottomAnchor.constraint(equalTo: bottomAnchor),
            stackView.widthAnchor.constraint(equalToConstant: VOICE_PANEL_WIDTH),
        ])
    }

    private func row(leading: [NSView], spacing: CGFloat = 20.0) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = spacing
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: VOICE_PANEL_WIDTH).isActive = true
        for view in leading {
            view.setContentHuggingPriority(.required, for: .horizontal)
            view.setContentCompressionResistancePriority(.required, for: .horizontal)
            row.addView(view, in: .leading)
        }
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        spacer.widthAnchor.constraint(greaterThanOrEqualToConstant: 1.0).isActive = true
        spacer.heightAnchor.constraint(equalToConstant: 1.0).isActive = true
        row.addView(spacer, in: .trailing)
        return row
    }

    // MARK: - Public API

    func apply(settings: VoiceInputSettings) {
        self.settings = settings
        enabledCheckbox.state = settings.enabled ? .on : .off
        autoSwitchCheckbox.state = settings.autoSwitchInputSource ? .on : .off

        if let index = VoiceInputTool.allCases.firstIndex(of: settings.tool) {
            toolPopup.selectItem(at: index)
        }
        if let index = VoiceInputMode.allCases.firstIndex(of: settings.mode) {
            modePopup.selectItem(at: index)
        }
        updateToolControls()
        if let index = VoiceKeyMode.allCases.firstIndex(of: settings.voiceKeyMode) {
            voiceKeyPopup.selectItem(at: index)
        }
        updateCustomKeyButton()
        if let index = VoiceDriverMode.allCases.firstIndex(of: settings.driverMode) {
            driverModePopup.selectItem(at: index)
        }
        refreshDevicePopup(selectedUID: settings.driverMode == .bundled ? nil : settings.deviceUID)

        if settings.targetInputSourceID.isEmpty {
            inputSourcePopup.selectItem(at: 0)
        } else if let index = inputSources.firstIndex(where: { $0.id == settings.targetInputSourceID }) {
            inputSourcePopup.selectItem(at: index + 1)
        } else {
            inputSourcePopup.selectItem(at: 0)
        }
    }

    func setStatus(_ text: String) {
        statusLabel.stringValue = text
        statusLabel.toolTip = text
    }

    func setDevices(_ devices: [AudioOutputDevice], selectedUID: String?) {
        if devices == self.devices, selectedUID == lastDeviceSelection,
           lastDriverMode == settings.driverMode {
            return
        }
        lastDeviceSelection = selectedUID
        lastDriverMode = settings.driverMode
        self.devices = devices
        refreshDevicePopup(selectedUID: selectedUID)
    }

    private func refreshDevicePopup(selectedUID: String?) {
        let visible = VirtualAudioOutput.devices(for: settings.driverMode, from: devices)
        visibleDevices = visible
        devicePopup.removeAllItems()
        if visible.isEmpty {
            devicePopup.addItem(withTitle: settings.driverMode == .bundled ? "未安装" : "未找到")
            devicePopup.selectItem(at: 0)
        } else {
            for device in visible {
                devicePopup.addItem(withTitle: device.name)
            }
            if let selectedUID,
               let index = visible.firstIndex(where: { $0.uid == selectedUID }) {
                devicePopup.selectItem(at: index)
            } else {
                devicePopup.selectItem(at: 0)
            }
        }
        devicePopup.isEnabled = masterEnabled && settings.driverMode == .existing && !visible.isEmpty
    }

    func setDriverStatus(_ text: String, actionTitle: String?, actionEnabled: Bool) {
        driverStatusLabel.stringValue = text
        driverStatusLabel.toolTip = text
        driverActionAvailable = actionTitle != nil && actionEnabled
        if let actionTitle {
            driverActionButton.title = actionTitle
            driverActionButton.isHidden = false
            driverActionButton.isEnabled = masterEnabled && actionEnabled
        } else {
            driverActionButton.isHidden = true
        }
    }

    /// Master switch in the System page; disables all subordinate controls.
    func setMasterEnabled(_ enabled: Bool) {
        masterEnabled = enabled
        for control: NSControl in [
            enabledCheckbox, toolPopup, modePopup, voiceKeyPopup,
            voiceCustomRecordButton, driverModePopup, devicePopup, refreshButton,
            testToneButton, autoSwitchCheckbox, inputSourcePopup, testField,
        ] {
            control.isEnabled = enabled
        }
        devicePopup.isEnabled = enabled && settings.driverMode == .existing && !visibleDevices.isEmpty
        driverActionButton.isEnabled = enabled && driverActionAvailable
    }

    func setInputSources(_ sources: [VoiceInputSource], selectedID: String?) {
        if sources == self.inputSources, selectedID == lastInputSelection,
           inputSourcePopup.numberOfItems == sources.count + 1 {
            return
        }
        lastInputSelection = selectedID
        self.inputSources = sources
        inputSourcePopup.removeAllItems()
        inputSourcePopup.addItem(withTitle: "不切换")
        for source in sources {
            inputSourcePopup.addItem(withTitle: source.name)
        }
        if let selectedID,
           !selectedID.isEmpty,
           let index = sources.firstIndex(where: { $0.id == selectedID }) {
            inputSourcePopup.selectItem(at: index + 1)
        } else {
            inputSourcePopup.selectItem(at: 0)
        }
    }

    // MARK: - Actions

    @objc private func enabledChanged(_ sender: NSButton) {
        settings.enabled = sender.state == .on
        delegate?.voicePanelSettingsChanged(settings)
    }

    @objc private func toolChanged(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        guard VoiceInputTool.allCases.indices.contains(index) else { return }
        settings.tool = VoiceInputTool.allCases[index]
        updateToolControls()
        window?.layoutIfNeeded()
        delegate?.voicePanelSettingsChanged(settings)
    }

    private func updateToolControls() {
        let usesTypeless = settings.tool == .typeless
        modeRow.isHidden = !usesTypeless
        toolHintLabel.isHidden = usesTypeless
        needsLayout = true
    }

    @objc private func modeChanged(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        guard VoiceInputMode.allCases.indices.contains(index) else { return }
        settings.mode = VoiceInputMode.allCases[index]
        delegate?.voicePanelSettingsChanged(settings)
    }

    @objc private func voiceKeyChanged(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        guard VoiceKeyMode.allCases.indices.contains(index) else { return }
        settings.voiceKeyMode = VoiceKeyMode.allCases[index]
        updateCustomKeyButton()
        delegate?.voicePanelSettingsChanged(settings)
    }

    private func updateCustomKeyButton() {
        let isCustom = settings.voiceKeyMode == .custom
        voiceCustomRecordButton.isHidden = !isCustom
        guard isCustom else { return }
        if let shortcut = settings.voiceCustomShortcut {
            voiceCustomRecordButton.title = shortcut.displayName
            voiceCustomRecordButton.toolTip = "当前语音触发键：\(shortcut.displayName)，点击重新录制"
        } else {
            voiceCustomRecordButton.title = "录制快捷键…"
            voiceCustomRecordButton.toolTip = "点击录制语音触发键"
        }
    }

    @objc private func recordVoiceKey(_ sender: NSButton) {
        guard customKeySheet == nil, let window else { return }
        let sheet = VoiceKeyRecorderSheetController(current: settings.voiceCustomShortcut)
        customKeySheet = sheet
        sheet.onSave = { [weak self] shortcut in
            guard let self else { return }
            if let fixed = VoiceKeyMode.fixedMode(for: shortcut) {
                self.settings.voiceKeyMode = fixed
                self.settings.voiceCustomShortcut = nil
            } else {
                self.settings.voiceKeyMode = .custom
                self.settings.voiceCustomShortcut = shortcut
            }
            self.dismissCustomKeySheet()
            self.apply(settings: self.settings)
            self.delegate?.voicePanelSettingsChanged(self.settings)
        }
        sheet.onCancel = { [weak self] in
            self?.dismissCustomKeySheet()
        }
        window.beginSheet(sheet.window, completionHandler: nil)
    }

    private func dismissCustomKeySheet() {
        guard let sheet = customKeySheet else { return }
        sheet.stop()
        window?.endSheet(sheet.window)
        sheet.window.orderOut(nil)
        customKeySheet = nil
    }

    @objc private func driverModeChanged(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        guard VoiceDriverMode.allCases.indices.contains(index) else { return }
        settings.driverMode = VoiceDriverMode.allCases[index]
        lastDeviceSelection = nil
        refreshDevicePopup(selectedUID: settings.driverMode == .bundled ? nil : settings.deviceUID)
        delegate?.voicePanelSettingsChanged(settings)
    }

    @objc private func deviceChanged(_ sender: NSPopUpButton) {
        guard settings.driverMode == .existing else { return }
        let index = sender.indexOfSelectedItem
        guard visibleDevices.indices.contains(index) else { return }
        settings.deviceUID = visibleDevices[index].uid
        delegate?.voicePanelSettingsChanged(settings)
    }

    @objc private func driverAction(_ sender: NSButton) {
        delegate?.voicePanelDriverAction()
    }

    @objc private func refreshDevices(_ sender: NSButton) {
        delegate?.voicePanelRefreshDevices()
    }

    @objc private func testTone(_ sender: NSButton) {
        delegate?.voicePanelTestTone()
    }

    @objc private func autoSwitchChanged(_ sender: NSButton) {
        settings.autoSwitchInputSource = sender.state == .on
        delegate?.voicePanelSettingsChanged(settings)
    }

    @objc private func inputSourceChanged(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        if index == 0 {
            settings.targetInputSourceID = ""
        } else if inputSources.indices.contains(index - 1) {
            settings.targetInputSourceID = inputSources[index - 1].id
        } else {
            return
        }
        delegate?.voicePanelSettingsChanged(settings)
    }
}

// MARK: - Voice key recorder sheet

final class VoiceKeyRecorderSheetController: NSObject {
    let window: NSWindow
    var onSave: ((RemoteKeyShortcut) -> Void)?
    var onCancel: (() -> Void)?

    private var shortcut: RemoteKeyShortcut?
    private let statusLabel = NSTextField(labelWithString: "")
    private var saveButton: NSButton?
    private var monitor: Any?

    private static let genericModifierMask: UInt =
        RemoteModifier.control | RemoteModifier.option | RemoteModifier.shift
        | RemoteModifier.command | RemoteModifier.function
    private static let modifierFlagsMask: UInt =
        genericModifierMask | 0x1 | 0x2 | 0x4 | 0x8 | 0x10 | 0x20 | 0x40 | 0x2000

    init(current: RemoteKeyShortcut?) {
        self.shortcut = current
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 210),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = "录制语音触发键"
        window.isReleasedWhenClosed = false
        self.window = window
        super.init()
        build()
        installMonitor()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        removeMonitor()
    }

    private func build() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 210))
        window.contentView = root

        let title = NSTextField(labelWithString: "语音触发键")
        title.font = NSFont.boldSystemFont(ofSize: 15)
        title.frame = NSRect(x: 20, y: 162, width: 380, height: 22)
        root.addSubview(title)

        let subtitle = NSTextField(labelWithString: "按下输入法使用的语音激活键，支持单键、修饰键或组合键")
        subtitle.font = NSFont.systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        subtitle.frame = NSRect(x: 20, y: 136, width: 380, height: 18)
        root.addSubview(subtitle)

        statusLabel.font = NSFont.monospacedSystemFont(ofSize: 17, weight: .semibold)
        statusLabel.alignment = .center
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.maximumNumberOfLines = 2
        statusLabel.frame = NSRect(x: 20, y: 70, width: 380, height: 46)
        root.addSubview(statusLabel)

        let cancelButton = NSButton(title: "取消", target: self, action: #selector(cancel(_:)))
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.frame = NSRect(x: 240, y: 20, width: 74, height: 30)
        root.addSubview(cancelButton)

        let saveButton = NSButton(title: "保存", target: self, action: #selector(save(_:)))
        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = "\r"
        saveButton.frame = NSRect(x: 324, y: 20, width: 74, height: 30)
        self.saveButton = saveButton
        root.addSubview(saveButton)

        update()
    }

    private func installMonitor() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 && Self.genericFlags(of: event).isEmpty {
                    self.cancel(nil)
                    return nil
                }
                if event.keyCode == 36 && Self.genericFlags(of: event).isEmpty {
                    self.save(nil)
                    return nil
                }
                self.shortcut = Self.shortcut(from: event)
                self.update()
                return nil
            }
            if event.type == .flagsChanged, let captured = Self.modifierShortcut(from: event) {
                self.shortcut = captured
                self.update()
                return nil
            }
            return event
        }
    }

    private func removeMonitor() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    func stop() {
        removeMonitor()
    }

    private func update() {
        statusLabel.stringValue = shortcut.map { "当前：\($0.displayName)" } ?? "等待按键…"
        saveButton?.isEnabled = shortcut != nil
    }

    @objc private func save(_ sender: Any?) {
        guard let shortcut else { return }
        stop()
        onSave?(shortcut)
    }

    @objc private func cancel(_ sender: Any?) {
        stop()
        onCancel?()
    }

    private static func genericFlags(of event: NSEvent) -> NSEvent.ModifierFlags {
        event.modifierFlags.intersection([.control, .option, .shift, .command, .function])
    }

    private static func keyLabel(for event: NSEvent) -> String {
        if let special = specialKeyLabels[event.keyCode] {
            return special
        }
        if let characters = event.charactersIgnoringModifiers, !characters.isEmpty {
            return characters.uppercased()
        }
        return "Key \(event.keyCode)"
    }

    private static func shortcut(from event: NSEvent) -> RemoteKeyShortcut {
        var flags = event.modifierFlags.rawValue & modifierFlagsMask
        // Function-key keyDown events can carry the Fn flag even when Fn is
        // not held; keep plain F1-F12 shortcuts free of the Fn modifier.
        if functionKeyCodes.contains(event.keyCode) {
            flags &= ~RemoteModifier.function
        }
        return RemoteKeyShortcut(
            keyCode: event.keyCode,
            modifierFlagsRawValue: flags,
            keyLabel: keyLabel(for: event)
        )
    }

    private static func modifierShortcut(from event: NSEvent) -> RemoteKeyShortcut? {
        let pressed: Bool
        switch event.keyCode {
        case 63:
            pressed = event.modifierFlags.contains(.function)
        case 55, 54:
            pressed = event.modifierFlags.contains(.command)
        case 58, 61:
            pressed = event.modifierFlags.contains(.option)
        case 59, 62:
            pressed = event.modifierFlags.contains(.control)
        case 56, 60:
            pressed = event.modifierFlags.contains(.shift)
        default:
            return nil
        }
        guard pressed else { return nil }
        var flags = event.modifierFlags.rawValue & modifierFlagsMask
        switch event.keyCode {
        case 55: flags |= 0x8
        case 54: flags |= 0x10
        case 58: flags |= 0x20
        case 61: flags |= 0x40
        case 59: flags |= 0x1
        case 62: flags |= 0x2000
        case 56: flags |= 0x2
        case 60: flags |= 0x4
        case 63: flags |= RemoteModifier.function
        default: break
        }
        return RemoteKeyShortcut(
            keyCode: event.keyCode,
            modifierFlagsRawValue: flags,
            keyLabel: modifierLabel(for: event.keyCode)
        )
    }

    private static func modifierLabel(for keyCode: UInt16) -> String {
        switch keyCode {
        case 63: return "fn"
        case 55, 54: return "⌘"
        case 58, 61: return "⌥"
        case 59, 62: return "⌃"
        case 56, 60: return "⇧"
        default: return "Key \(keyCode)"
        }
    }

    private static let functionKeyCodes: [UInt16] = [
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109,
        103, 111, 105, 107, 113, 106, 64, 79, 80, 90,
    ]

    private static let specialKeyLabels: [UInt16: String] = {
        var map: [UInt16: String] = [
            36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 53: "Esc",
            123: "←", 124: "→", 125: "↓", 126: "↑",
        ]
        for (offset, code) in functionKeyCodes.enumerated() {
            map[code] = "F\(offset + 1)"
        }
        return map
    }()
}
