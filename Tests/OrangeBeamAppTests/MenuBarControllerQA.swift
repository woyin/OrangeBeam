import AppKit
@testable import OrangeBeamAppKit
import Foundation
import OrangeBeamCore

private func menuBarGlyphMask(scale: Int) throws -> [[Bool]] {
    guard let glyph = MenuBarController.statusGlyph() else {
        throw MessageError("MenuBar glyph is unavailable")
    }
    guard glyph.size == NSSize(width: 18.0, height: 18.0), glyph.isTemplate,
          !glyph.representations.isEmpty else {
        throw MessageError("MenuBar glyph must be an 18x18 template image: size=\(glyph.size) template=\(glyph.isTemplate)")
    }
    let pixels = 18 * scale
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixels,
        pixelsHigh: pixels,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        throw MessageError("Cannot allocate menu bar glyph bitmap")
    }
    rep.size = NSSize(width: 18.0, height: 18.0)
    guard let context = NSGraphicsContext(bitmapImageRep: rep) else {
        throw MessageError("Cannot create menu bar glyph context")
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: 18.0, height: 18.0).fill()
    glyph.draw(in: NSRect(x: 0, y: 0, width: 18.0, height: 18.0),
               from: .zero, operation: .sourceOver, fraction: 1.0)
    NSGraphicsContext.restoreGraphicsState()
    var mask: [[Bool]] = []
    for y in 0..<pixels {
        var row: [Bool] = []
        for x in 0..<pixels {
            guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
                throw MessageError("Cannot sample menu bar glyph pixel")
            }
            row.append(color.brightnessComponent < 0.5)
        }
        mask.append(row)
    }
    return mask
}

private func inkRuns(_ row: [Bool]) -> [Int] {
    var runs: [Int] = []
    var start: Int?
    for (index, ink) in row.enumerated() {
        if ink && start == nil { start = index }
        if !ink, let begin = start {
            runs.append(index - begin)
            start = nil
        }
    }
    if let begin = start { runs.append(row.count - begin) }
    return runs
}

/// Verifies the menu bar template glyph is symmetric, centred, and keeps the
/// ring plus three distinct waveform bars readable at 1x and 2x.
private func qaMenuBarGlyph() throws {
    for scale in [1, 2] {
        let mask = try menuBarGlyphMask(scale: scale)
        let pixels = 18 * scale
        func ink(_ x: Int, _ y: Int) -> Bool { mask[y][x] }
        for y in 0..<pixels {
            for x in 0..<pixels {
                guard ink(x, y) == ink(pixels - 1 - x, y),
                      ink(x, y) == ink(x, pixels - 1 - y) else {
                    throw MessageError("MenuBar glyph is not symmetric at \(scale)x: (\(x),\(y))")
                }
            }
        }
        let centerRow = Array(mask[pixels / 2])
        let rowRuns = inkRuns(centerRow)
        guard rowRuns.count == 5, rowRuns[0] == rowRuns[4], rowRuns[1] == rowRuns[3] else {
            throw MessageError("MenuBar glyph center row must show ring + 3 bars at \(scale)x: \(rowRuns)")
        }
        let centerColumn = (0..<pixels).map { mask[$0][pixels / 2] }
        let centerRuns = inkRuns(centerColumn)
        let sideColumn = (0..<pixels).map { mask[$0][pixels / 2 - 3 * scale] }
        let sideRuns = inkRuns(sideColumn)
        guard centerRuns.count == 3, sideRuns.count == 3,
              centerRuns[1] > sideRuns[1], sideRuns[1] > 0 else {
            throw MessageError("MenuBar glyph waveform bars must be centred with a taller middle bar at \(scale)x: center=\(centerRuns) side=\(sideRuns)")
        }
        let inkCount = mask.flatMap { $0 }.filter { $0 }.count
        guard inkCount > pixels * pixels / 8 else {
            throw MessageError("MenuBar glyph coverage too small at \(scale)x: \(inkCount)")
        }
    }
}

/// Verifies the menu bar item renders supplied state without touching a remote.
func qaMenuBar() throws {
    try qaMenuBarGlyph()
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
    let target = NSObject()
    let checked = MenuBarController(target: target)
    defer { checked.retire() }
    guard let menu = Mirror(reflecting: checked).children.first(where: { $0.label == "menu" })?.value as? NSMenu else {
        throw MessageError("MenuBar menu is unavailable")
    }
    func allItems(_ menu: NSMenu) -> [NSMenuItem] {
        menu.items + menu.items.compactMap(\.submenu).flatMap(allItems)
    }
    let statusLines = Array(menu.items.prefix(2))
    let actionItems = allItems(menu).filter { $0.action != nil && $0.submenu == nil }
    let control = menu.items.first { $0.title == "控制面板…" }
    let quit = menu.items.first { $0.title.hasPrefix("退出") }
    guard !menu.autoenablesItems,
          statusLines.allSatisfy({ !$0.isEnabled && $0.action == nil && $0.title.isEmpty }),
          actionItems.count == 9,
          actionItems.allSatisfy({ $0.isEnabled && $0.target === target }),
          control?.keyEquivalent == "," && control?.keyEquivalentModifierMask.contains(.command) == true,
          quit?.keyEquivalent == "q" && quit?.keyEquivalentModifierMask.contains(.command) == true else {
        throw MessageError("MenuBar native menu structure, enablement, targets or shortcuts changed")
    }
    menu.update()
    guard actionItems.allSatisfy(\.isEnabled) else {
        throw MessageError("MenuBar menu.update() disabled explicit action items")
    }

    let before = checked.snapshot
    let object: AnyObject = checked
    guard let delegate = object as? NSMenuDelegate else {
        throw MessageError("MenuBarController does not observe menu tracking")
    }
    delegate.menuWillOpen?(menu)
    checked.refresh(status: "打开期间", spotlightColor: .systemGreen,
                   xiaomiStatus: "小米打开", xiaomiColor: .systemGreen,
                   effect: .box, updateVersion: "9.9.9", spotlightConnected: false)
    checked.setTimerElapsed(seconds: 127)
    guard checked.snapshot == before else {
        throw MessageError("MenuBar mutated the live menu while open: \(checked.snapshot)")
    }
    delegate.menuDidClose?(menu)
    let after = checked.snapshot
    guard after.statusTitle == "● Spotlight：打开期间",
          after.xiaomiStatusTitle == "● 小米遥控器：小米打开",
          after.timerTitle == "停止计时（02:07）",
          after.buttonTitle == " 02:07",
          after.updateTitle == "有新版本 9.9.9…",
          !after.spotlightMenuVisible,
          after.selectedEffectIndex == 3 else {
        throw MessageError("MenuBar did not flush deferred state after close: \(after)")
    }
    // Repeated updates while a menu is tracked must stay deferred, the last
    // one wins on close, closed updates apply immediately and a later open/close
    // must not replay stale deferred work.
    let trackedTarget = NSObject()
    let tracked = MenuBarController(target: trackedTarget)
    defer { tracked.retire() }
    guard let trackedMenu = Mirror(reflecting: tracked).children.first(where: { $0.label == "menu" })?.value as? NSMenu else {
        throw MessageError("MenuBar menu is unavailable for deferred tracking checks")
    }
    tracked.refresh(status: "初始状态", spotlightColor: .systemGreen,
                   xiaomiStatus: "初始遥控器", xiaomiColor: .systemGreen,
                   effect: .spotlight, updateVersion: "1.0.0", spotlightConnected: true)
    tracked.setTimerElapsed(seconds: 61)
    let trackedBaseline = tracked.snapshot
    guard trackedBaseline.statusTitle == "● Spotlight：初始状态",
          trackedBaseline.timerTitle == "停止计时（01:01）",
          trackedBaseline.buttonTitle == " 01:01" else {
        throw MessageError("MenuBar open-menu baseline mismatch: \(trackedBaseline)")
    }
    let trackedObject: AnyObject = tracked
    guard let trackedDelegate = trackedObject as? NSMenuDelegate else {
        throw MessageError("MenuBarController does not observe menu tracking")
    }
    trackedDelegate.menuWillOpen?(trackedMenu)
    tracked.refresh(status: "打开甲", spotlightColor: .systemOrange,
                   xiaomiStatus: "遥控器甲", xiaomiColor: .systemOrange,
                   effect: .laser, updateVersion: "2.0.0", spotlightConnected: false)
    guard tracked.snapshot == trackedBaseline, tracked.snapshot.buttonTitle == " 01:01" else {
        throw MessageError("MenuBar applied first refresh while open: \(tracked.snapshot)")
    }
    tracked.setTimerElapsed(seconds: 99)
    guard tracked.snapshot == trackedBaseline, tracked.snapshot.buttonTitle == " 01:01" else {
        throw MessageError("MenuBar applied first timer update while open: \(tracked.snapshot)")
    }
    tracked.refresh(status: "打开乙", spotlightColor: .systemGreen,
                   xiaomiStatus: "遥控器乙", xiaomiColor: .systemGreen,
                   effect: .magnify, updateVersion: "3.0.0", spotlightConnected: false)
    tracked.setTimerElapsed(seconds: 12)
    guard tracked.snapshot == trackedBaseline, tracked.snapshot.buttonTitle == " 01:01" else {
        throw MessageError("MenuBar applied middle updates while open: \(tracked.snapshot)")
    }
    tracked.refresh(status: "最终丙", spotlightColor: .systemGreen,
                   xiaomiStatus: "最终遥控器", xiaomiColor: .systemGreen,
                   effect: .box, updateVersion: "4.0.0", spotlightConnected: false)
    tracked.setTimerElapsed(seconds: 42)
    guard tracked.snapshot == trackedBaseline, tracked.snapshot.buttonTitle == " 01:01" else {
        throw MessageError("MenuBar applied final deferred updates while open: \(tracked.snapshot)")
    }
    trackedDelegate.menuDidClose?(trackedMenu)
    let settled = tracked.snapshot
    guard settled != trackedBaseline,
          settled.statusTitle == "● Spotlight：最终丙",
          settled.xiaomiStatusTitle == "● 小米遥控器：最终遥控器",
          settled.timerTitle == "停止计时（00:42）",
          settled.buttonTitle == " 00:42",
          settled.updateTitle == "有新版本 4.0.0…",
          !settled.spotlightMenuVisible,
          settled.effectTitle == "演示效果：方框高亮",
          settled.selectedEffectIndex == 3 else {
        throw MessageError("MenuBar did not apply last deferred values after close: \(settled)")
    }
    tracked.refresh(status: "关闭后立即", spotlightColor: .systemGreen,
                   xiaomiStatus: "关闭后遥控器", xiaomiColor: .systemGreen,
                   effect: .magnify, updateVersion: "5.0.0", spotlightConnected: true)
    tracked.setTimerElapsed(seconds: 75)
    let immediate = tracked.snapshot
    guard immediate.statusTitle == "● Spotlight：关闭后立即",
          immediate.xiaomiStatusTitle == "● 小米遥控器：关闭后遥控器",
          immediate.timerTitle == "停止计时（01:15）",
          immediate.buttonTitle == " 01:15",
          immediate.updateTitle == "有新版本 5.0.0…",
          immediate.spotlightMenuVisible,
          immediate.effectTitle == "演示效果：实时放大",
          immediate.selectedEffectIndex == 2 else {
        throw MessageError("MenuBar closed updates did not apply immediately: \(immediate)")
    }
    trackedDelegate.menuWillOpen?(trackedMenu)
    trackedDelegate.menuDidClose?(trackedMenu)
    guard tracked.snapshot == immediate else {
        throw MessageError("MenuBar replayed stale deferred state on reopen/close: \(tracked.snapshot)")
    }
    trackedDelegate.menuWillOpen?(trackedMenu)
    tracked.refresh(status: "再次打开", spotlightColor: .systemGreen,
                   xiaomiStatus: "再次遥控器", xiaomiColor: .systemGreen,
                   effect: .box, updateVersion: "6.0.0", spotlightConnected: true)
    tracked.setTimerElapsed(seconds: 8)
    guard tracked.snapshot == immediate else {
        throw MessageError("MenuBar mutated on second open before close: \(tracked.snapshot)")
    }
    trackedDelegate.menuDidClose?(trackedMenu)
    let secondSettled = tracked.snapshot
    guard secondSettled.statusTitle == "● Spotlight：再次打开",
          secondSettled.xiaomiStatusTitle == "● 小米遥控器：再次遥控器",
          secondSettled.timerTitle == "停止计时（00:08）",
          secondSettled.buttonTitle == " 00:08",
          secondSettled.updateTitle == "有新版本 6.0.0…",
          secondSettled.effectTitle == "演示效果：方框高亮",
          secondSettled.selectedEffectIndex == 3 else {
        throw MessageError("MenuBar second open/close did not apply last values once: \(secondSettled)")
    }
    trackedDelegate.menuWillOpen?(NSMenu())
    tracked.refresh(status: "外部菜单", spotlightColor: .systemGreen,
                   xiaomiStatus: "外部遥控器", xiaomiColor: .systemGreen,
                   effect: .spotlight, updateVersion: nil, spotlightConnected: false)
    guard tracked.snapshot.statusTitle == "● Spotlight：外部菜单",
          tracked.snapshot.timerTitle == "停止计时（00:08）" else {
        throw MessageError("MenuBar deferred updates for a foreign menu: \(tracked.snapshot)")
    }
    guard !AppController.activationQueriesPermissions(panelVisible: false),
          AppController.activationQueriesPermissions(panelVisible: true) else {
        throw MessageError("Hidden panel activation must not query TCC permissions")
    }
    print("PASS menu bar: status, effect selection, update title, timer elapsed, native menu semantics, repeated deferred tracking updates, immediate post-close updates, reopen without stale replay and activation permission policy")
}
