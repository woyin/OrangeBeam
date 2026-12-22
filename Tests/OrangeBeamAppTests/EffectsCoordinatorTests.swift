import Foundation
import CoreGraphics
@testable import OrangeBeamAppKit
import OrangeBeamCore

private final class FakeEffectsEnvironment: EffectsEnvironment {
    var effectsCurrentEffect: Effect = .spotlight
    var next: Effect? = .laser
    var changes: [EffectsPresentationChange] = []
    var blackout = false
    var messages: [String] = []
    var showControlsCount = 0
    var presentationChangedCount = 0
    var tickCount = 0
    var toggleCountdownCount = 0

    func effectsNextEffect(current: Effect, magnifyAllowed: Bool) -> Effect? {
        next
    }

    func effectsApply(_ change: EffectsPresentationChange) {
        changes.append(change)
        if case let .select(effect) = change {
            effectsCurrentEffect = effect
        }
    }

    func effectsToggleBlackout() -> Bool {
        blackout.toggle()
        return blackout
    }

    func effectsSetMessage(_ text: String) { messages.append(text) }
    func effectsShowControls() { showControlsCount += 1 }
    func effectsPresentationChanged() { presentationChangedCount += 1 }
    func effectsTick() { tickCount += 1 }
    func effectsToggleCountdown() { toggleCountdownCount += 1 }
}

private final class FakeEffectsDependencies {
    var captureAllowed = false
    var postAccess = true
    var frontmost: (pid: Int32, bundle: String)? = (pid: 42, bundle: "com.apple.iWork.Keynote")
    var captureChecks = 0
    var postChecks = 0
    var posted: [(key: CGKeyCode, flags: CGEventFlags, pid: Int32)] = []

    func dependencies() -> EffectsDependencies {
        EffectsDependencies(
            ensureScreenCapture: {
                self.captureChecks += 1
                return self.captureAllowed
            },
            ensurePostAccess: {
                self.postChecks += 1
                return self.postAccess
            },
            frontmostApplication: { self.frontmost },
            postShortcut: { key, flags, pid in
                self.posted.append((key, flags, pid))
            },
            appName: { "橙现" }
        )
    }
}

func runEffectsCoordinatorTests() {
    runTest("magnifier permission denial guides the user and records permission state") {
        let env = FakeEffectsEnvironment()
        let deps = FakeEffectsDependencies()
        let effects = EffectsCoordinator(captureAllowed: false, dependencies: deps.dependencies())
        effects.environment = env
        check(effects.allowEffect(.spotlight))
        checkEqual(deps.captureChecks, 0)
        check(!effects.allowEffect(.magnify))
        check(!effects.captureAllowed)
        checkEqual(deps.captureChecks, 1)
        check(env.messages.last?.contains("屏幕录制") == true)
        checkEqual(env.showControlsCount, 1)
        deps.captureAllowed = true
        check(effects.allowEffect(.magnify))
        check(effects.captureAllowed)
        checkEqual(env.showControlsCount, 1)
    }

    runTest("effect selection clears a kept box only when the effect changes") {
        let env = FakeEffectsEnvironment()
        let effects = EffectsCoordinator(captureAllowed: true, dependencies: FakeEffectsDependencies().dependencies())
        effects.environment = env
        effects.setEffect(.laser)
        checkEqual(env.changes, [.clearBox, .select(.laser)])
        checkEqual(env.effectsCurrentEffect, .laser)
        checkEqual(env.presentationChangedCount, 1)
        env.changes = []
        effects.setEffect(.laser)
        checkEqual(env.changes, [.select(.laser)])
    }

    runTest("effect cycling flashes and reports the next effect") {
        let env = FakeEffectsEnvironment()
        let effects = EffectsCoordinator(captureAllowed: true, dependencies: FakeEffectsDependencies().dependencies())
        effects.environment = env
        effects.cycleEffect()
        checkEqual(env.changes, [.clearBox, .select(.laser), .flash(seconds: 1.2)])
        checkEqual(env.messages.last, "双击切换：数字激光")
        checkEqual(env.tickCount, 1)
        env.changes = []
        env.next = nil
        effects.cycleEffect()
        check(env.changes.isEmpty)
        check(env.messages.last?.contains("没有可用特效") == true)
        checkEqual(env.tickCount, 1)
    }

    runTest("preview applies the effect and lasts ten seconds") {
        let env = FakeEffectsEnvironment()
        let deps = FakeEffectsDependencies()
        let effects = EffectsCoordinator(captureAllowed: true, dependencies: deps.dependencies())
        effects.environment = env
        effects.previewEffect(.box)
        checkEqual(env.effectsCurrentEffect, .box)
        checkEqual(env.changes.last, .preview(seconds: 10.0))
        checkEqual(env.messages.last, "移动鼠标查看效果；预览会在 10 秒后自动结束。")
        checkEqual(env.tickCount, 1)
        env.changes = []
        env.messages = []
        deps.captureAllowed = false
        effects.previewEffect(.magnify)
        check(env.changes.isEmpty)
        check(env.messages.last?.contains("屏幕录制") == true)
    }

    runTest("hold actions toggle blackout and countdown") {
        let env = FakeEffectsEnvironment()
        let effects = EffectsCoordinator(captureAllowed: true, dependencies: FakeEffectsDependencies().dependencies())
        effects.environment = env
        effects.performHold(.blackScreen)
        check(env.blackout)
        checkEqual(env.messages.last, "屏幕已变黑；再次长按或 ⌃⌥⌘H 恢复。")
        checkEqual(env.tickCount, 1)
        effects.performHold(.blackScreen)
        check(!env.blackout)
        checkEqual(env.messages.last, "屏幕已恢复。")
        effects.performHold(.countdown)
        checkEqual(env.toggleCountdownCount, 1)
    }

    runTest("presenter shortcuts map per app and require accessibility") {
        let env = FakeEffectsEnvironment()
        let deps = FakeEffectsDependencies()
        let effects = EffectsCoordinator(captureAllowed: true, dependencies: deps.dependencies())
        effects.environment = env
        effects.performHold(.playFromCurrent)
        checkEqual(deps.posted.count, 1)
        checkEqual(deps.posted.last?.key, 0x23)
        checkEqual(deps.posted.last?.flags, [.maskAlternate, .maskCommand])
        checkEqual(deps.posted.last?.pid, 42)
        check(env.messages.last?.hasSuffix("已发送到 com.apple.iWork.Keynote") == true)

        deps.posted = []
        deps.frontmost = (pid: 43, bundle: "com.microsoft.Powerpoint")
        effects.performHold(.playFromCurrent)
        checkEqual(deps.posted.last?.key, 0x24)
        checkEqual(deps.posted.last?.flags, [.maskShift, .maskCommand])

        deps.posted = []
        deps.frontmost = (pid: 44, bundle: "com.apple.Safari")
        effects.performHold(.endShow)
        checkEqual(deps.posted.last?.key, 0x35)
        checkEqual(deps.posted.last?.flags, [])

        deps.posted = []
        deps.frontmost = (pid: 42, bundle: "com.apple.iWork.Keynote")
        deps.postAccess = false
        effects.performHold(.playFromCurrent)
        check(deps.posted.isEmpty)
        check(env.messages.last?.contains("辅助功能") == true)

        deps.posted = []
        deps.postAccess = true
        deps.frontmost = (pid: 45, bundle: "com.apple.Safari")
        effects.performHold(.playFromCurrent)
        check(deps.posted.isEmpty)
        check(env.messages.last == "“从当前页播放”目前支持 Keynote 和 PowerPoint；请先切换到演示文稿窗口。")
    }
}
