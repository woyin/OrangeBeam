import CoreGraphics
import Foundation
@testable import OrangeBeamAppKit
import OrangeBeamCore

func runKeyboardInjectorTests() {
    runTest("keyboardInjector.planMapping") {
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .escape)), .keyShortcut(RemoteKeyShortcut(keyCode: 53, modifierFlagsRawValue: 0, keyLabel: "Esc")))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .commandCopy)), .keyShortcut(RemoteKeyShortcut(keyCode: 8, modifierFlagsRawValue: RemoteModifier.command, keyLabel: "C")))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .volumeUp)), .mediaKey(.volumeUp))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .scrollUp)), .scroll(lines: 5))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .scrollDown)), .scroll(lines: -5))
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .contextMenu)), .contextMenu)
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .toggleDarkMode)), .toggleDarkMode)
        checkEqual(remoteActionPlan(for: RemoteAction(kind: .focusInput)), .focusInput)
    }

    runTest("keyboardInjector.holdableKey") {
        checkEqual(RemoteAction(kind: .arrowUp).holdableKey, RemoteHoldableKey(keyCode: 126, modifierFlagsRawValue: 0))
        checkEqual(RemoteAction(kind: .arrowLeft).holdableKey, RemoteHoldableKey(keyCode: 123, modifierFlagsRawValue: 0))
        check(RemoteAction(kind: .escape).holdableKey == nil, "escape should not be holdable")
        let shortcut = RemoteKeyShortcut(keyCode: 125, modifierFlagsRawValue: RemoteModifier.command, keyLabel: "Down")
        checkEqual(RemoteAction(kind: .customShortcut, shortcut: shortcut).holdableKey, RemoteHoldableKey(keyCode: 125, modifierFlagsRawValue: RemoteModifier.command))
    }

    runTest("keyboardInjector.permissionQuery") {
        let permission = KeyboardInjector.hasAccessibilityPermission()
        check(permission == true || permission == false, "permission query should return a Bool")
    }

    runTest("keyboardInjector.beginHoldWithoutHoldable") {
        let injector = KeyboardInjector()
        check(injector.beginHold(RemoteAction(kind: .escape)) == nil, "non-holdable action should return nil")
    }

    runTest("keyboardInjector.voiceKeyEventSequence") {
        struct Captured {
            let type: CGEventType
            let keyCode: Int64
            let flags: UInt64
        }
        let flagMask: UInt64 = 0x1E207F
        var captured: [Captured] = []
        let injector = KeyboardInjector(eventPoster: { event in
            captured.append(Captured(
                type: event.type,
                keyCode: event.getIntegerValueField(.keyboardEventKeycode),
                flags: event.flags.rawValue & flagMask
            ))
        })

        let leftControl = ResolvedVoiceKey(mode: .custom, keyCode: 59, eventFlagsRawValue: 0x40001, displayName: "⌃")
        injector.postVoiceKey(leftControl, down: true)
        checkEqual(captured.count, 1)
        checkEqual(captured[0].type, .flagsChanged)
        checkEqual(captured[0].keyCode, 59)
        checkEqual(captured[0].flags, 0x40001)

        captured.removeAll()
        injector.postVoiceKey(leftControl, down: false)
        checkEqual(captured.count, 1)
        checkEqual(captured[0].type, .flagsChanged)
        checkEqual(captured[0].keyCode, 59)
        checkEqual(captured[0].flags, 0)

        captured.removeAll()
        let chord = ResolvedVoiceKey(mode: .custom, keyCode: 111, eventFlagsRawValue: 0xC0021, displayName: "⌃⌥F12")
        injector.postVoiceKey(chord, down: true)
        checkEqual(captured.map(\.type), [.flagsChanged, .flagsChanged, .keyDown])
        checkEqual(captured.map(\.keyCode), [59, 58, 111])
        checkEqual(captured.map(\.flags), [0x40001, 0xC0021, 0xC0021])

        captured.removeAll()
        injector.postVoiceKey(chord, down: false)
        checkEqual(captured.map(\.type), [.keyUp, .flagsChanged, .flagsChanged])
        checkEqual(captured.map(\.keyCode), [111, 58, 59])
        checkEqual(captured.map(\.flags), [0xC0021, 0x40001, 0])
    }

    runTest("keyboardInjector.releasesStaleVoiceKeyBeforePress") {
        struct Captured {
            let type: CGEventType
            let keyCode: Int64
        }
        var captured: [Captured] = []
        let injector = KeyboardInjector(keyState: { _ in true }) { event in
            captured.append(Captured(
                type: event.type,
                keyCode: event.getIntegerValueField(.keyboardEventKeycode)
            ))
        }
        let f12 = ResolvedVoiceKey(mode: .custom, keyCode: 111, eventFlagsRawValue: 0, displayName: "F12")
        injector.postVoiceKey(f12, down: true)
        checkEqual(captured.map(\.type), [.keyUp, .keyDown])
        checkEqual(captured.map(\.keyCode), [111, 111])
    }
}
