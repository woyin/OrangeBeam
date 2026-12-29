import AppKit
import Foundation
import OrangeBeamCore

/// Opt-in, event-driven timestamps for the status-item menu path. Disabled
/// unless ORANGE_BEAM_MENU_DIAG=1; no monitor, timer or external app data.
enum MenuDiagnostics {
    static let enabled = ProcessInfo.processInfo.environment["ORANGE_BEAM_MENU_DIAG"] == "1"

    static func log(_ event: @autoclosure () -> String) {
        guard enabled else { return }
        let line = String(format: "MENU DIAG t=%.3f %@\n", ProcessInfo.processInfo.systemUptime, event())
        if let data = line.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }
}

/// Owns the menu bar item, its menu items and the timer title. Application
/// decisions stay in AppController; this type only renders the supplied state.
final class MenuBarController: NSObject, NSMenuDelegate {
    struct Snapshot: Equatable {
        let statusTitle: String
        let xiaomiStatusTitle: String
        let spotlightMenuVisible: Bool
        let spotlightSubmenuTitles: [String]
        let topLevelTitles: [String]
        let effectTitle: String
        let updateTitle: String
        let timerTitle: String
        let buttonTitle: String
        let selectedEffectIndex: Int?
    }

    private let menu: NSMenu
    private let statusItem: NSStatusItem
    private let statusMenuItem: NSMenuItem
    private let xiaomiStatusMenuItem: NSMenuItem
    private let spotlightMenuItem: NSMenuItem
    private let effectMenuItem: NSMenuItem
    private let effectItems: [NSMenuItem]
    private let timerItem: NSMenuItem
    private let updateItem: NSMenuItem
    private var timerClock: UInt64?
    private var isMenuOpen = false
    private var deferredRefresh: (() -> Void)?
    private var deferredTimer: (() -> Void)?

    init(target: NSObject) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        let xiaomiStatusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        xiaomiStatusLine.isEnabled = false
        menu.addItem(xiaomiStatusLine)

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

        // Presentation effects and timer belong to Spotlight and appear only
        // while a remote is connected. The classroom countdown is a standalone
        // tool and stays reachable even when Spotlight is disabled.
        let spotlightMenu = NSMenu()
        spotlightMenu.autoenablesItems = false
        spotlightMenu.addItem(effectParent)
        spotlightMenu.addItem(NSMenuItem.separator())
        let timer = item("开始计时", #selector(AppController.toggleTimerMenu(_:)), "", in: spotlightMenu)
        let spotlightParent = NSMenuItem(title: "Spotlight", action: nil, keyEquivalent: "")
        spotlightParent.submenu = spotlightMenu
        menu.addItem(spotlightParent)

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

        self.menu = menu
        self.statusItem = status
        self.statusMenuItem = statusLine
        self.xiaomiStatusMenuItem = xiaomiStatusLine
        self.spotlightMenuItem = spotlightParent
        self.effectMenuItem = effectParent
        self.effectItems = effectItems
        self.timerItem = timer
        self.updateItem = update
        super.init()
        menu.delegate = self
    }

    // MARK: NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        isMenuOpen = true
        MenuDiagnostics.log("menuWillOpen")
    }

    func menuDidOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        MenuDiagnostics.log("menuDidOpen")
    }

    func menuWillClose(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        MenuDiagnostics.log("menuWillClose")
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        isMenuOpen = false
        let refresh = deferredRefresh
        let timer = deferredTimer
        deferredRefresh = nil
        deferredTimer = nil
        refresh?()
        timer?()
        MenuDiagnostics.log("menuDidClose flushed=\(refresh != nil || timer != nil)")
    }

    var snapshot: Snapshot {
        Snapshot(
            statusTitle: statusMenuItem.title,
            xiaomiStatusTitle: xiaomiStatusMenuItem.title,
            spotlightMenuVisible: !spotlightMenuItem.isHidden,
            spotlightSubmenuTitles: spotlightMenuItem.submenu?.items.map(\.title) ?? [],
            topLevelTitles: menu.items
                .filter { !$0.isSeparatorItem && !$0.isHidden }
                .map(\.title),
            effectTitle: effectMenuItem.title,
            updateTitle: updateItem.title,
            timerTitle: timerItem.title,
            buttonTitle: statusItem.button?.title ?? "",
            selectedEffectIndex: effectItems.firstIndex { $0.state == .on }
        )
    }

    func refresh(
        status: String,
        spotlightColor: NSColor,
        xiaomiStatus: String,
        xiaomiColor: NSColor,
        effect: Effect,
        updateVersion: String?,
        spotlightConnected: Bool
    ) {
        if isMenuOpen {
            deferredRefresh = { [weak self] in
                self?.refresh(
                    status: status,
                    spotlightColor: spotlightColor,
                    xiaomiStatus: xiaomiStatus,
                    xiaomiColor: xiaomiColor,
                    effect: effect,
                    updateVersion: updateVersion,
                    spotlightConnected: spotlightConnected
                )
            }
            MenuDiagnostics.log("deferredRefresh")
            return
        }
        Self.applyStatus(statusMenuItem, device: "Spotlight", status: status, color: spotlightColor)
        Self.applyStatus(xiaomiStatusMenuItem, device: "小米遥控器", status: xiaomiStatus, color: xiaomiColor)
        spotlightMenuItem.isHidden = !spotlightConnected
        effectMenuItem.title = "演示效果：\(effectName(effect))"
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
        if isMenuOpen {
            deferredTimer = { [weak self] in
                self?.setTimerElapsed(seconds: seconds)
            }
            MenuDiagnostics.log("deferredTimer")
            return
        }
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
        MenuDiagnostics.log("retire")
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    private static func deviceStatusTitle(device: String, status: String) -> String {
        let trimmed = status.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.contains(device) ? "● \(trimmed)" : "● \(device)：\(trimmed)"
    }

    static let connectedMenuColor = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return NSColor(srgbRed: 0.39, green: 0.91, blue: 0.56, alpha: 1)
        }
        return NSColor(srgbRed: 0, green: 0.40, blue: 0.20, alpha: 1)
    }

    private static func applyStatus(
        _ item: NSMenuItem,
        device: String,
        status: String,
        color: NSColor
    ) {
        let title = deviceStatusTitle(device: device, status: status)
        item.attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.menuFont(ofSize: 0),
                .foregroundColor: color,
            ]
        )
        // AppKit dims even explicit attributed colors on disabled menu items.
        // Keep the status noninteractive and let the label draw at full contrast.
        guard color == .systemGreen else {
            item.view = nil
            return
        }
        let label = (item.view?.subviews.first as? NSTextField) ?? NSTextField(labelWithString: "")
        label.stringValue = title
        label.font = NSFont.menuFont(ofSize: 0)
        label.textColor = connectedMenuColor
        label.sizeToFit()
        let row = item.view ?? NSView()
        row.setFrameSize(NSSize(width: label.frame.width + 32, height: 24))
        label.setFrameOrigin(NSPoint(x: 14, y: floor((row.frame.height - label.frame.height) / 2)))
        if item.view == nil {
            row.addSubview(label)
            item.view = row
        }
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
