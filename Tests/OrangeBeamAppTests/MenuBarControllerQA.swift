import AppKit
@testable import OrangeBeamAppKit
import Foundation
import OrangeBeamCore

/// Verifies the menu bar item renders supplied state without touching a remote.
func qaMenuBar() throws {
    for (style, background) in [(NSAppearance.Name.aqua, 1.0), (.darkAqua, 0.0)] {
        guard let appearance = NSAppearance(named: style) else { throw MessageError("Missing appearance") }
        var contrast = 0.0
        appearance.performAsCurrentDrawingAppearance {
            guard let rgb = MenuBarController.connectedMenuColor.usingColorSpace(.sRGB) else { return }
            func linear(_ v: CGFloat) -> Double {
                v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            let y = 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent)
                + 0.0722 * linear(rgb.blueComponent)
            contrast = (max(background, y) + 0.05) / (min(background, y) + 0.05)
        }
        guard contrast >= 4.5 else { throw MessageError("Low menu contrast: \(contrast)") }
    }
    let bar = MenuBarController(target: NSObject())
    defer { bar.retire() }

    bar.refresh(status: "蓝牙已连接", spotlightColor: .systemGreen,
                xiaomiStatus: "已连接 · 按键映射已启用", xiaomiColor: .systemGreen,
                effect: .box, updateVersion: "1.1.0", spotlightConnected: true)
    bar.setTimerElapsed(seconds: 125)
    let active = bar.snapshot
    guard active.statusTitle == "● Spotlight：蓝牙已连接",
          active.xiaomiStatusTitle == "● 小米遥控器：已连接 · 按键映射已启用",
          active.spotlightMenuVisible,
          active.spotlightSubmenuTitles == ["演示效果：方框高亮", "", "停止计时（02:05）"],
          active.topLevelTitles == ["● Spotlight：蓝牙已连接", "● 小米遥控器：已连接 · 按键映射已启用",
                                    "Spotlight", "课堂倒计时…", "控制面板…", "有新版本 1.1.0…", "退出橙现"],
          active.effectTitle == "演示效果：方框高亮",
          active.updateTitle == "有新版本 1.1.0…",
          active.timerTitle == "停止计时（02:05）",
          active.buttonTitle == " 02:05",
          active.selectedEffectIndex == 3 else {
        throw MessageError("MenuBar active snapshot mismatch: \(active)")
    }

    bar.refresh(status: "未找到 Spotlight，自动重试中", spotlightColor: .systemOrange,
                xiaomiStatus: "等待小米遥控器", xiaomiColor: .secondaryLabelColor,
                effect: .spotlight, updateVersion: nil, spotlightConnected: false)
    bar.setTimerElapsed(seconds: nil)
    let idle = bar.snapshot
    guard idle.statusTitle == "● 未找到 Spotlight，自动重试中",
          idle.xiaomiStatusTitle == "● 等待小米遥控器",
          !idle.spotlightMenuVisible,
          idle.topLevelTitles == ["● 未找到 Spotlight，自动重试中", "● 等待小米遥控器",
                                  "课堂倒计时…", "控制面板…", "检查更新…", "退出橙现"],
          idle.effectTitle == "演示效果：聚光",
          idle.updateTitle == "检查更新…",
          idle.timerTitle == "开始计时",
          idle.buttonTitle == "",
          idle.selectedEffectIndex == 0 else {
        throw MessageError("MenuBar idle snapshot mismatch: \(idle)")
    }

    bar.refresh(status: "Spotlight 功能已停用", spotlightColor: .secondaryLabelColor,
                xiaomiStatus: "已停用", xiaomiColor: .secondaryLabelColor,
                effect: .spotlight, updateVersion: nil, spotlightConnected: false)
    let disabled = bar.snapshot
    guard disabled.statusTitle == "● Spotlight 功能已停用",
          disabled.xiaomiStatusTitle == "● 小米遥控器：已停用",
          !disabled.spotlightMenuVisible,
          disabled.topLevelTitles == ["● Spotlight 功能已停用", "● 小米遥控器：已停用",
                                      "课堂倒计时…", "控制面板…", "检查更新…", "退出橙现"] else {
        throw MessageError("MenuBar disabled snapshot mismatch: \(disabled)")
    }
    print("PASS menu bar: status, effect selection, update title and timer elapsed display")
}
