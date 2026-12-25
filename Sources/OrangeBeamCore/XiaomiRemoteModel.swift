import Foundation

// MARK: - 小米遥控器按键

public enum XiaomiButton: String, CaseIterable, Codable, Identifiable {
    case power, up, left, ok, right, down, back, volumeUp = "volume_up", home, volumeDown = "volume_down", menu, tv

    public var id: String { rawValue }

    public var hidUsage: UInt16 {
        switch self {
        case .power: return 0x66
        case .up: return 0x52
        case .left: return 0x50
        case .ok: return 0x28
        case .right: return 0x4F
        case .down: return 0x51
        case .back: return 0xF1
        case .volumeUp: return 0x80
        case .home: return 0x4A
        case .volumeDown: return 0x81
        case .menu: return 0x65
        case .tv: return 0x35
        }
    }

    public static let usageMap: [UInt16: XiaomiButton] = {
        var map: [UInt16: XiaomiButton] = [:]
        for button in XiaomiButton.allCases {
            map[button.hidUsage] = button
        }
        return map
    }()

    public var displayName: String {
        switch self {
        case .power: return "电源"
        case .up: return "上"
        case .left: return "左"
        case .ok: return "OK"
        case .right: return "右"
        case .down: return "下"
        case .back: return "返回"
        case .volumeUp: return "音量+"
        case .home: return "主页"
        case .volumeDown: return "音量-"
        case .menu: return "菜单"
        case .tv: return "TV"
        }
    }

    public var defaultAction: RemoteAction {
        switch self {
        case .power: return RemoteAction(kind: .escape)
        case .up: return RemoteAction(kind: .arrowUp)
        case .left: return RemoteAction(kind: .arrowLeft)
        case .ok: return RemoteAction(kind: .returnKey)
        case .right: return RemoteAction(kind: .arrowRight)
        case .down: return RemoteAction(kind: .arrowDown)
        case .back: return RemoteAction(kind: .deleteBackward)
        case .volumeUp: return RemoteAction(kind: .volumeUp)
        case .home: return RemoteAction(kind: .showDesktop)
        case .volumeDown: return RemoteAction(kind: .volumeDown)
        case .menu: return RemoteAction(kind: .contextMenu)
        case .tv: return RemoteAction(kind: .appSwitcher)
        }
    }
}

public enum RemoteButtonTrigger: String, CaseIterable, Codable, Identifiable {
    case singleClick, doubleClick, longPress

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .singleClick: return "单击"
        case .doubleClick: return "双击"
        case .longPress: return "长按"
        }
    }
}

public enum ButtonHoldMode: String, CaseIterable, Codable, Identifiable {
    case once, repeatSingle, repeatLong, singleHold, longHold

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .once: return "不重复"
        case .repeatSingle: return "按住连发(单击)"
        case .repeatLong: return "长按后连发"
        case .singleHold: return "按住(单击)"
        case .longHold: return "长按后按住"
        }
    }

    public var isHoldDown: Bool {
        switch self {
        case .singleHold, .longHold: return true
        case .once, .repeatSingle, .repeatLong: return false
        }
    }
}

public enum RemoteModifier {
    public static let shift: UInt = 0x20000
    public static let control: UInt = 0x40000
    public static let option: UInt = 0x80000
    public static let command: UInt = 0x100000
    public static let function: UInt = 0x800000
}

public struct RemoteKeyShortcut: Codable, Equatable {
    public var keyCode: UInt16
    public var modifierFlagsRawValue: UInt
    public var keyLabel: String

    public init(keyCode: UInt16, modifierFlagsRawValue: UInt, keyLabel: String) {
        self.keyCode = keyCode
        self.modifierFlagsRawValue = modifierFlagsRawValue
        self.keyLabel = keyLabel
    }

    public var displayName: String {
        var result = ""
        if modifierFlagsRawValue & RemoteModifier.control != 0 { result += "⌃" }
        if modifierFlagsRawValue & RemoteModifier.option != 0 { result += "⌥" }
        if modifierFlagsRawValue & RemoteModifier.shift != 0 { result += "⇧" }
        if modifierFlagsRawValue & RemoteModifier.command != 0 { result += "⌘" }
        if modifierFlagsRawValue & RemoteModifier.function != 0 { result += "fn " }
        if isModifierChord {
            return result.trimmingCharacters(in: .whitespaces)
        }
        return result + keyLabel
    }

    public var isModifierChord: Bool {
        switch keyCode {
        case 63:
            return modifierFlagsRawValue & RemoteModifier.function != 0
        case 55, 54:
            return modifierFlagsRawValue & RemoteModifier.command != 0
        case 58, 61:
            return modifierFlagsRawValue & RemoteModifier.option != 0
        case 59, 62:
            return modifierFlagsRawValue & RemoteModifier.control != 0
        case 56, 60:
            return modifierFlagsRawValue & RemoteModifier.shift != 0
        default:
            return false
        }
    }
}

public enum RemoteActionCategory: String, CaseIterable, Identifiable {
    case basic, clipboard, window, media, system, custom, mouse

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .basic: return "基础"
        case .clipboard: return "剪贴板"
        case .window: return "窗口"
        case .media: return "媒体"
        case .system: return "系统"
        case .custom: return "自定义"
        case .mouse: return "鼠标"
        }
    }
}

public enum RemoteActionKind: String, CaseIterable, Codable, Identifiable {
    case disabled
    case escape, returnKey, commandReturn, shiftReturn, deleteBackward
    case arrowUp, arrowDown, arrowLeft, arrowRight
    case pageUp, pageDown, scrollUp, scrollDown, scrollToTop, scrollToBottom
    case commandCopy, commandPaste, commandCut, commandSelectAll, commandUndo, commandRedo, commandFind, commandSave, commandClose, commandQuit, commandNew, commandMinimize, toggleFullScreen, commandNewTab, commandPreviousTab, commandNextTab, commandNextWindow, commandHide
    case volumeUp, volumeDown, volumeMute, playPause, previousTrack, nextTrack
    case showDesktop, contextMenu, appSwitcher, missionControl, applicationWindows, spaceLeft, spaceRight, lockScreen, screenshot, toggleDarkMode
    case customShortcut, openApplication, focusInput
    case mouseMoveUp, mouseMoveDown, mouseMoveLeft, mouseMoveRight

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .disabled: return "无操作"
        case .escape: return "Esc"
        case .returnKey: return "回车"
        case .commandReturn: return "⌘回车"
        case .shiftReturn: return "⇧回车"
        case .deleteBackward: return "删除"
        case .arrowUp: return "上"
        case .arrowDown: return "下"
        case .arrowLeft: return "左"
        case .arrowRight: return "右"
        case .pageUp: return "上一页"
        case .pageDown: return "下一页"
        case .scrollUp: return "向上滚动"
        case .scrollDown: return "向下滚动"
        case .scrollToTop: return "滚动到顶部"
        case .scrollToBottom: return "滚动到底部"
        case .commandCopy: return "复制"
        case .commandPaste: return "粘贴"
        case .commandCut: return "剪切"
        case .commandSelectAll: return "全选"
        case .commandUndo: return "撤销"
        case .commandRedo: return "重做"
        case .commandFind: return "查找"
        case .commandSave: return "保存"
        case .commandClose: return "关闭"
        case .commandQuit: return "退出"
        case .commandNew: return "新建"
        case .commandMinimize: return "最小化"
        case .toggleFullScreen: return "全屏"
        case .commandNewTab: return "新标签页"
        case .commandPreviousTab: return "上一标签页"
        case .commandNextTab: return "下一标签页"
        case .commandNextWindow: return "下一窗口"
        case .commandHide: return "隐藏"
        case .volumeUp: return "音量+"
        case .volumeDown: return "音量-"
        case .volumeMute: return "静音"
        case .playPause: return "播放/暂停"
        case .previousTrack: return "上一曲"
        case .nextTrack: return "下一曲"
        case .showDesktop: return "显示桌面"
        case .contextMenu: return "右键菜单"
        case .appSwitcher: return "切换应用"
        case .missionControl: return "调度中心"
        case .applicationWindows: return "应用窗口"
        case .spaceLeft: return "左侧空间"
        case .spaceRight: return "右侧空间"
        case .lockScreen: return "锁定屏幕"
        case .screenshot: return "截图"
        case .toggleDarkMode: return "切换深色模式"
        case .customShortcut: return "自定义快捷键"
        case .openApplication: return "打开应用"
        case .focusInput: return "聚焦输入框"
        case .mouseMoveUp: return "鼠标上移"
        case .mouseMoveDown: return "鼠标下移"
        case .mouseMoveLeft: return "鼠标左移"
        case .mouseMoveRight: return "鼠标右移"
        }
    }

    public var category: RemoteActionCategory {
        switch self {
        case .disabled, .escape, .returnKey, .commandReturn, .shiftReturn, .deleteBackward,
             .arrowUp, .arrowDown, .arrowLeft, .arrowRight, .pageUp, .pageDown,
             .scrollUp, .scrollDown, .scrollToTop, .scrollToBottom:
            return .basic
        case .commandCopy, .commandPaste, .commandCut, .commandSelectAll, .commandUndo, .commandRedo:
            return .clipboard
        case .commandFind, .commandSave, .commandClose, .commandQuit, .commandNew, .commandMinimize,
             .toggleFullScreen, .commandNewTab, .commandPreviousTab, .commandNextTab,
             .commandNextWindow, .commandHide:
            return .window
        case .volumeUp, .volumeDown, .volumeMute, .playPause, .previousTrack, .nextTrack:
            return .media
        case .showDesktop, .contextMenu, .appSwitcher, .missionControl, .applicationWindows,
             .spaceLeft, .spaceRight, .lockScreen, .screenshot, .toggleDarkMode:
            return .system
        case .customShortcut, .openApplication, .focusInput:
            return .custom
        case .mouseMoveUp, .mouseMoveDown, .mouseMoveLeft, .mouseMoveRight:
            return .mouse
        }
    }

    public var isRepeatable: Bool {
        switch self {
        case .arrowUp, .arrowDown, .arrowLeft, .arrowRight, .deleteBackward,
             .scrollUp, .scrollDown,
             .mouseMoveUp, .mouseMoveDown, .mouseMoveLeft, .mouseMoveRight:
            return true
        default:
            return false
        }
    }

    public var isHoldableDirection: Bool {
        switch self {
        case .arrowUp, .arrowDown, .arrowLeft, .arrowRight:
            return true
        default:
            return false
        }
    }
}

public struct RemoteAction: Codable, Equatable {
    public var kind: RemoteActionKind
    public var shortcut: RemoteKeyShortcut?
    public var applicationBundleID: String?
    public var applicationName: String?
    public var mouseMoveDistance: Int?

    public init(kind: RemoteActionKind = .disabled, shortcut: RemoteKeyShortcut? = nil, applicationBundleID: String? = nil, applicationName: String? = nil, mouseMoveDistance: Int? = nil) {
        self.kind = kind
        self.shortcut = shortcut
        self.applicationBundleID = applicationBundleID
        self.applicationName = applicationName
        self.mouseMoveDistance = mouseMoveDistance
    }

    public static let disabled = RemoteAction(kind: .disabled)

    public var isDisabled: Bool { kind == .disabled }

    public var resolvedMouseMoveDistance: Int {
        let value = mouseMoveDistance ?? 20
        return min(max(value, 1), 100)
    }

    public var holdableKey: RemoteHoldableKey? {
        switch kind {
        case .arrowUp:
            return RemoteHoldableKey(keyCode: 126, modifierFlagsRawValue: 0)
        case .arrowDown:
            return RemoteHoldableKey(keyCode: 125, modifierFlagsRawValue: 0)
        case .arrowLeft:
            return RemoteHoldableKey(keyCode: 123, modifierFlagsRawValue: 0)
        case .arrowRight:
            return RemoteHoldableKey(keyCode: 124, modifierFlagsRawValue: 0)
        case .customShortcut:
            guard let shortcut = shortcut, (123...126).contains(shortcut.keyCode) else { return nil }
            return RemoteHoldableKey(keyCode: shortcut.keyCode, modifierFlagsRawValue: shortcut.modifierFlagsRawValue)
        default:
            return nil
        }
    }
}

public struct RemoteHoldableKey: Equatable {
    public let keyCode: UInt16
    public let modifierFlagsRawValue: UInt

    public init(keyCode: UInt16, modifierFlagsRawValue: UInt) {
        self.keyCode = keyCode
        self.modifierFlagsRawValue = modifierFlagsRawValue
    }
}

public struct ButtonBinding: Codable, Equatable {
    public var single: RemoteAction
    public var double: RemoteAction
    public var long: RemoteAction
    public var holdMode: ButtonHoldMode

    public init(single: RemoteAction = .disabled, double: RemoteAction = .disabled, long: RemoteAction = .disabled, holdMode: ButtonHoldMode = .once) {
        self.single = single
        self.double = double
        self.long = long
        self.holdMode = holdMode
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(single: c.field(.single, in: decoder, default: .disabled),
                  double: c.field(.double, in: decoder, default: .disabled),
                  long: c.field(.long, in: decoder, default: .disabled),
                  holdMode: c.field(.holdMode, in: decoder, default: .once))
    }

    public func action(for trigger: RemoteButtonTrigger) -> RemoteAction {
        switch trigger {
        case .singleClick: return single
        case .doubleClick: return double
        case .longPress: return long
        }
    }

    public mutating func setAction(_ action: RemoteAction, for trigger: RemoteButtonTrigger) {
        switch trigger {
        case .singleClick: single = action
        case .doubleClick: double = action
        case .longPress: long = action
        }
        if trigger == .longPress {
            setHoldMode(holdMode)
        }
    }

    /// Keep hold behavior consistent with long-press configuration.
    /// A configured long press takes precedence, so repeat-single is not meaningful.
    public mutating func setHoldMode(_ mode: ButtonHoldMode) {
        holdMode = (mode == .repeatSingle && recognizesLong) ? .once : mode
    }

    public var recognizesDouble: Bool { !double.isDisabled }
    public var recognizesLong: Bool { !long.isDisabled }

    public func holdDownAction() -> RemoteAction? {
        switch holdMode {
        case .singleHold: return single
        case .longHold: return long
        case .once, .repeatSingle, .repeatLong: return nil
        }
    }
}

public struct XiaomiRemoteProfile: Codable, Equatable {
    public var doubleClickMilliseconds: Int
    public var longPressMilliseconds: Int
    public var repeatIntervalMilliseconds: Int
    public var bindings: [String: ButtonBinding]

    public init(doubleClickMilliseconds: Int = 300, longPressMilliseconds: Int = 550, repeatIntervalMilliseconds: Int = 100, bindings: [String: ButtonBinding] = [:]) {
        self.doubleClickMilliseconds = doubleClickMilliseconds
        self.longPressMilliseconds = longPressMilliseconds
        self.repeatIntervalMilliseconds = repeatIntervalMilliseconds
        self.bindings = bindings
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(doubleClickMilliseconds: c.field(.doubleClickMilliseconds, in: decoder, default: 300),
                  longPressMilliseconds: c.field(.longPressMilliseconds, in: decoder, default: 550),
                  repeatIntervalMilliseconds: c.field(.repeatIntervalMilliseconds, in: decoder, default: 100))
        if c.contains(.bindings) {
            let entries = try c.nestedContainer(keyedBy: BindingKey.self, forKey: .bindings)
            for key in entries.allKeys {
                bindings[key.stringValue] = entries.field(key, in: decoder, default: ButtonBinding())
            }
        }
    }

    private struct BindingKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    public static let defaultProfile: XiaomiRemoteProfile = {
        var bindings: [String: ButtonBinding] = [:]
        for button in XiaomiButton.allCases {
            bindings[button.rawValue] = ButtonBinding(single: button.defaultAction)
        }
        return XiaomiRemoteProfile(bindings: bindings)
    }()

    public func binding(for button: XiaomiButton) -> ButtonBinding {
        bindings[button.rawValue] ?? ButtonBinding(single: button.defaultAction)
    }

    public mutating func setBinding(_ binding: ButtonBinding, for button: XiaomiButton) {
        bindings[button.rawValue] = binding
    }

    public func normalized() -> XiaomiRemoteProfile {
        var result = self
        result.doubleClickMilliseconds = min(max(result.doubleClickMilliseconds, 50), 500)
        result.longPressMilliseconds = min(max(result.longPressMilliseconds, 300), 1000)
        result.repeatIntervalMilliseconds = min(max(result.repeatIntervalMilliseconds, 20), 500)
        for button in XiaomiButton.allCases {
            var binding = result.bindings[button.rawValue] ?? ButtonBinding(single: button.defaultAction)
            binding.setHoldMode(binding.holdMode)
            result.bindings[button.rawValue] = binding
        }
        return result
    }

    public func jsonData() -> Data {
        let encoder = JSONEncoder()
        return (try? encoder.encode(self)) ?? Data()
    }

    public static func parse(_ data: Data) -> XiaomiRemoteProfile {
        guard let decoded = try? JSONDecoder().decode(XiaomiRemoteProfile.self, from: data) else {
            return .defaultProfile
        }
        return decoded.normalized()
    }
}

public struct XiaomiRemoteSettings: StoredSettings {
    public var enabled: Bool
    public var profile: XiaomiRemoteProfile

    public init(enabled: Bool = true, profile: XiaomiRemoteProfile = .defaultProfile) {
        self.enabled = enabled
        self.profile = profile
    }

    public static let defaultSettings = XiaomiRemoteSettings(enabled: true, profile: .defaultProfile)

    public func jsonData() -> Data {
        let encoder = JSONEncoder()
        return (try? encoder.encode(self)) ?? Data()
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = c.field(.enabled, in: decoder, default: false)
        if c.contains(.profile) {
            profile = c.field(.profile, in: decoder, default: .defaultProfile)
        } else {
            profile = try XiaomiRemoteProfile(from: decoder)
        }
    }

    public static func parse(_ data: Data) -> XiaomiRemoteSettings { parseSettings(data) }

    package func normalizedSettings() -> Self {
        Self(enabled: enabled, profile: profile.normalized())
    }
}

public enum RemoteHIDReportParser {
    public static func usages(reportID: UInt32, data: Data) -> Set<UInt16>? {
        guard reportID == 1 else { return nil }
        var bytes = [UInt8](data)
        if bytes.count == 7 && bytes.first == 1 {
            bytes.removeFirst()
        }
        guard !bytes.isEmpty, bytes.count % 2 == 0 else { return nil }
        var result = Set<UInt16>()
        var index = 0
        while index < bytes.count {
            let usage = UInt16(bytes[index]) | (UInt16(bytes[index + 1]) << 8)
            if usage != 0 {
                result.insert(usage)
            }
            index += 2
        }
        return result
    }
}

public enum XiaomiVoiceUsage {
    public static let f5: UInt16 = 0x3E
    public static let letterI: UInt16 = 0x0C

    public static func isVoiceUsage(_ usage: UInt16) -> Bool {
        usage == f5 || usage == letterI
    }
}

public enum MediaKey: Int {
    case volumeUp = 0
    case volumeDown = 1
    case mute = 7
    case playPause = 16
    case next = 17
    case previous = 18
}

public enum RemoteActionPlan: Equatable {
    case none
    case keyShortcut(RemoteKeyShortcut)
    case mediaKey(MediaKey)
    case openApplication(bundleID: String)
    case focusInput
    case toggleDarkMode
    case mouseMove(dx: Int, dy: Int)
    case scroll(lines: Int)
    case contextMenu
    case unsupported(String)
}

private func shortcut(_ keyCode: UInt16, _ flags: UInt, _ label: String) -> RemoteKeyShortcut {
    RemoteKeyShortcut(keyCode: keyCode, modifierFlagsRawValue: flags, keyLabel: label)
}

public func remoteActionPlan(for action: RemoteAction) -> RemoteActionPlan {
    let cmd = RemoteModifier.command
    let ctl = RemoteModifier.control
    let shift = RemoteModifier.shift
    let fn = RemoteModifier.function

    switch action.kind {
    case .disabled:
        return .none
    case .escape:
        return .keyShortcut(shortcut(53, 0, "Esc"))
    case .returnKey:
        return .keyShortcut(shortcut(36, 0, "Return"))
    case .commandReturn:
        return .keyShortcut(shortcut(36, cmd, "Return"))
    case .shiftReturn:
        return .keyShortcut(shortcut(36, shift, "Return"))
    case .deleteBackward:
        return .keyShortcut(shortcut(51, 0, "Delete"))
    case .arrowUp:
        return .keyShortcut(shortcut(126, 0, "↑"))
    case .arrowDown:
        return .keyShortcut(shortcut(125, 0, "↓"))
    case .arrowLeft:
        return .keyShortcut(shortcut(123, 0, "←"))
    case .arrowRight:
        return .keyShortcut(shortcut(124, 0, "→"))
    case .pageUp:
        return .keyShortcut(shortcut(116, 0, "Page Up"))
    case .pageDown:
        return .keyShortcut(shortcut(121, 0, "Page Down"))
    case .scrollUp:
        return .scroll(lines: 5)
    case .scrollDown:
        return .scroll(lines: -5)
    case .scrollToTop:
        return .keyShortcut(shortcut(126, cmd, "↑"))
    case .scrollToBottom:
        return .keyShortcut(shortcut(125, cmd, "↓"))
    case .commandCopy:
        return .keyShortcut(shortcut(8, cmd, "C"))
    case .commandPaste:
        return .keyShortcut(shortcut(9, cmd, "V"))
    case .commandCut:
        return .keyShortcut(shortcut(7, cmd, "X"))
    case .commandSelectAll:
        return .keyShortcut(shortcut(0, cmd, "A"))
    case .commandUndo:
        return .keyShortcut(shortcut(6, cmd, "Z"))
    case .commandRedo:
        return .keyShortcut(shortcut(6, cmd | shift, "Z"))
    case .commandFind:
        return .keyShortcut(shortcut(3, cmd, "F"))
    case .commandSave:
        return .keyShortcut(shortcut(1, cmd, "S"))
    case .commandClose:
        return .keyShortcut(shortcut(13, cmd, "W"))
    case .commandQuit:
        return .keyShortcut(shortcut(12, cmd, "Q"))
    case .commandNew:
        return .keyShortcut(shortcut(45, cmd, "N"))
    case .commandMinimize:
        return .keyShortcut(shortcut(46, cmd, "M"))
    case .toggleFullScreen:
        return .keyShortcut(shortcut(3, cmd | ctl, "F"))
    case .commandNewTab:
        return .keyShortcut(shortcut(17, cmd, "T"))
    case .commandPreviousTab:
        return .keyShortcut(shortcut(33, cmd | shift, "["))
    case .commandNextTab:
        return .keyShortcut(shortcut(30, cmd | shift, "]"))
    case .commandNextWindow:
        return .keyShortcut(shortcut(50, cmd, "`"))
    case .commandHide:
        return .keyShortcut(shortcut(4, cmd, "H"))
    case .volumeUp:
        return .mediaKey(.volumeUp)
    case .volumeDown:
        return .mediaKey(.volumeDown)
    case .volumeMute:
        return .mediaKey(.mute)
    case .playPause:
        return .mediaKey(.playPause)
    case .previousTrack:
        return .mediaKey(.previous)
    case .nextTrack:
        return .mediaKey(.next)
    case .showDesktop:
        return .keyShortcut(shortcut(103, fn, "F11"))
    case .contextMenu:
        return .contextMenu
    case .appSwitcher:
        return .keyShortcut(shortcut(48, cmd, "Tab"))
    case .missionControl:
        return .keyShortcut(shortcut(126, ctl, "↑"))
    case .applicationWindows:
        return .keyShortcut(shortcut(125, ctl, "↓"))
    case .spaceLeft:
        return .keyShortcut(shortcut(123, ctl, "←"))
    case .spaceRight:
        return .keyShortcut(shortcut(124, ctl, "→"))
    case .lockScreen:
        return .keyShortcut(shortcut(12, ctl | cmd, "Q"))
    case .screenshot:
        return .keyShortcut(shortcut(20, cmd | shift, "3"))
    case .toggleDarkMode:
        return .toggleDarkMode
    case .customShortcut:
        if let shortcut = action.shortcut {
            return .keyShortcut(shortcut)
        }
        return .none
    case .openApplication:
        if let bundleID = action.applicationBundleID, !bundleID.isEmpty {
            return .openApplication(bundleID: bundleID)
        }
        return .none
    case .focusInput:
        return .focusInput
    case .mouseMoveUp:
        return .mouseMove(dx: 0, dy: -action.resolvedMouseMoveDistance)
    case .mouseMoveDown:
        return .mouseMove(dx: 0, dy: action.resolvedMouseMoveDistance)
    case .mouseMoveLeft:
        return .mouseMove(dx: -action.resolvedMouseMoveDistance, dy: 0)
    case .mouseMoveRight:
        return .mouseMove(dx: action.resolvedMouseMoveDistance, dy: 0)
    }
}
