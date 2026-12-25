import Foundation
import OrangeBeamCore

func runXiaomiRemoteModelTests() {
    runTest("xiaomi_partial_settings") {
        let profile = #"{"longPressMilliseconds":820,"bindings":{"ok":{"single":{"kind":"commandCopy"},"long":{"kind":"unknown"}},"up":42,"menu":{"double":{"kind":"commandPaste"}}}}"#
        let settings = XiaomiRemoteSettings.parse(Data("{\"enabled\":false,\"profile\":\(profile)}".utf8))
        checkEqual(settings.enabled, false)
        checkEqual(settings.profile.longPressMilliseconds, 820)
        checkEqual(settings.profile.binding(for: .ok), ButtonBinding(single: RemoteAction(kind: .commandCopy)))
        checkEqual(settings.profile.binding(for: .menu).double.kind, .commandPaste)
        checkEqual(XiaomiRemoteSettings.parse(Data(profile.utf8)), settings)
        checkEqual(XiaomiRemoteSettings.parse(Data(#"{"version":99,"enabled":true}"#.utf8)).enabled, false)
    }

    runTest("xiaomi_12_buttons_usage_and_default_action") {
        checkEqual(XiaomiButton.allCases.count, 12)
        let expected: [(XiaomiButton, UInt16, RemoteActionKind)] = [
            (.power, 0x66, .escape),
            (.up, 0x52, .arrowUp),
            (.left, 0x50, .arrowLeft),
            (.ok, 0x28, .returnKey),
            (.right, 0x4F, .arrowRight),
            (.down, 0x51, .arrowDown),
            (.back, 0xF1, .deleteBackward),
            (.volumeUp, 0x80, .volumeUp),
            (.home, 0x4A, .showDesktop),
            (.volumeDown, 0x81, .volumeDown),
            (.menu, 0x65, .contextMenu),
            (.tv, 0x35, .appSwitcher),
        ]
        checkEqual(XiaomiButton.usageMap.count, 12)
        for (button, usage, kind) in expected {
            checkEqual(button.hidUsage, usage, "\(button) usage")
            checkEqual(XiaomiButton.usageMap[usage], button, "\(button) usageMap")
            checkEqual(button.defaultAction.kind, kind, "\(button) default action")
            check(!button.displayName.isEmpty)
        }
        checkEqual(XiaomiButton.volumeUp.displayName, "音量+")
        checkEqual(XiaomiButton.volumeDown.displayName, "音量-")
    }

    runTest("xiaomi_hid_report_parser") {
        // reportID 1, 两个按键：0x52 上 + 0x28 OK（小端）
        let normal = Data([0x52, 0x00, 0x28, 0x00])
        checkEqual(RemoteHIDReportParser.usages(reportID: 1, data: normal), Set<UInt16>([0x52, 0x28]))

        // 7 字节首字节 1 去头
        let withHeader = Data([0x01, 0x52, 0x00, 0x28, 0x00, 0x66, 0x00])
        checkEqual(RemoteHIDReportParser.usages(reportID: 1, data: withHeader), Set<UInt16>([0x52, 0x28, 0x66]))

        // 含 0 项忽略
        let withZero = Data([0x52, 0x00, 0x00, 0x00])
        checkEqual(RemoteHIDReportParser.usages(reportID: 1, data: withZero), Set<UInt16>([0x52]))
        checkEqual(RemoteHIDReportParser.usages(reportID: 1, data: Data([0x00, 0x00])), Set<UInt16>())

        // 奇数长度、空、错误 reportID
        checkEqual(RemoteHIDReportParser.usages(reportID: 1, data: Data([0x52, 0x00, 0x28])), nil)
        checkEqual(RemoteHIDReportParser.usages(reportID: 1, data: Data()), nil)
        checkEqual(RemoteHIDReportParser.usages(reportID: 2, data: normal), nil)
    }

    runTest("xiaomi_default_profile_single_actions") {
        let profile = XiaomiRemoteProfile.defaultProfile
        for button in XiaomiButton.allCases {
            let binding = profile.binding(for: button)
            checkEqual(binding.single.kind, button.defaultAction.kind, "\(button) single")
            check(binding.double.isDisabled)
            check(binding.long.isDisabled)
            checkEqual(binding.holdMode, .once)
            check(!binding.recognizesDouble)
            check(!binding.recognizesLong)
            checkEqual(binding.holdDownAction(), nil)
        }
    }

    runTest("xiaomi_remote_action_plan_representative") {
        checkEqual(remoteActionPlan(for: .disabled), .none)
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .escape)),
                   .keyShortcut(RemoteKeyShortcut(keyCode: 53, modifierFlagsRawValue: 0, keyLabel: "Esc")))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .arrowUp)),
                   .keyShortcut(RemoteKeyShortcut(keyCode: 126, modifierFlagsRawValue: 0, keyLabel: "↑")))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .commandRedo)),
                   .keyShortcut(RemoteKeyShortcut(keyCode: 6, modifierFlagsRawValue: RemoteModifier.command | RemoteModifier.shift, keyLabel: "Z")))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .commandNextWindow)),
                   .keyShortcut(RemoteKeyShortcut(keyCode: 50, modifierFlagsRawValue: RemoteModifier.command, keyLabel: "`")))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .lockScreen)),
                   .keyShortcut(RemoteKeyShortcut(keyCode: 12, modifierFlagsRawValue: RemoteModifier.control | RemoteModifier.command, keyLabel: "Q")))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .toggleFullScreen)),
                   .keyShortcut(RemoteKeyShortcut(keyCode: 3, modifierFlagsRawValue: RemoteModifier.command | RemoteModifier.control, keyLabel: "F")))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .showDesktop)),
                   .keyShortcut(RemoteKeyShortcut(keyCode: 103, modifierFlagsRawValue: RemoteModifier.function, keyLabel: "F11")))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .scrollUp)), .scroll(lines: 5))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .scrollDown)), .scroll(lines: -5))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .scrollToTop)),
                   .keyShortcut(RemoteKeyShortcut(keyCode: 126, modifierFlagsRawValue: RemoteModifier.command, keyLabel: "↑")))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .volumeUp)), .mediaKey(.volumeUp))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .playPause)), .mediaKey(.playPause))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .nextTrack)), .mediaKey(.next))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .contextMenu)), .contextMenu)
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .toggleDarkMode)), .toggleDarkMode)
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .focusInput)), .focusInput)

        let customShortcut = RemoteKeyShortcut(keyCode: 49, modifierFlagsRawValue: RemoteModifier.command, keyLabel: "Space")
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .customShortcut, shortcut: customShortcut)),
                   .keyShortcut(customShortcut))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .customShortcut)), .none)

        checkEqual(remoteActionPlan(for: RemoteAction(kind: .openApplication, applicationBundleID: "com.apple.Safari")),
                   .openApplication(bundleID: "com.apple.Safari"))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .openApplication)), .none)
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .openApplication, applicationBundleID: "")), .none)

        checkEqual(remoteActionPlan(for: RemoteAction(kind: .mouseMoveUp, mouseMoveDistance: 30)), .mouseMove(dx: 0, dy: -30))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .mouseMoveDown, mouseMoveDistance: 30)), .mouseMove(dx: 0, dy: 30))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .mouseMoveLeft, mouseMoveDistance: 500)), .mouseMove(dx: -100, dy: 0))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .mouseMoveRight, mouseMoveDistance: 0)), .mouseMove(dx: 1, dy: 0))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .mouseMoveUp)), .mouseMove(dx: 0, dy: -20))
    }

    runTest("xiaomi_holdable_key") {
        checkEqual(RemoteAction(kind: .arrowUp).holdableKey, RemoteHoldableKey(keyCode: 126, modifierFlagsRawValue: 0))
        checkEqual(RemoteAction(kind: .arrowDown).holdableKey, RemoteHoldableKey(keyCode: 125, modifierFlagsRawValue: 0))
        checkEqual(RemoteAction(kind: .arrowLeft).holdableKey, RemoteHoldableKey(keyCode: 123, modifierFlagsRawValue: 0))
        checkEqual(RemoteAction(kind: .arrowRight).holdableKey, RemoteHoldableKey(keyCode: 124, modifierFlagsRawValue: 0))
        let custom = RemoteKeyShortcut(keyCode: 123, modifierFlagsRawValue: RemoteModifier.command, keyLabel: "←")
        checkEqual(RemoteAction(kind: .customShortcut, shortcut: custom).holdableKey,
                   RemoteHoldableKey(keyCode: 123, modifierFlagsRawValue: RemoteModifier.command))
        let nonDirection = RemoteKeyShortcut(keyCode: 49, modifierFlagsRawValue: 0, keyLabel: "Space")
        checkEqual(RemoteAction(kind: .customShortcut, shortcut: nonDirection).holdableKey, nil)
        checkEqual(RemoteAction(kind: .customShortcut).holdableKey, nil)
        checkEqual(RemoteAction(kind: .escape).holdableKey, nil)
        checkEqual(RemoteAction.disabled.holdableKey, nil)
    }

    runTest("xiaomi_button_binding_helpers") {
        var binding = ButtonBinding()
        check(binding.single.isDisabled)
        check(binding.action(for: .singleClick).isDisabled)
        checkEqual(binding.holdDownAction(), nil)
        check(!binding.recognizesDouble)
        check(!binding.recognizesLong)

        binding.setAction(RemoteAction(kind: .escape), for: .singleClick)
        binding.setAction(RemoteAction(kind: .commandCopy), for: .doubleClick)
        binding.setAction(RemoteAction(kind: .arrowUp), for: .longPress)
        checkEqual(binding.action(for: .singleClick).kind, .escape)
        checkEqual(binding.action(for: .doubleClick).kind, .commandCopy)
        checkEqual(binding.action(for: .longPress).kind, .arrowUp)
        check(binding.recognizesDouble)
        check(binding.recognizesLong)

        binding.holdMode = .singleHold
        checkEqual(binding.holdDownAction()?.kind, .escape)
        binding.holdMode = .longHold
        checkEqual(binding.holdDownAction()?.kind, .arrowUp)
        binding.holdMode = .repeatSingle
        checkEqual(binding.holdDownAction(), nil)
        binding.holdMode = .repeatLong
        checkEqual(binding.holdDownAction(), nil)
        binding.holdMode = .once
        checkEqual(binding.holdDownAction(), nil)

        // 长按优先：设置长按后自动取消 repeatSingle；清除长按后恢复可选
        var longBinding = ButtonBinding(single: RemoteAction(kind: .arrowUp), holdMode: .repeatSingle)
        longBinding.setAction(RemoteAction(kind: .escape), for: .longPress)
        check(longBinding.recognizesLong)
        checkEqual(longBinding.holdMode, .once)
        longBinding.setHoldMode(.repeatSingle)
        checkEqual(longBinding.holdMode, .once)
        longBinding.setAction(.disabled, for: .longPress)
        longBinding.setHoldMode(.repeatSingle)
        checkEqual(longBinding.holdMode, .repeatSingle)
    }

    runTest("xiaomi_profile_and_settings_json") {
        var profile = XiaomiRemoteProfile.defaultProfile
        var custom = ButtonBinding(single: RemoteAction(kind: .commandCopy),
                                   double: RemoteAction(kind: .commandPaste),
                                   long: RemoteAction(kind: .arrowDown),
                                   holdMode: .repeatLong)
        custom.single.mouseMoveDistance = 42
        profile.setBinding(custom, for: .ok)
        profile.doubleClickMilliseconds = 120
        profile.longPressMilliseconds = 700
        profile.repeatIntervalMilliseconds = 80

        let roundtrip = XiaomiRemoteProfile.parse(profile.jsonData())
        checkEqual(roundtrip, profile)
        checkEqual(roundtrip.binding(for: .ok).single.kind, .commandCopy)
        checkEqual(roundtrip.binding(for: .ok).holdMode, .repeatLong)

        let settings = XiaomiRemoteSettings(enabled: false, profile: profile)
        let settingsRoundtrip = XiaomiRemoteSettings.parse(settings.jsonData())
        checkEqual(settingsRoundtrip, settings)
        checkEqual(settingsRoundtrip.enabled, false)

        // 损坏 JSON 回退默认值
        let broken = Data("{not json".utf8)
        checkEqual(XiaomiRemoteProfile.parse(broken), .defaultProfile)
        checkEqual(XiaomiRemoteSettings.parse(broken), XiaomiRemoteSettings(enabled: false))

        // normalized 补齐缺失按键、夹取时间参数
        var partial = XiaomiRemoteProfile(doubleClickMilliseconds: 10,
                                          longPressMilliseconds: 5000,
                                          repeatIntervalMilliseconds: 1,
                                          bindings: [XiaomiButton.ok.rawValue: ButtonBinding(single: RemoteAction(kind: .commandSave))])
        // 即使 holdMode 对应动作不可 hold 也不应崩溃
        partial.setBinding(ButtonBinding(single: RemoteAction(kind: .escape), holdMode: .longHold), for: .menu)
        // 旧配置中长按 + repeatSingle 在归一化时切回不重复
        partial.setBinding(ButtonBinding(single: RemoteAction(kind: .arrowUp),
                                         long: RemoteAction(kind: .escape),
                                         holdMode: .repeatSingle), for: .up)
        let normalized = partial.normalized()
        checkEqual(normalized.doubleClickMilliseconds, 50)
        checkEqual(normalized.longPressMilliseconds, 1000)
        checkEqual(normalized.repeatIntervalMilliseconds, 20)
        checkEqual(normalized.bindings.count, 12)
        checkEqual(normalized.binding(for: .ok).single.kind, .commandSave)
        checkEqual(normalized.binding(for: .menu).holdMode, .longHold)
        checkEqual(normalized.binding(for: .up).holdMode, .once)
        for button in XiaomiButton.allCases where button != .ok && button != .menu && button != .up {
            checkEqual(normalized.binding(for: button).single.kind, button.defaultAction.kind, "\(button) filled default")
        }

        // 上限夹取
        let high = XiaomiRemoteProfile(doubleClickMilliseconds: 999,
                                       longPressMilliseconds: 9999,
                                       repeatIntervalMilliseconds: 9999,
                                       bindings: [:]).normalized()
        checkEqual(high.doubleClickMilliseconds, 500)
        checkEqual(high.longPressMilliseconds, 1000)
        checkEqual(high.repeatIntervalMilliseconds, 500)
    }

    runTest("xiaomi_misc_helpers") {
        checkEqual(XiaomiVoiceUsage.f5, 0x3E)
        checkEqual(XiaomiVoiceUsage.letterI, 0x0C)
        check(XiaomiVoiceUsage.isVoiceUsage(0x3E))
        check(XiaomiVoiceUsage.isVoiceUsage(0x0C))
        check(!XiaomiVoiceUsage.isVoiceUsage(0x28))

        let shortcut = RemoteKeyShortcut(keyCode: 1, modifierFlagsRawValue: RemoteModifier.control | RemoteModifier.option | RemoteModifier.shift | RemoteModifier.command | RemoteModifier.function, keyLabel: "S")
        checkEqual(shortcut.displayName, "⌃⌥⇧⌘fn S")
        let plain = RemoteKeyShortcut(keyCode: 1, modifierFlagsRawValue: 0, keyLabel: "S")
        checkEqual(plain.displayName, "S")
        check(!plain.isModifierChord)
        check(RemoteKeyShortcut(keyCode: 63, modifierFlagsRawValue: RemoteModifier.function, keyLabel: "fn").isModifierChord)
        check(!RemoteKeyShortcut(keyCode: 63, modifierFlagsRawValue: 0, keyLabel: "fn").isModifierChord)
        check(RemoteKeyShortcut(keyCode: 55, modifierFlagsRawValue: RemoteModifier.command, keyLabel: "⌘").isModifierChord)
        check(RemoteKeyShortcut(keyCode: 54, modifierFlagsRawValue: RemoteModifier.command, keyLabel: "⌘").isModifierChord)
        check(RemoteKeyShortcut(keyCode: 58, modifierFlagsRawValue: RemoteModifier.option, keyLabel: "⌥").isModifierChord)
        check(RemoteKeyShortcut(keyCode: 61, modifierFlagsRawValue: RemoteModifier.option, keyLabel: "⌥").isModifierChord)

        checkEqual(RemoteButtonTrigger.allCases.map(\.displayName), ["单击", "双击", "长按"])
        check(ButtonHoldMode.singleHold.isHoldDown)
        check(ButtonHoldMode.longHold.isHoldDown)
        check(!ButtonHoldMode.once.isHoldDown)
        check(RemoteActionKind.arrowUp.isRepeatable)
        check(RemoteActionKind.deleteBackward.isRepeatable)
        check(RemoteActionKind.scrollUp.isRepeatable)
        check(RemoteActionKind.mouseMoveLeft.isRepeatable)
        check(!RemoteActionKind.escape.isRepeatable)
        check(RemoteActionKind.arrowRight.isHoldableDirection)
        check(!RemoteActionKind.deleteBackward.isHoldableDirection)
        checkEqual(RemoteActionKind.escape.category, .basic)
        checkEqual(RemoteActionKind.commandCopy.category, .clipboard)
        checkEqual(RemoteActionKind.commandQuit.category, .window)
        checkEqual(RemoteActionKind.volumeUp.category, .media)
        checkEqual(RemoteActionKind.lockScreen.category, .system)
        checkEqual(RemoteActionKind.openApplication.category, .custom)
        checkEqual(RemoteActionKind.mouseMoveUp.category, .mouse)
    }
}
