import Foundation
import OrangeBeamCore

/// Shared storage for preferences, control recovery and the single-instance lock.
enum AppStorage {
    /// Support directory with one override: ORANGE_BEAM_SUPPORT_DIR redirects
    /// settings, the crash-recovery record and the instance lock, which keeps
    /// offline checks and a portable copy from touching the installed app.
    static func supportDir(_ product: String) -> URL? {
        if let override = ProcessInfo.processInfo.environment["ORANGE_BEAM_SUPPORT_DIR"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent(product, isDirectory: true)
    }

    private static var settingsURL: URL? {
        supportDir("Orange Beam")?.appendingPathComponent("settings.conf")
    }

    private static var unrestoredURL: URL? {
        supportDir("Orange Beam")?.appendingPathComponent("diverted-controls.txt")
    }

    static var xiaomiSettingsURL: URL? {
        supportDir("Orange Beam")?.appendingPathComponent("xiaomi-remote.json")
    }

    static var voiceSettingsURL: URL? {
        supportDir("Orange Beam")?.appendingPathComponent("voice-input.json")
    }

    static var xiaomiHIDRecoveryURL: URL? {
        supportDir("Orange Beam")?.appendingPathComponent("xiaomi-hid-recovery.json")
    }

    /// Carry settings and leftover records over from the former product name.
    static func migrateSupportDir() {
        guard let old = supportDir("Spotlight RS"),
              let new = supportDir("Orange Beam")
        else { return }
        do {
            if try migrateDir(old: old, new: new) {
                logStandardError("SETTINGS migrated from \(old.path)")
            }
        } catch let error {
            logStandardError("SETTINGS migration failed: \(errorMessage(error))")
        }
    }

    static func loadSettings() -> Settings {
        guard let url = settingsURL,
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return Settings() }
        return Settings.parse(text)
    }

    static func saveSettings(_ settings: Settings) throws {
        guard let url = settingsURL else { throw MessageError("找不到应用支持目录") }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try settings.serialize().write(to: url, atomically: true, encoding: .utf8)
    }

    static func loadXiaomiSettings() -> XiaomiRemoteSettings {
        guard let url = xiaomiSettingsURL,
              let data = try? Data(contentsOf: url)
        else { return .defaultSettings }
        let parsed = XiaomiRemoteSettings.parse(data)
        if let raw = try? JSONDecoder().decode(XiaomiRemoteSettings.self, from: data), raw != parsed {
            try? saveXiaomiSettings(parsed)
        }
        return parsed
    }

    static func saveXiaomiSettings(_ settings: XiaomiRemoteSettings) throws {
        guard let url = xiaomiSettingsURL else { throw MessageError("找不到小米遥控器设置目录") }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try settings.jsonData().write(to: url, options: .atomic)
    }

    static func loadVoiceSettings() -> VoiceInputSettings {
        guard let url = voiceSettingsURL,
              let data = try? Data(contentsOf: url)
        else { return .defaultSettings }
        return VoiceInputSettings.parse(data)
    }

    static func saveVoiceSettings(_ settings: VoiceInputSettings) throws {
        guard let url = voiceSettingsURL else { throw MessageError("找不到语音输入设置目录") }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try settings.jsonData().write(to: url, options: .atomic)
    }

    static func loadUnrestored() -> Unrestored {
        guard let url = unrestoredURL,
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return [] }
        return parseUnrestored(text)
    }

    static func saveUnrestored(_ items: Unrestored) throws {
        guard let url = unrestoredURL else { throw MessageError("找不到按键恢复目录") }
        try writeUnrestored(items, to: url)
    }

    static func writeUnrestored(_ items: Unrestored, to url: URL) throws {
        let manager = FileManager.default
        if items.isEmpty {
            if manager.fileExists(atPath: url.path) { try manager.removeItem(at: url) }
        } else {
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try formatUnrestored(items).write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
