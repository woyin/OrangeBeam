import AppKit
import ApplicationServices
import CoreGraphics
import OrangeBeamCore

final class KeyboardInjector {
    private let eventPoster: (CGEvent) -> Void
    private let keyState: (CGKeyCode) -> Bool

    init(
        keyState: @escaping (CGKeyCode) -> Bool = { CGEventSource.keyState(.combinedSessionState, key: $0) },
        eventPoster: @escaping (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }
    ) {
        self.keyState = keyState
        self.eventPoster = eventPoster
    }

    static func hasAccessibilityPermission() -> Bool {
        AXIsProcessTrusted()
    }

    @discardableResult
    static func requestAccessibilityPermission() -> Bool {
        let options = [
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true
        ] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    func perform(_ action: RemoteAction) {
        switch remoteActionPlan(for: action) {
        case .none:
            break
        case .keyShortcut(let shortcut):
            performKeyShortcut(shortcut)
        case .mediaKey(let key):
            postMediaKey(key)
        case .openApplication(let bundleID):
            openApplication(bundleID: bundleID)
        case .focusInput:
            focusFrontmostInput()
        case .toggleDarkMode:
            toggleDarkMode()
        case .mouseMove(let dx, let dy):
            postMouseMove(dx: dx, dy: dy)
        case .scroll(let lines):
            postScroll(lines: lines)
        case .contextMenu:
            postContextMenu()
        case .unsupported(let kind):
            logStandardError("KeyboardInjector: unsupported action \(kind)")
        }
    }

    func beginHold(_ action: RemoteAction) -> RemoteHoldableKey? {
        guard let key = action.holdableKey else { return nil }
        postKey(keyCode: key.keyCode, flags: UInt64(key.modifierFlagsRawValue), down: true)
        return key
    }

    func endHold(_ key: RemoteHoldableKey) {
        postKey(keyCode: key.keyCode, flags: UInt64(key.modifierFlagsRawValue), down: false)
    }

    func performKeyShortcut(_ shortcut: RemoteKeyShortcut) {
        postKey(keyCode: shortcut.keyCode, flags: UInt64(shortcut.modifierFlagsRawValue), down: true)
        postKey(keyCode: shortcut.keyCode, flags: UInt64(shortcut.modifierFlagsRawValue), down: false)
    }

    func postKey(keyCode: UInt16, flags: UInt64, down: Bool) {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: down) else {
            logStandardError("KeyboardInjector: failed to create key event")
            return
        }
        event.flags = CGEventFlags(rawValue: flags)
        event.post(tap: .cghidEventTap)
    }

    /// Hold/release a voice trigger with real modifier edges. A plain
    /// postKey call cannot represent a held modifier chord: modifier keys need
    /// flagsChanged events and a release whose flags no longer contain them.
    func postVoiceKey(_ key: ResolvedVoiceKey, down: Bool) {
        if down {
            let downSteps = VoiceKeyEventPlan.events(for: key, down: true)
            // A previous app instance or a lost release may have left this
            // synthetic key held. Emit a clean release before pressing again
            // so the input method sees a fresh down edge.
            if downSteps.contains(where: { keyState(CGKeyCode($0.keyCode)) }) {
                emitVoiceKeyEvents(VoiceKeyEventPlan.events(for: key, down: false))
            }
        }
        emitVoiceKeyEvents(VoiceKeyEventPlan.events(for: key, down: down))
    }

    private func emitVoiceKeyEvents(_ steps: [VoiceKeyInjectedEvent]) {
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            logStandardError("KeyboardInjector: failed to create voice key event source")
            return
        }
        for step in steps {
            guard let event = CGEvent(
                keyboardEventSource: source,
                virtualKey: CGKeyCode(step.keyCode),
                keyDown: step.isDown
            ) else {
                logStandardError("KeyboardInjector: failed to create voice key event")
                continue
            }
            if step.isModifier {
                event.type = .flagsChanged
            }
            event.flags = CGEventFlags(rawValue: step.flagsRawValue)
            eventPoster(event)
        }
    }

    func postMediaKey(_ key: MediaKey) {
        let downData1 = (key.rawValue << 16) | (0x0A << 8)
        let upData1 = (key.rawValue << 16) | (0x0B << 8)
        if let down = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 8, data1: downData1, data2: -1) {
            down.cgEvent?.post(tap: .cghidEventTap)
        } else {
            logStandardError("KeyboardInjector: failed to create media key down event")
        }
        if let up = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 8, data1: upData1, data2: -1) {
            up.cgEvent?.post(tap: .cghidEventTap)
        } else {
            logStandardError("KeyboardInjector: failed to create media key up event")
        }
    }

    func postMouseMove(dx: Int, dy: Int) {
        let current = CGEvent(source: nil)?.location ?? .zero
        let newLocation = CGPoint(x: current.x + CGFloat(dx), y: current.y + CGFloat(dy))
        guard let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: newLocation, mouseButton: .left) else {
            logStandardError("KeyboardInjector: failed to create mouse move event")
            return
        }
        event.post(tap: .cghidEventTap)
    }

    func postScroll(lines: Int) {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: Int32(lines), wheel2: 0, wheel3: 0) else {
            logStandardError("KeyboardInjector: failed to create scroll event")
            return
        }
        MouseScrollFilter.mark(event)
        eventPoster(event)
    }

    func postContextMenu() {
        let location = CGEvent(source: nil)?.location ?? .zero
        if let down = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown, mouseCursorPosition: location, mouseButton: .right) {
            down.post(tap: .cghidEventTap)
        } else {
            logStandardError("KeyboardInjector: failed to create context menu down event")
        }
        if let up = CGEvent(mouseEventSource: nil, mouseType: .rightMouseUp, mouseCursorPosition: location, mouseButton: .right) {
            up.post(tap: .cghidEventTap)
        } else {
            logStandardError("KeyboardInjector: failed to create context menu up event")
        }
    }

    func focusFrontmostInput() {
        guard Self.hasAccessibilityPermission() else { return }
        guard let app = NSWorkspace.shared.frontmostApplication else {
            logStandardError("KeyboardInjector: no frontmost application")
            return
        }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        var windowValue: CFTypeRef?
        let windowResult = AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &windowValue)
        guard windowResult == .success, let windowValue = windowValue else {
            logStandardError("KeyboardInjector: no focused window for frontmost application")
            return
        }
        guard CFGetTypeID(windowValue) == AXUIElementGetTypeID() else {
            logStandardError("KeyboardInjector: focused window is not an AXUIElement")
            return
        }
        let focusedWindow = windowValue as! AXUIElement
        if let match = Self.findInputElement(from: focusedWindow, maxDepth: 8) {
            let result = AXUIElementSetAttributeValue(match, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            if result != .success {
                logStandardError("KeyboardInjector: failed to focus input element (\(result.rawValue))")
            }
            return
        }
        var focusedValue: CFTypeRef?
        let focusedResult = AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedValue)
        if focusedResult == .success, let focusedValue = focusedValue,
           CFGetTypeID(focusedValue) == AXUIElementGetTypeID() {
            let focusedElement = focusedValue as! AXUIElement
            let result = AXUIElementSetAttributeValue(focusedElement, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            if result != .success {
                logStandardError("KeyboardInjector: failed to focus current UI element (\(result.rawValue))")
            }
        } else {
            logStandardError("KeyboardInjector: no input element found")
        }
    }

    private static func findInputElement(from root: AXUIElement, maxDepth: Int) -> AXUIElement? {
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var index = 0
        while index < queue.count {
            let (element, depth) = queue[index]
            index += 1
            if isInputElement(element) {
                return element
            }
            if depth < maxDepth {
                var childrenValue: CFTypeRef?
                if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenValue) == .success,
                   let children = childrenValue as? [AXUIElement] {
                    for child in children {
                        queue.append((child, depth + 1))
                    }
                }
            }
        }
        return nil
    }

    private static func isInputElement(_ element: AXUIElement) -> Bool {
        var roleValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleValue) == .success,
              let role = roleValue as? String,
              role == "AXTextArea" || role == "AXTextField" || role == "AXComboBox" else {
            return false
        }
        var enabledValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &enabledValue) == .success,
              let enabledValue = enabledValue,
              CFGetTypeID(enabledValue) == CFBooleanGetTypeID() else {
            return false
        }
        return CFBooleanGetValue((enabledValue as! CFBoolean))
    }

    func openApplication(bundleID: String) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            logStandardError("KeyboardInjector: application not found for bundle id \(bundleID)")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
            if let error = error {
                logStandardError("KeyboardInjector: failed to open application: \(error)")
            }
        }
    }

    func toggleDarkMode() {
        guard let script = NSAppleScript(source: "tell application \"System Events\" to tell appearance preferences to set dark mode to not dark mode") else {
            logStandardError("KeyboardInjector: failed to create dark mode script")
            return
        }
        var error: NSDictionary?
        script.executeAndReturnError(&error)
        if let error = error {
            logStandardError("KeyboardInjector: failed to toggle dark mode: \(error)")
        }
    }
}
