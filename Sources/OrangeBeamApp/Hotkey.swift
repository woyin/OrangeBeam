import Carbon
import Foundation
import OrangeBeamCore

/// Carbon hot keys register only our exact shortcuts; no global keyboard monitor.
final class HotkeyManager {
    /// Hot key ids passed to the callback.
    static let emergencyHideID: UInt32 = 2
    static let escapeID: UInt32 = 3

    private static let signature: OSType = 0x53705253 // "SpRS"
    private static let keyCodeH: UInt32 = 4
    /// Control + Option + Command, the ANSI H emergency hide.
    private static let emergencyModifiers: UInt32 = 0x1900
    private static let keyCodeEscape: UInt32 = 53
    private static let eventClassKeyboard: OSType = 0x6b657962 // "keyb"
    private static let keyboardEventKind: UInt32 = 6
    private static let eventParamDirectObject: OSType = 0x2d2d2d2d // "----"
    private static let typeEventHotKeyID: OSType = 0x686b6964 // "hkid"

    private var eventHandler: EventHandlerRef?
    private var keys: [EventHotKeyRef] = []
    /// Escape, registered only while an effect lingers on screen.
    private var escapeKey: EventHotKeyRef?
    private let callback: (UInt32) -> Void

    init(callback: @escaping (UInt32) -> Void) throws {
        self.callback = callback

        let target = GetApplicationEventTarget()
        var eventType = EventTypeSpec(
            eventClass: Self.eventClassKeyboard,
            eventKind: Self.keyboardEventKind
        )
        var handler: EventHandlerRef?
        let installStatus = InstallEventHandler(
            target,
            orangeBeamHotKeyHandler,
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &handler
        )
        if installStatus != noErr {
            throw MessageError("快捷键初始化失败：\(installStatus)")
        }
        eventHandler = handler

        // Only an emergency hide: ANSI H with Control+Option+Command, avoiding
        // macOS's standard Command+Option+H (Hide Others). The app takes no
        // other global shortcut, so presentation apps keep theirs (e.g. Keynote
        // uses Command+Option+P to play).
        var key: EventHotKeyRef?
        let status = RegisterEventHotKey(
            Self.keyCodeH,
            Self.emergencyModifiers,
            EventHotKeyID(signature: Self.signature, id: Self.emergencyHideID),
            target,
            0,
            &key
        )
        if status != noErr {
            if let eventHandler { RemoveEventHandler(eventHandler) }
            throw MessageError("快捷键被占用或无法注册：\(status)。仍可使用菜单栏。")
        }
        if let key { keys.append(key) }
    }

    /// Take Escape only while an effect lingers without the remote held (black
    /// screen, a kept box, manual display, preview). Otherwise Escape belongs
    /// to the frontmost app, e.g. Keynote uses it to end a slideshow.
    func setEscape(_ enabled: Bool) {
        if enabled == (escapeKey != nil) {
            return
        }
        if let key = escapeKey {
            UnregisterEventHotKey(key)
            escapeKey = nil
            return
        }
        var key: EventHotKeyRef?
        let status = RegisterEventHotKey(
            Self.keyCodeEscape,
            0,
            EventHotKeyID(signature: Self.signature, id: Self.escapeID),
            GetApplicationEventTarget(),
            0,
            &key
        )
        if status == noErr, let key {
            escapeKey = key
        } else {
            logStandardError("HOTKEY Escape unavailable: \(status)")
        }
    }

    fileprivate func handleEvent(_ event: EventRef?) -> OSStatus {
        var hotKeyID = EventHotKeyID()
        let result = GetEventParameter(
            event,
            Self.eventParamDirectObject,
            Self.typeEventHotKeyID,
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hotKeyID
        )
        if result != noErr || hotKeyID.signature != Self.signature {
            return OSStatus(eventNotHandledErr)
        }
        dispatch(hotKeyID.id)
        return noErr
    }

    /// Carbon delivers application hot keys on the main thread; keep that
    /// guarantee even if a future callback source arrives elsewhere.
    private func dispatch(_ id: UInt32) {
        let callback = self.callback
        if Thread.isMainThread {
            callback(id)
        } else {
            DispatchQueue.main.async {
                callback(id)
            }
        }
    }

    deinit {
        for key in keys {
            UnregisterEventHotKey(key)
        }
        keys.removeAll()
        if let escapeKey {
            UnregisterEventHotKey(escapeKey)
        }
        escapeKey = nil
        if let eventHandler {
            RemoveEventHandler(eventHandler)
        }
    }
}

private func orangeBeamHotKeyHandler(
    _ call: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let userData else { return OSStatus(eventNotHandledErr) }
    let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
    return manager.handleEvent(event)
}
