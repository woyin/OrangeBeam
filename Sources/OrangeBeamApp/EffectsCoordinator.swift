import AppKit
import CoreGraphics
import Foundation
import OrangeBeamCore

enum EffectsPresentationChange: Equatable {
    case clearBox
    case select(Effect)
    case flash(seconds: Double)
    case preview(seconds: Double)
    case hide
}

/// System actions used by effects. Tests inject deterministic substitutes.
struct EffectsDependencies {
    let ensureScreenCapture: () -> Bool
    let ensurePostAccess: () -> Bool
    let frontmostApplication: () -> (pid: Int32, bundle: String)?
    let postShortcut: (CGKeyCode, CGEventFlags, Int32) -> Void
    let appName: () -> String

    init(
        ensureScreenCapture: @escaping () -> Bool = ensureScreenCapturePermission,
        ensurePostAccess: @escaping () -> Bool = {
            KeyboardInjector.hasAccessibilityPermission() || KeyboardInjector.requestAccessibilityPermission()
        },
        frontmostApplication: @escaping () -> (pid: Int32, bundle: String)? = {
            guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
            return (app.processIdentifier, app.bundleIdentifier ?? "")
        },
        postShortcut: @escaping (CGKeyCode, CGEventFlags, Int32) -> Void = { key, flags, pid in
            for down in [true, false] {
                if let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down) {
                    event.flags = flags
                    event.postToPid(pid)
                }
            }
        },
        appName: @escaping () -> String = orangeBeamAppName
    ) {
        self.ensureScreenCapture = ensureScreenCapture
        self.ensurePostAccess = ensurePostAccess
        self.frontmostApplication = frontmostApplication
        self.postShortcut = postShortcut
        self.appName = appName
    }
}

/// AppKit-side effects needed by the effect coordinator.
protocol EffectsEnvironment: AnyObject {
    var effectsCurrentEffect: Effect { get }
    func effectsNextEffect(current: Effect, magnifyAllowed: Bool) -> Effect?
    func effectsApply(_ change: EffectsPresentationChange)
    func effectsToggleBlackout() -> Bool
    func effectsSetMessage(_ text: String)
    func effectsShowControls()
    func effectsPresentationChanged()
    func effectsTick()
    func effectsToggleCountdown()
}

/// Owns effect selection, magnifier permission, previews, black-screen actions
/// and presenter shortcut dispatch. Presentation mutation and UI refresh stay
/// behind `EffectsEnvironment`.
final class EffectsCoordinator {
    weak var environment: EffectsEnvironment?
    private let dependencies: EffectsDependencies
    private(set) var captureAllowed: Bool

    init(captureAllowed: Bool, dependencies: EffectsDependencies = .init()) {
        self.captureAllowed = captureAllowed
        self.dependencies = dependencies
    }

    func setEffect(_ effect: Effect) {
        guard let environment else { return }
        // Every effect change drops a kept rectangle; it belonged to Box mode.
        if environment.effectsCurrentEffect != effect {
            environment.effectsApply(.clearBox)
        }
        environment.effectsApply(.select(effect))
        environment.effectsPresentationChanged()
    }

    func cycleEffect() {
        guard let environment else { return }
        guard let next = environment.effectsNextEffect(
            current: environment.effectsCurrentEffect,
            magnifyAllowed: captureAllowed
        ) else {
            environment.effectsSetMessage(
                "双击切换没有可用特效：请在控制面板勾选；实时放大还需要屏幕录制权限。"
            )
            return
        }
        setEffect(next)
        environment.effectsApply(.flash(seconds: 1.2))
        environment.effectsSetMessage("双击切换：\(effectName(next))")
        environment.effectsTick()
    }

    /// Magnifier needs screen recording; pixel zoom is skipped until granted.
    @discardableResult
    func allowEffect(_ effect: Effect) -> Bool {
        guard effect == .magnify, let environment else { return true }
        let allowed = dependencies.ensureScreenCapture()
        captureAllowed = allowed
        if allowed { return true }
        environment.effectsSetMessage(
            "请在系统设置 → 隐私与安全性 → 屏幕录制中允许\(dependencies.appName())，然后重新打开程序。聚光与激光无需此权限。"
        )
        environment.effectsShowControls()
        return false
    }

    func previewEffect(_ effect: Effect) {
        guard let environment else { return }
        guard allowEffect(effect) else { return }
        setEffect(effect)
        environment.effectsApply(.preview(seconds: 10.0))
        environment.effectsSetMessage("移动鼠标查看效果；预览会在 10 秒后自动结束。")
        environment.effectsTick()
    }

    /// Posting keys to another app needs Accessibility permission.
    @discardableResult
    func ensurePostAccess() -> Bool {
        guard let environment else { return false }
        if dependencies.ensurePostAccess() {
            return true
        }
        environment.effectsSetMessage(
            "长按翻页键发送快捷键需要“辅助功能”权限：系统设置 → 隐私与安全性 → 辅助功能，允许\(dependencies.appName())后重新打开程序。"
        )
        return false
    }

    func performHold(_ action: HoldAction) {
        guard let environment else { return }
        switch action {
        case .none:
            break
        case .countdown:
            environment.effectsToggleCountdown()
        case .blackScreen:
            let blackout = environment.effectsToggleBlackout()
            environment.effectsSetMessage(
                blackout
                    ? "屏幕已变黑；再次长按或 ⌃⌥⌘H 恢复。"
                    : "屏幕已恢复。"
            )
            environment.effectsTick()
        case .playFromCurrent, .endShow:
            guard let app = dependencies.frontmostApplication() else { return }
            let bundle = app.bundle
            // kVK codes: P=0x23, Return=0x24, Escape=0x35.
            let shortcut: (key: CGKeyCode, flags: CGEventFlags)?
            switch (action, bundle) {
            case (.playFromCurrent, "com.apple.iWork.Keynote"):
                shortcut = (0x23, [.maskAlternate, .maskCommand])
            case (.playFromCurrent, "com.microsoft.Powerpoint"):
                shortcut = (0x24, [.maskShift, .maskCommand])
            case (.endShow, _):
                shortcut = (0x35, [])
            default:
                shortcut = nil
            }
            guard let (key, flags) = shortcut else {
                environment.effectsSetMessage("“从当前页播放”目前支持 Keynote 和 PowerPoint；请先切换到演示文稿窗口。")
                return
            }
            guard ensurePostAccess() else { return }
            dependencies.postShortcut(key, flags, app.pid)
            logStandardError("REMOTE ACTION \(action) sent to \(bundle)")
            environment.effectsSetMessage("\(action.label)：已发送到 \(bundle)")
        }
    }
}
