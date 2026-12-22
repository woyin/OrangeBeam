import AppKit
import Foundation
import OrangeBeamCore

/// Owns the menu bar item, its menu items and the timer title. Application
/// decisions stay in AppController; this type only renders the supplied state.
final class MenuBarController {
    struct Snapshot: Equatable {
        let statusTitle: String
        let effectTitle: String
        let updateTitle: String
        let timerTitle: String
        let buttonTitle: String
        let selectedEffectIndex: Int?
    }

    private let statusItem: NSStatusItem
    private let statusMenuItem: NSMenuItem
    private let effectMenuItem: NSMenuItem
    private let effectItems: [NSMenuItem]
    private let timerItem: NSMenuItem
    private let updateItem: NSMenuItem
    private var timerClock: UInt64?

    init(target: NSObject) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)

        func item(_ title: String, _ action: Selector, _ key: String, in menu: NSMenu) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = target
            menu.addItem(item)
            return item
        }

        let effects = NSMenu()
        effects.autoenablesItems = false
        var effectItems: [NSMenuItem] = []
        for (index, effect) in EFFECTS.enumerated() {
            let item = item(effectName(effect), #selector(AppController.selectEffect(_:)), "", in: effects)
            item.tag = index
            effectItems.append(item)
        }
        let effectParent = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        effectParent.submenu = effects
        menu.addItem(effectParent)

        menu.addItem(NSMenuItem.separator())
        let timer = item("开始计时", #selector(AppController.toggleTimerMenu(_:)), "", in: menu)
        _ = item("课堂倒计时…", #selector(AppController.toggleCountdownMenu(_:)), "", in: menu)
        menu.addItem(NSMenuItem.separator())
        _ = item("控制面板…", #selector(AppController.showControlsAction(_:)), ",", in: menu)
        let update = item("检查更新…", #selector(AppController.checkUpdatesAction(_:)), "", in: menu)
        menu.addItem(NSMenuItem.separator())
        _ = item("退出\(orangeBeamAppName())", #selector(AppController.quitAction(_:)), "q", in: menu)

        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = status.button {
            button.image = Self.statusGlyph()
            button.imagePosition = .imageLeft
            button.title = ""
            button.toolTip = orangeBeamAppName()
        }
        status.menu = menu

        self.statusItem = status
        self.statusMenuItem = statusLine
        self.effectMenuItem = effectParent
        self.effectItems = effectItems
        self.timerItem = timer
        self.updateItem = update
    }

    var snapshot: Snapshot {
        Snapshot(
            statusTitle: statusMenuItem.title,
            effectTitle: effectMenuItem.title,
            updateTitle: updateItem.title,
            timerTitle: timerItem.title,
            buttonTitle: statusItem.button?.title ?? "",
            selectedEffectIndex: effectItems.firstIndex { $0.state == .on }
        )
    }

    func refresh(status: String, effect: Effect, updateVersion: String?) {
        statusMenuItem.title = "● \(status)"
        effectMenuItem.title = "特效：\(effectName(effect))"
        updateItem.title = updateVersion.map { "有新版本 \($0)…" } ?? "检查更新…"
        let selected = EFFECTS.firstIndex(of: effect) ?? 0
        for (index, item) in effectItems.enumerated() {
            let state: NSControl.StateValue = index == selected ? .on : .off
            if item.state != state {
                item.state = state
            }
        }
    }

    func setTimerElapsed(seconds: UInt64?) {
        // Titles can change only with the whole second; otherwise skip the work.
        if timerClock == seconds { return }
        timerClock = seconds
        let clock = seconds.map { String(format: "%02d:%02d", $0 / 60, $0 % 60) }
        let title = clock.map { "停止计时（\($0)）" } ?? "开始计时"
        if timerItem.title != title {
            timerItem.title = title
        }
        if let button = statusItem.button {
            let status = clock.map { " \($0)" } ?? ""
            if button.title != status {
                button.title = status
            }
        }
    }

    func retire() {
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    /// Menu bar glyph: the app icon's lamp, light cone and pool as a template
    /// image, so macOS tints it for light, dark and highlighted menu bars.
    private static func statusGlyph() -> NSImage? {
        let image = NSImage(size: NSSize(width: 18.0, height: 18.0), flipped: false) { _ in
            let ink = { (alpha: CGFloat) -> NSColor in
                NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: alpha)
            }
            ink(1.0).setFill()
            NSBezierPath(rect: NSRect(x: 8.4, y: 16.2, width: 1.2, height: 1.6)).fill()
            NSBezierPath(
                roundedRect: NSRect(x: 5.5, y: 13.4, width: 7.0, height: 3.0),
                xRadius: 1.3,
                yRadius: 1.3
            ).fill()
            let cone = NSBezierPath()
            cone.move(to: NSPoint(x: 7.0, y: 13.4))
            cone.line(to: NSPoint(x: 11.0, y: 13.4))
            cone.line(to: NSPoint(x: 15.2, y: 4.4))
            cone.line(to: NSPoint(x: 2.8, y: 4.4))
            cone.close()
            ink(0.45).setFill()
            cone.fill()
            ink(1.0).setFill()
            NSBezierPath(ovalIn: NSRect(x: 2.0, y: 1.6, width: 14.0, height: 4.6)).fill()
            return true
        }
        image.isTemplate = true
        return image
    }
}
