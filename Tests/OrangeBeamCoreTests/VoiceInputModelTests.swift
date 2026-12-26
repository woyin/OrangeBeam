import Foundation
import OrangeBeamCore

func runVoiceInputModelTests() {
    runTest("settings_file_recovery") {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("voice-input.json")
        checkEqual(VoiceInputSettings.load(from: url), .defaultSettings)
        let broken = Data("{broken".utf8)
        try broken.write(to: url)
        checkEqual(VoiceInputSettings.load(from: url), VoiceInputSettings(enabled: false))
        checkEqual(VoiceInputSettings.load(from: url).enabled, false)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        checkEqual(files.count, 2)
        check(files.contains { $0.lastPathComponent != url.lastPathComponent && (try? Data(contentsOf: $0)) == broken })
        let repaired = VoiceInputSettings(enabled: false, driverMode: .bundled)
        try repaired.save(to: url)
        checkEqual(VoiceInputSettings.load(from: url), repaired)
        let empty = Data("{}".utf8)
        try empty.write(to: url)
        for _ in 0..<2 { checkEqual(VoiceInputSettings.load(from: url).enabled, false) }
        let backups = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        checkEqual(backups.count, 3)
        check(backups.contains { $0.lastPathComponent != url.lastPathComponent && (try? Data(contentsOf: $0)) == empty })
        let partial = Data(#"{"enabled":true,"driverMode":"bundled","tool":42}"#.utf8)
        try partial.write(to: url)
        checkEqual(VoiceInputSettings.load(from: url), VoiceInputSettings(enabled: false, driverMode: .bundled))
        try repaired.save(to: url)
        let saved = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        checkEqual(saved.count, 4)
        check(saved.contains { $0.lastPathComponent != url.lastPathComponent && (try? Data(contentsOf: $0)) == partial })

        let future = Data(#"{"schemaVersion":99,"enabled":true,"extra":1}"#.utf8)
        try future.write(to: url)
        checkEqual(XiaomiRemoteSettings.load(from: url).enabled, false)
        do {
            try XiaomiRemoteSettings.defaultSettings.save(to: url)
            check(false, "overwrote future settings")
        } catch {
            let original = try Data(contentsOf: url)
            checkEqual(original, future)
        }
    }

    runTest("voice_partial_settings") {
        let partial = VoiceInputSettings.parse(Data(#"{"enabled":false,"driverMode":"bundled","deviceUID":"keep","mode":"unknown","outputLevelPercent":1234}"#.utf8))
        checkEqual(partial, VoiceInputSettings(enabled: false, deviceUID: "keep", outputLevelPercent: 1000, driverMode: .bundled))
        checkEqual(VoiceInputSettings.parse(Data(#"{"driverMode":"bundled"}"#.utf8)), VoiceInputSettings(enabled: false, driverMode: .bundled))
        checkEqual(VoiceInputSettings.parse(Data(#"{"enabled":true,"tool":"typeless"}"#.utf8)), VoiceInputSettings(tool: .typeless))
        checkEqual(VoiceInputSettings.parse(Data(#"{"enabled":true,"schemaVersion":99}"#.utf8)).enabled, false)
    }

    runTest("voice_key_modes") {
        let expected: [(VoiceKeyMode, UInt16, UInt64, Bool, Bool)] = [
            (.function, 63, 0x800000, false, true),
            (.leftCommand, 55, 0x100000 | 0x8, true, false),
            (.rightCommand, 54, 0x100000 | 0x10, true, false),
            (.leftOption, 58, 0x80000 | 0x20, true, false),
            (.rightOption, 61, 0x80000 | 0x40, true, false),
        ]
        checkEqual(VoiceKeyMode.allCases.count, 6)
        for (mode, keyCode, flags, needsAX, usesHW) in expected {
            checkEqual(mode.keyCode, keyCode, "keyCode \(mode.rawValue)")
            checkEqual(mode.eventFlagsRawValue, flags, "flags \(mode.rawValue)")
            checkEqual(mode.fixedKeyCode, keyCode, "fixedKeyCode \(mode.rawValue)")
            checkEqual(mode.fixedEventFlagsRawValue, flags, "fixedFlags \(mode.rawValue)")
            checkEqual(mode.requiresAccessibility, needsAX, "accessibility \(mode.rawValue)")
            checkEqual(mode.usesHardwareMapping, usesHW, "hardware \(mode.rawValue)")
            check(!mode.displayName.isEmpty, "displayName \(mode.rawValue)")
            checkEqual(mode.id, mode.rawValue)
        }
        checkEqual(VoiceKeyMode.custom.fixedKeyCode, nil)
        checkEqual(VoiceKeyMode.custom.fixedEventFlagsRawValue, nil)
        check(VoiceKeyMode.custom.requiresAccessibility)
        check(!VoiceKeyMode.custom.usesHardwareMapping)
        checkEqual(VoiceKeyMode.custom.displayName, "自定义快捷键")

        let rightOption = RemoteKeyShortcut(keyCode: 61, modifierFlagsRawValue: RemoteModifier.option | 0x40, keyLabel: "⌥")
        let function = RemoteKeyShortcut(keyCode: 63, modifierFlagsRawValue: RemoteModifier.function, keyLabel: "fn")
        let rightCommand = RemoteKeyShortcut(keyCode: 54, modifierFlagsRawValue: RemoteModifier.command | 0x10, keyLabel: "⌘")
        let f5 = RemoteKeyShortcut(keyCode: 96, modifierFlagsRawValue: 0, keyLabel: "F5")
        checkEqual(VoiceKeyMode.fixedMode(for: rightOption), .rightOption)
        checkEqual(VoiceKeyMode.fixedMode(for: function), .function)
        checkEqual(VoiceKeyMode.fixedMode(for: rightCommand), .rightCommand)
        checkEqual(VoiceKeyMode.fixedMode(for: f5), nil)
        let fnSpace = RemoteKeyShortcut(keyCode: 49, modifierFlagsRawValue: RemoteModifier.function, keyLabel: "Space")
        checkEqual(VoiceKeyMode.fixedMode(for: fnSpace), nil)
    }

    runTest("voice_key_event_plan_modifiers_and_chords") {
        let f12 = ResolvedVoiceKey(mode: .custom, keyCode: 111, eventFlagsRawValue: 0, displayName: "F12")
        checkEqual(VoiceKeyEventPlan.events(for: f12, down: true), [
            VoiceKeyInjectedEvent(keyCode: 111, flagsRawValue: 0, isDown: true, isModifier: false),
        ])
        checkEqual(VoiceKeyEventPlan.events(for: f12, down: false), [
            VoiceKeyInjectedEvent(keyCode: 111, flagsRawValue: 0, isDown: false, isModifier: false),
        ])

        let leftControl = ResolvedVoiceKey(mode: .custom, keyCode: 59, eventFlagsRawValue: 0x40001, displayName: "⌃")
        checkEqual(VoiceKeyEventPlan.events(for: leftControl, down: true), [
            VoiceKeyInjectedEvent(keyCode: 59, flagsRawValue: 0x40001, isDown: true, isModifier: true),
        ])
        checkEqual(VoiceKeyEventPlan.events(for: leftControl, down: false), [
            VoiceKeyInjectedEvent(keyCode: 59, flagsRawValue: 0, isDown: false, isModifier: true),
        ])

        let rightOption = ResolvedVoiceKey(mode: .rightOption, keyCode: 61, eventFlagsRawValue: 0x80040, displayName: "右 Option")
        checkEqual(VoiceKeyEventPlan.events(for: rightOption, down: true), [
            VoiceKeyInjectedEvent(keyCode: 61, flagsRawValue: 0x80040, isDown: true, isModifier: true),
        ])
        checkEqual(VoiceKeyEventPlan.events(for: rightOption, down: false), [
            VoiceKeyInjectedEvent(keyCode: 61, flagsRawValue: 0, isDown: false, isModifier: true),
        ])

        let chord = ResolvedVoiceKey(mode: .custom, keyCode: 111, eventFlagsRawValue: 0xC0021, displayName: "⌃⌥F12")
        checkEqual(VoiceKeyEventPlan.events(for: chord, down: true), [
            VoiceKeyInjectedEvent(keyCode: 59, flagsRawValue: 0x40001, isDown: true, isModifier: true),
            VoiceKeyInjectedEvent(keyCode: 58, flagsRawValue: 0xC0021, isDown: true, isModifier: true),
            VoiceKeyInjectedEvent(keyCode: 111, flagsRawValue: 0xC0021, isDown: true, isModifier: false),
        ])
        checkEqual(VoiceKeyEventPlan.events(for: chord, down: false), [
            VoiceKeyInjectedEvent(keyCode: 111, flagsRawValue: 0xC0021, isDown: false, isModifier: false),
            VoiceKeyInjectedEvent(keyCode: 58, flagsRawValue: 0x40001, isDown: false, isModifier: true),
            VoiceKeyInjectedEvent(keyCode: 59, flagsRawValue: 0, isDown: false, isModifier: true),
        ])

        let fnSpace = ResolvedVoiceKey(mode: .custom, keyCode: 49, eventFlagsRawValue: 0x800000, displayName: "fn Space")
        checkEqual(VoiceKeyEventPlan.events(for: fnSpace, down: true), [
            VoiceKeyInjectedEvent(keyCode: 63, flagsRawValue: 0x800000, isDown: true, isModifier: true),
            VoiceKeyInjectedEvent(keyCode: 49, flagsRawValue: 0x800000, isDown: true, isModifier: false),
        ])
        checkEqual(VoiceKeyEventPlan.events(for: fnSpace, down: false), [
            VoiceKeyInjectedEvent(keyCode: 49, flagsRawValue: 0x800000, isDown: false, isModifier: false),
            VoiceKeyInjectedEvent(keyCode: 63, flagsRawValue: 0, isDown: false, isModifier: true),
        ])
    }

    runTest("voice_tool_and_mode_names") {
        for tool in VoiceInputTool.allCases {
            check(!tool.displayName.isEmpty, "tool name \(tool.rawValue)")
            checkEqual(tool.requiresFunctionTap, tool == .typeless)
        }
        for mode in VoiceInputMode.allCases {
            check(!mode.displayName.isEmpty, "mode name \(mode.rawValue)")
            checkEqual(mode.id, mode.rawValue)
        }
        for mode in VoiceDriverMode.allCases {
            check(!mode.displayName.isEmpty, "driver name \(mode.rawValue)")
            check(!mode.shortName.isEmpty, "driver short name \(mode.rawValue)")
            checkEqual(mode.id, mode.rawValue)
        }
        checkEqual(VoiceDriverMode.allCases.count, 2)
        checkEqual(VoiceInputTool.other.displayName, "其他")
        checkEqual(VoiceInputMode.dictation.displayName, "听写")
        checkEqual(VoiceInputMode.translate.displayName, "翻译")
        checkEqual(VoiceInputMode.ask.displayName, "提问")
        checkEqual(VoiceInputMode.custom.displayName, "自定义")
    }

    runTest("voice_trigger_plan_typeless_function") {
        let base = VoiceInputSettings(tool: .typeless, voiceKeyMode: .function)

        var dictation = base
        dictation.mode = .dictation
        let dictPlan = dictation.triggerPlan
        checkEqual(dictPlan.startShortcut, nil)
        checkEqual(dictPlan.stopsWithFunctionKey, true)
        checkEqual(dictPlan.requiresFunctionTap, true)

        var translate = base
        translate.mode = .translate
        let translatePlan = translate.triggerPlan
        checkEqual(translatePlan.startShortcut, VoiceShortcuts.typelessTranslateStart)
        checkEqual(translatePlan.stopsWithFunctionKey, true)
        checkEqual(translatePlan.requiresFunctionTap, true)

        var ask = base
        ask.mode = .ask
        let askPlan = ask.triggerPlan
        checkEqual(askPlan.startShortcut, VoiceShortcuts.typelessAskStart)
        checkEqual(askPlan.stopsWithFunctionKey, true)
        checkEqual(askPlan.requiresFunctionTap, true)

        let customShortcut = RemoteKeyShortcut(keyCode: 12, modifierFlagsRawValue: RemoteModifier.command, keyLabel: "Q")
        var custom = base
        custom.mode = .custom
        custom.customStartShortcut = customShortcut
        let customPlan = custom.triggerPlan
        checkEqual(customPlan.startShortcut, customShortcut)
        checkEqual(customPlan.stopsWithFunctionKey, false)
        checkEqual(customPlan.requiresFunctionTap, true)

        var customFn = base
        customFn.mode = .custom
        customFn.customStartShortcut = RemoteKeyShortcut(keyCode: 12, modifierFlagsRawValue: RemoteModifier.function | RemoteModifier.command, keyLabel: "Q")
        checkEqual(customFn.triggerPlan.stopsWithFunctionKey, true)

        var customNil = base
        customNil.mode = .custom
        customNil.customStartShortcut = nil
        checkEqual(customNil.triggerPlan.startShortcut, nil)
        checkEqual(customNil.triggerPlan.stopsWithFunctionKey, true)
        checkEqual(customNil.triggerPlan.requiresFunctionTap, true)
    }

    runTest("voice_trigger_plan_other_and_non_function") {
        for tool in [VoiceInputTool.other, .vokie] {
            for mode in VoiceInputMode.allCases {
                let settings = VoiceInputSettings(tool: tool, mode: mode, voiceKeyMode: .function)
                checkEqual(settings.triggerPlan, .hold, "hold \(tool.rawValue)/\(mode.rawValue)")
                checkEqual(settings.requiresFunctionTap, false)
            }
        }
        for keyMode in VoiceKeyMode.allCases where keyMode != .function {
            for mode in VoiceInputMode.allCases {
                let settings = VoiceInputSettings(tool: .typeless, mode: mode, voiceKeyMode: keyMode)
                checkEqual(settings.triggerPlan, .hold, "non-fn hold \(keyMode.rawValue)/\(mode.rawValue)")
                checkEqual(settings.requiresFunctionTap, false)
            }
        }
        checkEqual(VoiceTriggerPlan.hold.startShortcut, nil)
        checkEqual(VoiceTriggerPlan.hold.stopsWithFunctionKey, false)
        checkEqual(VoiceTriggerPlan.hold.requiresFunctionTap, false)
    }

    runTest("voice_settings_flags_and_defaults") {
        let defaults = VoiceInputSettings.defaultSettings
        checkEqual(defaults.enabled, true)
        checkEqual(defaults.tool, .other)
        checkEqual(defaults.mode, .dictation)
        checkEqual(defaults.customStartShortcut, nil)
        checkEqual(defaults.voiceKeyMode, .function)
        checkEqual(defaults.voiceCustomShortcut, nil)
        checkEqual(defaults.voiceKeyDisplayName, "Fn/地球键")
        checkEqual(defaults.driverMode, .bundled)
        checkEqual(defaults.deviceUID, "")
        checkEqual(defaults.outputLevelPercent, 100)
        checkEqual(defaults.autoSwitchInputSource, false)
        checkEqual(defaults.targetInputSourceID, "")

        let typelessFn = VoiceInputSettings(tool: .typeless, voiceKeyMode: .function)
        checkEqual(typelessFn.requiresFunctionTap, true)
        checkEqual(typelessFn.needsNeutralVoiceKey, true)

        let otherFn = VoiceInputSettings(tool: .other, voiceKeyMode: .function)
        checkEqual(otherFn.requiresFunctionTap, false)
        checkEqual(otherFn.needsNeutralVoiceKey, false)

        let vokieFn = VoiceInputSettings(tool: .vokie, voiceKeyMode: .function)
        checkEqual(vokieFn.requiresFunctionTap, false)
        checkEqual(vokieFn.needsNeutralVoiceKey, false)

        let typelessLeft = VoiceInputSettings(tool: .typeless, voiceKeyMode: .leftCommand)
        checkEqual(typelessLeft.requiresFunctionTap, false)
        checkEqual(typelessLeft.needsNeutralVoiceKey, true)

        let otherOption = VoiceInputSettings(tool: .other, voiceKeyMode: .rightOption)
        checkEqual(otherOption.requiresFunctionTap, false)
        checkEqual(otherOption.needsNeutralVoiceKey, true)

        let f5 = RemoteKeyShortcut(keyCode: 96, modifierFlagsRawValue: 0, keyLabel: "F5")
        let custom = VoiceInputSettings(tool: .typeless, voiceKeyMode: .custom, voiceCustomShortcut: f5)
        checkEqual(custom.requiresFunctionTap, false)
        checkEqual(custom.needsNeutralVoiceKey, true)
        checkEqual(custom.triggerPlan, .hold)
        checkEqual(custom.voiceKeyDisplayName, "F5")
        checkEqual(custom.resolvedVoiceKey, ResolvedVoiceKey(mode: .custom, keyCode: 96, eventFlagsRawValue: 0, displayName: "F5"))
        let unresolved = VoiceInputSettings(voiceKeyMode: .custom)
        checkEqual(unresolved.resolvedVoiceKey, nil)
        checkEqual(unresolved.voiceKeyDisplayName, "自定义（未录制）")
    }

    runTest("voice_settings_json_roundtrip_and_fallback") {
        let shortcut = RemoteKeyShortcut(keyCode: 12, modifierFlagsRawValue: RemoteModifier.function, keyLabel: "Q")
        let original = VoiceInputSettings(
            enabled: false,
            tool: .typeless,
            mode: .custom,
            customStartShortcut: shortcut,
            voiceKeyMode: .rightCommand,
            deviceUID: "BlackHole2ch_UID",
            outputLevelPercent: 250,
            autoSwitchInputSource: true,
            targetInputSourceID: "com.apple.keylayout.ABC",
            driverMode: .bundled
        )
        let parsed = VoiceInputSettings.parse(original.jsonData())
        checkEqual(parsed, original)

        // Unknown fields are tolerated.
        let jsonWithExtra = """
        {"enabled":true,"tool":"other","mode":"ask","voiceKeyMode":"fn","deviceUID":"","outputLevelPercent":120,"autoSwitchInputSource":false,"targetInputSourceID":"","futureField":123}
        """
        let tolerant = VoiceInputSettings.parse(Data(jsonWithExtra.utf8))
        checkEqual(tolerant.tool, .other)
        checkEqual(tolerant.mode, .ask)
        checkEqual(tolerant.outputLevelPercent, 120)
        checkEqual(tolerant.driverMode, .bundled, "blank legacy JSON defaults to bundled driver")

        let legacyExternal = """
        {"enabled":true,"tool":"other","mode":"dictation","voiceKeyMode":"fn","deviceUID":"BlackHole2ch_UID","outputLevelPercent":100,"autoSwitchInputSource":false,"targetInputSourceID":""}
        """
        checkEqual(
            VoiceInputSettings.parse(Data(legacyExternal.utf8)).driverMode,
            .existing,
            "legacy JSON with explicit external deviceUID keeps existing driver"
        )

        let bundledJSON = String(data: original.jsonData(), encoding: .utf8) ?? ""
        check(bundledJSON.contains("\"driverMode\" : \"bundled\""), "driverMode is persisted")

        let f5 = RemoteKeyShortcut(keyCode: 96, modifierFlagsRawValue: 0, keyLabel: "F5")
        let customSettings = VoiceInputSettings(voiceKeyMode: .custom, voiceCustomShortcut: f5)
        let customParsed = VoiceInputSettings.parse(customSettings.jsonData())
        checkEqual(customParsed, customSettings)
        checkEqual(customParsed.voiceCustomShortcut, f5)
        let legacyCustomMode = VoiceInputSettings.parse(Data("{\"enabled\":true,\"tool\":\"other\",\"mode\":\"dictation\",\"voiceKeyMode\":\"custom\",\"deviceUID\":\"\",\"outputLevelPercent\":100,\"autoSwitchInputSource\":false,\"targetInputSourceID\":\"\"}".utf8))
        checkEqual(legacyCustomMode.voiceKeyMode, .custom)
        checkEqual(legacyCustomMode.voiceCustomShortcut, nil)
        checkEqual(legacyCustomMode.resolvedVoiceKey, nil)

        let broken = Data("{not valid json".utf8)
        checkEqual(VoiceInputSettings.parse(broken), VoiceInputSettings(enabled: false))
        let wrongShape = Data("{\"enabled\":\"yes\"}".utf8)
        checkEqual(VoiceInputSettings.parse(wrongShape), VoiceInputSettings(enabled: false))

        // Clamp in init and parse.
        checkEqual(VoiceInputSettings(outputLevelPercent: -5).outputLevelPercent, 0)
        checkEqual(VoiceInputSettings(outputLevelPercent: 5000).outputLevelPercent, 1000)
        let over = VoiceInputSettings.parse(Data("{\"enabled\":true,\"tool\":\"other\",\"mode\":\"dictation\",\"voiceKeyMode\":\"fn\",\"deviceUID\":\"\",\"outputLevelPercent\":9999,\"autoSwitchInputSource\":false,\"targetInputSourceID\":\"\"}".utf8))
        checkEqual(over.outputLevelPercent, 1000)
        let under = VoiceInputSettings.parse(Data("{\"enabled\":true,\"tool\":\"other\",\"mode\":\"dictation\",\"voiceKeyMode\":\"fn\",\"deviceUID\":\"\",\"outputLevelPercent\":-9,\"autoSwitchInputSource\":false,\"targetInputSourceID\":\"\"}".utf8))
        checkEqual(under.outputLevelPercent, 0)
    }

    runTest("voice_shortcuts_constants") {
        checkEqual(VoiceShortcuts.fnTap.keyCode, 63)
        checkEqual(VoiceShortcuts.fnTap.modifierFlagsRawValue, RemoteModifier.function)
        checkEqual(VoiceShortcuts.fnTap.keyLabel, "fn")

        checkEqual(VoiceShortcuts.typelessTranslateStart.keyCode, 56)
        checkEqual(VoiceShortcuts.typelessTranslateStart.modifierFlagsRawValue, RemoteModifier.function | RemoteModifier.shift)
        checkEqual(VoiceShortcuts.typelessTranslateStart.keyLabel, "Shift")

        checkEqual(VoiceShortcuts.typelessAskStart.keyCode, 49)
        checkEqual(VoiceShortcuts.typelessAskStart.modifierFlagsRawValue, RemoteModifier.function)
        checkEqual(VoiceShortcuts.typelessAskStart.keyLabel, "Space")
    }
}
