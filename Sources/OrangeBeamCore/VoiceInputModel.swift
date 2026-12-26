import Foundation

public enum VoiceKeyMode: String, CaseIterable, Codable, Identifiable {
    case function = "fn"
    case leftCommand = "left_command"
    case rightCommand = "right_command"
    case leftOption = "left_option"
    case rightOption = "right_option"
    case custom = "custom"

    public var id: String { rawValue }

    public var fixedKeyCode: UInt16? {
        switch self {
        case .function: return 63
        case .leftCommand: return 55
        case .rightCommand: return 54
        case .leftOption: return 58
        case .rightOption: return 61
        case .custom: return nil
        }
    }

    public var fixedEventFlagsRawValue: UInt64? {
        switch self {
        case .function:
            return 0x800000
        case .leftCommand:
            return 0x100000 | 0x8
        case .rightCommand:
            return 0x100000 | 0x10
        case .leftOption:
            return 0x80000 | 0x20
        case .rightOption:
            return 0x80000 | 0x40
        case .custom:
            return nil
        }
    }

    public var keyCode: UInt16 { fixedKeyCode ?? 0 }
    public var eventFlagsRawValue: UInt64 { fixedEventFlagsRawValue ?? 0 }

    public var displayName: String {
        switch self {
        case .function: return "Fn/地球键"
        case .leftCommand: return "左 Command"
        case .rightCommand: return "右 Command"
        case .leftOption: return "左 Option"
        case .rightOption: return "右 Option"
        case .custom: return "自定义快捷键"
        }
    }

    public var requiresAccessibility: Bool {
        self != .function
    }

    public var usesHardwareMapping: Bool {
        self == .function
    }

    /// Recognize the fixed voice-key modes when the recorder captured a
    /// standalone modifier key, so device-specific flags and Fn-tap semantics
    /// stay intact.
    public static func fixedMode(for shortcut: RemoteKeyShortcut) -> VoiceKeyMode? {
        let generic = shortcut.modifierFlagsRawValue
            & (RemoteModifier.control | RemoteModifier.option | RemoteModifier.shift | RemoteModifier.command | RemoteModifier.function)
        switch shortcut.keyCode {
        case 63:
            return generic == RemoteModifier.function ? .function : nil
        case 55:
            return generic == RemoteModifier.command ? .leftCommand : nil
        case 54:
            return generic == RemoteModifier.command ? .rightCommand : nil
        case 58:
            return generic == RemoteModifier.option ? .leftOption : nil
        case 61:
            return generic == RemoteModifier.option ? .rightOption : nil
        default:
            return nil
        }
    }
}

public struct ResolvedVoiceKey: Equatable {
    public let mode: VoiceKeyMode
    public let keyCode: UInt16
    public let eventFlagsRawValue: UInt64
    public let displayName: String

    public init(mode: VoiceKeyMode, keyCode: UInt16, eventFlagsRawValue: UInt64, displayName: String) {
        self.mode = mode
        self.keyCode = keyCode
        self.eventFlagsRawValue = eventFlagsRawValue
        self.displayName = displayName
    }
}

public struct VoiceKeyInjectedEvent: Equatable {
    public let keyCode: UInt16
    public let flagsRawValue: UInt64
    public let isDown: Bool
    public let isModifier: Bool

    public init(keyCode: UInt16, flagsRawValue: UInt64, isDown: Bool, isModifier: Bool) {
        self.keyCode = keyCode
        self.flagsRawValue = flagsRawValue
        self.isDown = isDown
        self.isModifier = isModifier
    }
}

/// Expand a voice trigger into the ordered modifier/key edges a real keyboard
/// would produce. Modifier-only triggers emit only flagsChanged edges; chords
/// press modifiers, hold the primary key, then release in reverse order.
public enum VoiceKeyEventPlan {
    private struct ModifierFamily {
        let generic: UInt64
        let leftKey: UInt16
        let rightKey: UInt16?
        let leftBit: UInt64
        let rightBit: UInt64
    }

    private struct SelectedModifier {
        let generic: UInt64
        let deviceBit: UInt64
        let keyCode: UInt16
    }

    private static let families: [ModifierFamily] = [
        ModifierFamily(generic: UInt64(RemoteModifier.function), leftKey: 63, rightKey: nil, leftBit: 0, rightBit: 0),
        ModifierFamily(generic: UInt64(RemoteModifier.control), leftKey: 59, rightKey: 62, leftBit: 0x1, rightBit: 0x2000),
        ModifierFamily(generic: UInt64(RemoteModifier.option), leftKey: 58, rightKey: 61, leftBit: 0x20, rightBit: 0x40),
        ModifierFamily(generic: UInt64(RemoteModifier.shift), leftKey: 56, rightKey: 60, leftBit: 0x2, rightBit: 0x4),
        ModifierFamily(generic: UInt64(RemoteModifier.command), leftKey: 55, rightKey: 54, leftBit: 0x8, rightBit: 0x10),
    ]

    private static let modifierKeyCodes: Set<UInt16> = [63, 59, 62, 58, 61, 56, 60, 55, 54]

    private static func selectedModifiers(for key: ResolvedVoiceKey) -> [SelectedModifier] {
        let flags = key.eventFlagsRawValue
        var result: [SelectedModifier] = []
        for family in families {
            let keyIsLeft = key.keyCode == family.leftKey
            let keyIsRight = family.rightKey.map { key.keyCode == $0 } ?? false
            let hasGeneric = (flags & family.generic) != 0
            guard hasGeneric || keyIsLeft || keyIsRight else { continue }
            let keyCode: UInt16
            if keyIsLeft {
                keyCode = family.leftKey
            } else if keyIsRight, let right = family.rightKey {
                keyCode = right
            } else if let right = family.rightKey, (flags & family.rightBit) != 0 {
                keyCode = right
            } else {
                keyCode = family.leftKey
            }
            let deviceBit = keyCode == family.leftKey ? family.leftBit : family.rightBit
            result.append(SelectedModifier(generic: family.generic, deviceBit: deviceBit, keyCode: keyCode))
        }
        return result
    }

    public static func events(for key: ResolvedVoiceKey, down: Bool) -> [VoiceKeyInjectedEvent] {
        let modifiers = selectedModifiers(for: key)
        guard !modifiers.isEmpty else {
            return [VoiceKeyInjectedEvent(
                keyCode: key.keyCode,
                flagsRawValue: key.eventFlagsRawValue,
                isDown: down,
                isModifier: false
            )]
        }
        let modifierOnly = modifierKeyCodes.contains(key.keyCode)
        var fullFlags = key.eventFlagsRawValue
        for modifier in modifiers {
            fullFlags |= modifier.generic | modifier.deviceBit
        }

        var result: [VoiceKeyInjectedEvent] = []
        if down {
            var cumulative: UInt64 = 0
            for modifier in modifiers {
                cumulative |= modifier.generic | modifier.deviceBit
                result.append(VoiceKeyInjectedEvent(
                    keyCode: modifier.keyCode,
                    flagsRawValue: cumulative,
                    isDown: true,
                    isModifier: true
                ))
            }
            if !modifierOnly {
                result.append(VoiceKeyInjectedEvent(
                    keyCode: key.keyCode,
                    flagsRawValue: fullFlags,
                    isDown: true,
                    isModifier: false
                ))
            }
            return result
        }

        if !modifierOnly {
            result.append(VoiceKeyInjectedEvent(
                keyCode: key.keyCode,
                flagsRawValue: fullFlags,
                isDown: false,
                isModifier: false
            ))
        }
        var remaining = fullFlags
        for modifier in modifiers.reversed() {
            remaining &= ~(modifier.generic | modifier.deviceBit)
            result.append(VoiceKeyInjectedEvent(
                keyCode: modifier.keyCode,
                flagsRawValue: remaining,
                isDown: false,
                isModifier: true
            ))
        }
        return result
    }
}

public enum VoiceInputTool: String, CaseIterable, Codable, Identifiable {
    case vokie
    case typeless
    case other

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .vokie: return "Vokie"
        case .typeless: return "Typeless"
        case .other: return "其他"
        }
    }

    public var requiresFunctionTap: Bool {
        self == .typeless
    }
}

public enum VoiceInputMode: String, CaseIterable, Codable, Identifiable {
    case dictation
    case translate
    case ask
    case custom

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .dictation: return "听写"
        case .translate: return "翻译"
        case .ask: return "提问"
        case .custom: return "自定义"
        }
    }
}

public struct VoiceTriggerPlan: Equatable {
    public let startShortcut: RemoteKeyShortcut?
    public let stopsWithFunctionKey: Bool
    public let requiresFunctionTap: Bool

    public init(startShortcut: RemoteKeyShortcut?, stopsWithFunctionKey: Bool, requiresFunctionTap: Bool) {
        self.startShortcut = startShortcut
        self.stopsWithFunctionKey = stopsWithFunctionKey
        self.requiresFunctionTap = requiresFunctionTap
    }

    public static let hold = VoiceTriggerPlan(
        startShortcut: nil,
        stopsWithFunctionKey: false,
        requiresFunctionTap: false
    )
}

public enum VoiceDriverMode: String, CaseIterable, Codable, Identifiable {
    /// The open-source virtual audio driver shipped inside Orange Beam.
    case bundled
    /// Mature external virtual audio driver (BlackHole 2ch / MiRemoteV 2ch).
    case existing

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .existing: return "现有驱动（BlackHole / MiRemoteV）"
        case .bundled: return "橙现自带驱动（全开源）"
        }
    }

    public var shortName: String {
        switch self {
        case .existing: return "现有驱动"
        case .bundled: return "橙现驱动"
        }
    }
}

// Both settings files are unversioned in older releases. Never rewrite a newer schema.
package protocol StoredSettings: Codable, Equatable {
    static var defaultSettings: Self { get }
    var enabled: Bool { get set }
    func normalizedSettings() -> Self
}

private final class SettingsRecovery {
    static let key = CodingUserInfoKey(rawValue: "settingsRecovery")!
    var damaged = false
}

extension KeyedDecodingContainer {
    func field<T: Decodable>(_ key: Key, in decoder: Decoder, default fallback: T) -> T {
        guard contains(key) else { return fallback }
        do { return try decode(T.self, forKey: key) }
        catch {
            (decoder.userInfo[SettingsRecovery.key] as? SettingsRecovery)?.damaged = true
            return fallback
        }
    }
}

private enum SettingsFileError: LocalizedError {
    case unsupportedVersion
    var errorDescription: String? { "设置文件版本不受支持，已保留原文件" }
}

extension StoredSettings {
    private static var disabled: Self {
        var settings = defaultSettings
        settings.enabled = false
        return settings
    }

    private static func decodeSettings(_ data: Data) throws -> (value: Self, damaged: Bool) {
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let object, !object.isEmpty else { return (disabled, true) }
        for key in ["schemaVersion", "version"] {
            if let value = object[key], !["0", "1"].contains(String(describing: value)) {
                throw SettingsFileError.unsupportedVersion
            }
        }
        let decoder = JSONDecoder()
        let recovery = SettingsRecovery()
        decoder.userInfo[SettingsRecovery.key] = recovery
        guard var value = try? decoder.decode(Self.self, from: data) else { return (disabled, true) }
        if recovery.damaged { value.enabled = false }
        return (value, recovery.damaged)
    }

    static func parseSettings(_ data: Data) -> Self {
        (try? decodeSettings(data).value.normalizedSettings()) ?? disabled
    }

    private static func read(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    // Keep the original in place so a restart cannot mistake corruption for first launch.
    private static func backup(_ data: Data, at url: URL) throws {
        var index = 0
        var target = url.appendingPathExtension("corrupt")
        while let previous = try read(target) {
            if previous == data { return }
            index += 1
            target = url.appendingPathExtension("corrupt-\(index)")
        }
        try data.write(to: target, options: .withoutOverwriting)
    }

    package static func load(from url: URL?) -> Self {
        guard let url else { return disabled }
        do {
            guard let data = try read(url) else { return defaultSettings }
            let (value, damaged) = try decodeSettings(data)
            let normalized = value.normalizedSettings()
            if damaged { try? backup(data, at: url) }
            else if normalized != value { try? normalized.save(to: url) }
            return normalized
        } catch { return disabled }
    }

    package func save(to url: URL) throws {
        if let existing = try Self.read(url), try Self.decodeSettings(existing).damaged {
            try Self.backup(existing, at: url)
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

public struct VoiceInputSettings: StoredSettings {
    public var enabled: Bool
    public var tool: VoiceInputTool
    public var mode: VoiceInputMode
    public var customStartShortcut: RemoteKeyShortcut?
    public var voiceKeyMode: VoiceKeyMode
    public var voiceCustomShortcut: RemoteKeyShortcut?
    public var driverMode: VoiceDriverMode
    public var deviceUID: String
    public var outputLevelPercent: Int
    public var autoSwitchInputSource: Bool
    public var targetInputSourceID: String

    public init(
        enabled: Bool = true,
        tool: VoiceInputTool = .other,
        mode: VoiceInputMode = .dictation,
        customStartShortcut: RemoteKeyShortcut? = nil,
        voiceKeyMode: VoiceKeyMode = .function,
        voiceCustomShortcut: RemoteKeyShortcut? = nil,
        deviceUID: String = "",
        outputLevelPercent: Int = 100,
        autoSwitchInputSource: Bool = false,
        targetInputSourceID: String = "",
        driverMode: VoiceDriverMode = .bundled
    ) {
        self.enabled = enabled
        self.tool = tool
        self.mode = mode
        self.customStartShortcut = customStartShortcut
        self.voiceKeyMode = voiceKeyMode
        self.voiceCustomShortcut = voiceCustomShortcut
        self.driverMode = driverMode
        self.deviceUID = deviceUID
        self.outputLevelPercent = VoiceInputSettings.clampLevel(outputLevelPercent)
        self.autoSwitchInputSource = autoSwitchInputSource
        self.targetInputSourceID = targetInputSourceID
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, tool, mode, customStartShortcut, voiceKeyMode, voiceCustomShortcut, driverMode
        case deviceUID, outputLevelPercent, autoSwitchInputSource, targetInputSourceID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let deviceUID = c.field(.deviceUID, in: decoder, default: "")
        // Legacy configs without driverMode that already chose an external
        // device keep .existing; fresh or blank configs default to .bundled.
        let fallbackMode: VoiceDriverMode = deviceUID.isEmpty ? .bundled : .existing
        self.init(
            enabled: c.field(.enabled, in: decoder, default: false),
            tool: c.field(.tool, in: decoder, default: .other),
            mode: c.field(.mode, in: decoder, default: .dictation),
            customStartShortcut: c.field(.customStartShortcut, in: decoder, default: nil),
            voiceKeyMode: c.field(.voiceKeyMode, in: decoder, default: .function),
            voiceCustomShortcut: c.field(.voiceCustomShortcut, in: decoder, default: nil),
            deviceUID: deviceUID,
            outputLevelPercent: c.field(.outputLevelPercent, in: decoder, default: 100),
            autoSwitchInputSource: c.field(.autoSwitchInputSource, in: decoder, default: false),
            targetInputSourceID: c.field(.targetInputSourceID, in: decoder, default: ""),
            driverMode: c.field(.driverMode, in: decoder, default: fallbackMode)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(enabled, forKey: .enabled)
        try container.encode(tool, forKey: .tool)
        try container.encode(mode, forKey: .mode)
        try container.encodeIfPresent(customStartShortcut, forKey: .customStartShortcut)
        try container.encode(voiceKeyMode, forKey: .voiceKeyMode)
        try container.encodeIfPresent(voiceCustomShortcut, forKey: .voiceCustomShortcut)
        try container.encode(driverMode, forKey: .driverMode)
        try container.encode(deviceUID, forKey: .deviceUID)
        try container.encode(outputLevelPercent, forKey: .outputLevelPercent)
        try container.encode(autoSwitchInputSource, forKey: .autoSwitchInputSource)
        try container.encode(targetInputSourceID, forKey: .targetInputSourceID)
    }

    private static func clampLevel(_ value: Int) -> Int {
        min(max(value, 0), 1000)
    }

    public static let defaultSettings = VoiceInputSettings()

    public func jsonData() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? encoder.encode(self)) ?? Data()
    }

    public static func parse(_ data: Data) -> VoiceInputSettings { parseSettings(data) }

    package func normalizedSettings() -> Self { self }

    public var requiresFunctionTap: Bool {
        tool == .typeless && voiceKeyMode == .function
    }

    public var triggerPlan: VoiceTriggerPlan {
        guard tool == .typeless && voiceKeyMode == .function else {
            return .hold
        }
        switch mode {
        case .dictation:
            return VoiceTriggerPlan(
                startShortcut: nil,
                stopsWithFunctionKey: true,
                requiresFunctionTap: true
            )
        case .translate:
            return VoiceTriggerPlan(
                startShortcut: VoiceShortcuts.typelessTranslateStart,
                stopsWithFunctionKey: true,
                requiresFunctionTap: true
            )
        case .ask:
            return VoiceTriggerPlan(
                startShortcut: VoiceShortcuts.typelessAskStart,
                stopsWithFunctionKey: true,
                requiresFunctionTap: true
            )
        case .custom:
            let shortcut = customStartShortcut
            let usesFunction = shortcut.map { ($0.modifierFlagsRawValue & RemoteModifier.function) != 0 } ?? true
            return VoiceTriggerPlan(
                startShortcut: shortcut,
                stopsWithFunctionKey: usesFunction,
                requiresFunctionTap: true
            )
        }
    }

    public var needsNeutralVoiceKey: Bool {
        requiresFunctionTap || voiceKeyMode != .function
    }

    public var voiceKeyDisplayName: String {
        if voiceKeyMode == .custom {
            return voiceCustomShortcut?.displayName ?? "自定义（未录制）"
        }
        return voiceKeyMode.displayName
    }

    public var resolvedVoiceKey: ResolvedVoiceKey? {
        switch voiceKeyMode {
        case .custom:
            guard let shortcut = voiceCustomShortcut else { return nil }
            return ResolvedVoiceKey(
                mode: .custom,
                keyCode: shortcut.keyCode,
                eventFlagsRawValue: UInt64(shortcut.modifierFlagsRawValue),
                displayName: shortcut.displayName
            )
        default:
            guard let keyCode = voiceKeyMode.fixedKeyCode,
                  let flags = voiceKeyMode.fixedEventFlagsRawValue else { return nil }
            return ResolvedVoiceKey(
                mode: voiceKeyMode,
                keyCode: keyCode,
                eventFlagsRawValue: flags,
                displayName: voiceKeyMode.displayName
            )
        }
    }
}

public enum VoiceShortcuts {
    public static let fnTap = RemoteKeyShortcut(
        keyCode: 63,
        modifierFlagsRawValue: RemoteModifier.function,
        keyLabel: "fn"
    )
    public static let typelessTranslateStart = RemoteKeyShortcut(
        keyCode: 56,
        modifierFlagsRawValue: RemoteModifier.function | RemoteModifier.shift,
        keyLabel: "Shift"
    )
    public static let typelessAskStart = RemoteKeyShortcut(
        keyCode: 49,
        modifierFlagsRawValue: RemoteModifier.function,
        keyLabel: "Space"
    )
}
