import AppKit
@testable import OrangeBeamAppKit
import Foundation
import OrangeBeamCore

/// Verifies the menu bar item renders supplied state without touching a remote.
func qaMenuBar() throws {
    let bar = MenuBarController(target: NSObject())
    defer { bar.retire() }

    bar.refresh(status: "蓝牙已连接", effect: .box, updateVersion: "1.1.0")
    bar.setTimerElapsed(seconds: 125)
    let active = bar.snapshot
    guard active.statusTitle == "● 蓝牙已连接",
          active.effectTitle == "特效：方框高亮",
          active.updateTitle == "有新版本 1.1.0…",
          active.timerTitle == "停止计时（02:05）",
          active.buttonTitle == " 02:05",
          active.selectedEffectIndex == 3 else {
        throw MessageError("MenuBar active snapshot mismatch: \(active)")
    }

    bar.refresh(status: "未找到遥控器，自动重试中", effect: .spotlight, updateVersion: nil)
    bar.setTimerElapsed(seconds: nil)
    let idle = bar.snapshot
    guard idle.statusTitle == "● 未找到遥控器，自动重试中",
          idle.effectTitle == "特效：聚光",
          idle.updateTitle == "检查更新…",
          idle.timerTitle == "开始计时",
          idle.buttonTitle == "",
          idle.selectedEffectIndex == 0 else {
        throw MessageError("MenuBar idle snapshot mismatch: \(idle)")
    }
    print("PASS menu bar: status, effect selection, update title and timer elapsed display")
}
