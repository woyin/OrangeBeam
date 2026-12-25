import Carbon
import Foundation

struct VoiceInputSource: Identifiable, Equatable {
    let id: String
    let name: String
}

enum InputSourceSwitcher {
    static func enabledInputSources() -> [VoiceInputSource] {
        let properties: [String: Any] = [
            kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
            kTISPropertyInputSourceIsSelectCapable as String: true,
        ]
        guard let rawList = TISCreateInputSourceList(properties as CFDictionary, false)?
            .takeRetainedValue() as? [TISInputSource] else {
            return []
        }

        var seen = Set<String>()
        var sources: [VoiceInputSource] = []
        for source in rawList {
            guard let id = stringProperty(kTISPropertyInputSourceID, of: source),
                  !id.isEmpty,
                  !seen.contains(id) else {
                continue
            }
            let name = stringProperty(kTISPropertyLocalizedName, of: source) ?? id
            seen.insert(id)
            sources.append(VoiceInputSource(id: id, name: name))
        }
        return sources.sorted {
            if $0.name == $1.name { return $0.id < $1.id }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    static func currentInputSourceID() -> String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
            return nil
        }
        return stringProperty(kTISPropertyInputSourceID, of: source)
    }

    static func selectInputSource(id: String) -> Bool {
        guard let source = findInputSource(id: id) else { return false }
        return TISSelectInputSource(source) == noErr
    }

    static func restoreInputSource(id: String) -> Bool {
        guard !id.isEmpty else { return false }
        return selectInputSource(id: id)
    }

    private static func findInputSource(id: String) -> TISInputSource? {
        guard !id.isEmpty else { return nil }
        let properties: [String: Any] = [
            kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
            kTISPropertyInputSourceIsSelectCapable as String: true,
            kTISPropertyInputSourceID as String: id,
        ]
        guard let rawList = TISCreateInputSourceList(properties as CFDictionary, false)?
            .takeRetainedValue() as? [TISInputSource] else {
            return nil
        }
        return rawList.first
    }

    private static func stringProperty(_ key: CFString, of source: TISInputSource) -> String? {
        guard let value = TISGetInputSourceProperty(source, key) else { return nil }
        return (Unmanaged<CFString>.fromOpaque(value).takeUnretainedValue() as String)
    }
}
