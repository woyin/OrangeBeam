import CoreGraphics
import Foundation
@testable import OrangeBeamAppKit
import OrangeBeamCore

func runKeyboardInjectorTests() {
    runTest("mouse scroll accepts only unmarked discrete wheel events from PID zero") {
        let protectionFields: [CGEventField] = [
            .eventSourceUnixProcessID,
            .scrollWheelEventIsContinuous,
            .scrollWheelEventScrollPhase,
            .scrollWheelEventMomentumPhase,
            .scrollWheelEventMomentumOptionPhase,
        ]
        let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: 0, wheel2: -1, wheel3: 0)!
        for field in protectionFields { wheel.setIntegerValueField(field, value: 0) }
        check(MouseScrollFilter.accepts(wheel))
        for field in protectionFields {
            wheel.setIntegerValueField(field, value: 1)
            check(!MouseScrollFilter.accepts(wheel), "field \(field) should exclude the event")
            wheel.setIntegerValueField(field, value: 0)
        }
        MouseScrollFilter.mark(wheel)
        check(!MouseScrollFilter.accepts(wheel))
        check(!MouseScrollFilter.accepts(CGEvent(source: nil)!))
    }

    runTest("mouse scroll reverses each delta representation on the selected axes") {
        let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 3, wheel1: 2, wheel2: -3, wheel3: 4)!
        let vertical: [CGEventField] = [
            .scrollWheelEventDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventPointDeltaAxis1,
            .scrollWheelEventRawDeltaAxis1, .scrollWheelEventAcceleratedDeltaAxis1,
        ]
        let horizontal: [CGEventField] = [
            .scrollWheelEventDeltaAxis2, .scrollWheelEventFixedPtDeltaAxis2, .scrollWheelEventPointDeltaAxis2,
            .scrollWheelEventRawDeltaAxis2, .scrollWheelEventAcceleratedDeltaAxis2,
        ]
        for (index, field) in vertical.enumerated() {
            wheel.setDoubleValueField(field, value: Double(index + 1))
        }
        for (index, field) in horizontal.enumerated() {
            wheel.setDoubleValueField(field, value: -Double(index + 6))
        }
        wheel.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: 1.5)
        let verticalBefore = vertical.map(wheel.getDoubleValueField)
        let horizontalBefore = horizontal.map(wheel.getDoubleValueField)
        let thirdBefore = wheel.getIntegerValueField(.scrollWheelEventDeltaAxis3)
        let originalPixels = MouseScrollFilter.pixels(wheel)
        checkEqual(originalPixels.x, -8)
        checkEqual(originalPixels.y, 3)
        MouseScrollFilter.reverse(wheel, vertical: true, horizontal: false)
        checkEqual(vertical.map(wheel.getDoubleValueField), verticalBefore.map { -$0 })
        checkEqual(horizontal.map(wheel.getDoubleValueField), horizontalBefore)
        MouseScrollFilter.reverse(wheel, vertical: false, horizontal: true)
        checkEqual(horizontal.map(wheel.getDoubleValueField), horizontalBefore.map { -$0 })
        checkEqual(wheel.getIntegerValueField(.scrollWheelEventDeltaAxis3), thirdBefore)
        wheel.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: 0)
        wheel.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: 0)
        wheel.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: 0)
        let fallbackPixels = MouseScrollFilter.pixels(wheel)
        checkEqual(fallbackPixels.x, horizontalBefore[0] * -10)
        checkEqual(fallbackPixels.y, -15)
    }

    runTest("keyboardInjector marks the remote wheel before handing it to the event poster") {
        var captured: [CGEvent] = []
        let injector = KeyboardInjector(eventPoster: { captured.append($0) })
        injector.perform(RemoteAction(kind: .scrollUp))
        checkEqual(captured.count, 1)
        guard let wheel = captured.first else { return }
        checkEqual(wheel.type, .scrollWheel)
        checkEqual(wheel.getIntegerValueField(.scrollWheelEventDeltaAxis1), 5)
        check(wheel.getIntegerValueField(.eventSourceUserData) != 0)
        wheel.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        check(!MouseScrollFilter.accepts(wheel))
    }

    runTest("xiaomi ignores stale voice reports after disconnect") {
        let coordinator = XiaomiRemoteCoordinator(settings: .defaultSettings, recoveryURL: nil)
        let monitor = XiaomiHIDMonitor()
        var edges: [Bool] = []
        coordinator.onVoiceKey = { edges.append($0) }
        coordinator.updateVoiceMapping(voiceKeyMode: .function, voiceEnabled: true, functionTapEnabled: false)
        coordinator.xiaomiMonitor(monitor, didChange: .waiting)
        coordinator.xiaomiMonitorVoiceKey(monitor, pressed: true)
        checkEqual(edges, [])
    }

    runTest("xiaomi permissions, mapping failure and Fn fallback") {
        final class Monitor: XiaomiMonitoring {
            weak var delegate: XiaomiHIDMonitorDelegate?
            var isRunning = false
            var isConnected = false
            var seizeEnabled = false
            let source = XiaomiHIDMonitor()
            func start() {
                isRunning = true
                isConnected = true
                delegate?.xiaomiMonitor(source, didChange: .connected(name: "fixture"))
            }
            func stop() {
                isRunning = false
                isConnected = false
                delegate?.xiaomiMonitor(source, didChange: .stopped)
            }
            func setSeizeEnabled(_ enabled: Bool) { seizeEnabled = enabled }
        }
        final class Mapping: XiaomiMapping {
            var succeeds = true
            var requests: [[Bool]] = []
            var restores = 0
            func recoverLeftovers() {}
            func restore() { restores += 1 }
            func apply(customMappingEnabled: Bool, voiceMappingEnabled: Bool, voiceKeyMode: VoiceKeyMode, functionTapEnabled: Bool) -> Bool {
                requests.append([customMappingEnabled, voiceMappingEnabled, voiceKeyMode == .function, functionTapEnabled])
                return succeeds
            }
        }
        final class Injector: XiaomiInjecting {
            var events: [String] = []
            func perform(_ action: RemoteAction) { events.append("fire") }
            func beginHold(_ action: RemoteAction) -> RemoteHoldableKey? {
                events.append("down")
                return action.holdableKey
            }
            func endHold(_ key: RemoteHoldableKey) { events.append("up") }
        }
        let monitor = Monitor(), mapping = Mapping(), injector = Injector()
        var input = false, access = false
        var queries = 0
        var time = 0.0
        var settings = XiaomiRemoteSettings.defaultSettings
        settings.profile.setBinding(ButtonBinding(single: .init(kind: .arrowUp), holdMode: .singleHold), for: .up)
        let remote = XiaomiRemoteCoordinator(settings: settings, monitor: monitor, mappingManager: mapping, injector: injector, uptime: { time }) {
            queries += 1
            return (input, access)
        }
        var edges: [Bool] = []
        remote.onVoiceKey = { edges.append($0) }
        remote.start()
        check(!monitor.isRunning && !monitor.seizeEnabled && mapping.requests.isEmpty)
        input = true
        time += 1
        remote.refreshPermissionState()
        check(monitor.isRunning && !monitor.seizeEnabled && mapping.requests.isEmpty)
        remote.updateVoiceMapping(voiceKeyMode: .function, voiceEnabled: true, functionTapEnabled: false)
        checkEqual(mapping.requests.last, [false, true, true, false])
        check(!monitor.seizeEnabled)
        access = true
        time += 1
        remote.refreshPermissionState()
        check(monitor.seizeEnabled)
        remote.xiaomiMonitor(monitor.source, didPress: .up)
        monitor.isConnected = false
        remote.xiaomiMonitor(monitor.source, didChange: .waiting)
        remote.xiaomiMonitor(monitor.source, didPress: .up)
        remote.xiaomiMonitor(monitor.source, didRelease: .up)
        checkEqual(injector.events, ["down", "up"])
        monitor.start()
        remote.xiaomiMonitor(monitor.source, didPress: .up)
        remote.xiaomiMonitor(monitor.source, didRelease: .up)
        checkEqual(injector.events, ["down", "up", "down", "up"])
        let count = queries
        for _ in 0..<10 { _ = remote.statusText; _ = remote.shortStatusText }
        checkEqual(queries, count)
        time += 1
        remote.refreshPermissionState()
        for _ in 0..<10 { remote.refreshPermissionState() }
        checkEqual(queries, count + 1)
        checkEqual(mapping.requests.count, 3)
        remote.xiaomiMonitorVoiceKey(monitor.source, pressed: true)
        remote.xiaomiMonitorVoiceKey(monitor.source, pressed: true)
        access = false
        time += 1
        remote.refreshPermissionState()
        check(!monitor.seizeEnabled && mapping.restores > 0)
        checkEqual(edges, [true, false])
        access = true
        time += 1
        remote.refreshPermissionState()
        check(monitor.seizeEnabled)
        remote.xiaomiMonitor(monitor.source, didPress: .up)
        let beforeRevoke = mapping.restores
        input = false
        time += 1
        remote.refreshPermissionState()
        check(!monitor.isRunning && !monitor.seizeEnabled)
        checkEqual(mapping.restores, beforeRevoke + 1)
        checkEqual(injector.events, ["down", "up", "down", "up", "down", "up"])
        input = true
        time += 1
        remote.refreshPermissionState()
        check(monitor.isRunning && monitor.seizeEnabled)
        mapping.succeeds = false
        let restores = mapping.restores
        remote.updateVoiceMapping(voiceKeyMode: .function, voiceEnabled: true, functionTapEnabled: true)
        check(!monitor.seizeEnabled && mapping.restores > restores)
        checkEqual(remote.shortStatusText, "映射失败")
        input = false
        time += 1
        remote.refreshPermissionState()
        check(!monitor.isRunning && !monitor.seizeEnabled)
        remote.stop()
    }

    runTest("xiaomi seize fallback keeps mapping and dispatches buttons") {
        final class Monitor: XiaomiMonitoring {
            weak var delegate: XiaomiHIDMonitorDelegate?
            var isRunning = false
            var isConnected = false
            var seizeEnabled = false
            let source = XiaomiHIDMonitor()
            func start() {
                isRunning = true
                isConnected = true
                delegate?.xiaomiMonitor(source, didChange: .connected(name: "fixture"))
            }
            func stop() {
                isRunning = false
                isConnected = false
                delegate?.xiaomiMonitor(source, didChange: .stopped)
            }
            // Simulate IOHIDDeviceOpen(kIOHIDOptionsTypeSeizeDevice) failing
            // with kIOReturnNotPrivileged: seize stays off, device stays open.
            func setSeizeEnabled(_ enabled: Bool) { seizeEnabled = false }
        }
        final class Mapping: XiaomiMapping {
            var restores = 0
            var applies = 0
            func recoverLeftovers() {}
            func restore() { restores += 1 }
            func apply(customMappingEnabled: Bool, voiceMappingEnabled: Bool, voiceKeyMode: VoiceKeyMode, functionTapEnabled: Bool) -> Bool {
                applies += 1
                return true
            }
        }
        final class Injector: XiaomiInjecting {
            var events: [String] = []
            func perform(_ action: RemoteAction) { events.append("fire") }
            func beginHold(_ action: RemoteAction) -> RemoteHoldableKey? {
                events.append("down")
                return action.holdableKey
            }
            func endHold(_ key: RemoteHoldableKey) { events.append("up") }
        }
        let monitor = Monitor(), mapping = Mapping(), injector = Injector()
        var settings = XiaomiRemoteSettings.defaultSettings
        settings.profile.setBinding(ButtonBinding(single: .init(kind: .arrowUp), holdMode: .singleHold), for: .up)
        let remote = XiaomiRemoteCoordinator(settings: settings, monitor: monitor, mappingManager: mapping, injector: injector, uptime: { 0 }) {
            (true, true)
        }
        remote.start()
        check(monitor.isConnected)
        check(!monitor.seizeEnabled)
        checkEqual(mapping.applies, 1)
        checkEqual(mapping.restores, 0)
        checkEqual(remote.shortStatusText, "已连接 · 映射启用")
        check(remote.shortStatusText != "映射失败")
        remote.xiaomiMonitor(monitor.source, didPress: .up)
        remote.xiaomiMonitor(monitor.source, didRelease: .up)
        checkEqual(injector.events, ["down", "up"])
        remote.stop()
    }

    runTest("xiaomi paired HID reports preserve rapid taps and reset on disconnect") {
        var reports = XiaomiReportFilter()
        let up: Set<UInt16> = [XiaomiButton.up.hidUsage]
        check(reports.accept(up, from: .manager, at: 1))
        check(reports.accept([], from: .manager, at: 2))
        check(!reports.accept(up, from: .device, at: 3))
        check(!reports.accept([], from: .device, at: 4))
        check(reports.accept(up, from: .manager, at: 5))
        reports = XiaomiReportFilter()
        check(reports.accept(up, from: .device, at: 6))
        check(reports.accept([], from: .manager, at: 7))
        check(reports.accept(up, from: .manager, at: 8))
    }

    runTest("panel selection rules") {
        checkEqual(ControlPanelSpeed.segmentIndex(for: .full100), 3)
        checkEqual(ControlPanelSpeed.preset(forSegment: 4, customPercent: -1), .custom(clampSpeedPercent(-1)))
        let sources = [VoiceInputSource(id: "a", name: "A")]
        checkEqual(VoicePanelSelection.index(for: "a", in: sources), 1)
        checkEqual(VoicePanelSelection.index(for: "missing", in: sources), 0)
        checkEqual(VoicePanelSelection.index(for: nil, in: sources), 0)
        check(!XiaomiMappingSelection.isValid(.customShortcut, shortcut: nil, appBundleID: "app"))
        check(!XiaomiMappingSelection.isValid(.openApplication, shortcut: nil, appBundleID: nil))
        check(XiaomiMappingSelection.isValid(.escape, shortcut: nil, appBundleID: nil))
    }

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
