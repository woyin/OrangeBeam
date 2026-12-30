import AppKit
import CoreGraphics
import Foundation
@testable import OrangeBeamAppKit
import OrangeBeamCore

/// Compare actual controls to the bezel, including tabs selected after launch.
private func qaTabs() throws {
    let panel = ControlPanel(settings: Settings())
    let window = panel.window
    guard let content = window.contentView,
          let root = content.subviews.first as? NSStackView,
          let tabs = root.arrangedSubviews.compactMap({ $0 as? NSTabView }).first else {
        throw MessageError("Missing tabs")
    }
    let expectedTabs = ["系统", "Spotlight", "小米遥控器", "鼠标"]
    guard tabs.tabViewItems.map(\.label) == expectedTabs else {
        throw MessageError("Expected four settings pages, got \(tabs.tabViewItems.map(\.label))")
    }

    func controls(in view: NSView) -> [NSControl] {
        if view.isHidden || view is NSScroller { return [] }
        if let control = view as? NSControl { return [control] }
        return view.subviews.flatMap { controls(in: $0) }
    }

    func inspect(_ controls: [NSControl], inside boundary: NSRect, in view: NSView, context: String) throws {
        var occupied: [(String, NSRect)] = []
        for control in controls {
            let rect = view.convert(control.bounds, from: control)
            let intrinsic = control.intrinsicContentSize
            let field = control as? NSTextField
            let label = field?.stringValue ?? (control as? NSButton)?.title ?? String(describing: type(of: control))
            if rect.isEmpty || !boundary.contains(rect) {
                throw MessageError("\(context): \(label) outside bounds: \(rect) vs \(boundary)")
            }
            if let other = occupied.first(where: { $0.1.intersects(rect.insetBy(dx: 0.5, dy: 0.5)) }) {
                throw MessageError("\(context): overlapping controls \(label) at \(rect), \(other.0) at \(other.1)")
            }
            occupied.append((label, rect))
            let hasFullTextInHelp = !label.isEmpty && control.toolTip == label && field?.isEditable == false
            if intrinsic.height > rect.height + 1 || (!hasFullTextInHelp && intrinsic.width > rect.width + 1) {
                throw MessageError("\(context): compressed \(label): \(rect.size) vs \(intrinsic)")
            }
        }
    }

    guard tabs.selectedTabViewItem === tabs.tabViewItems.first else {
        throw MessageError("System should be selected initially")
    }
    let requiredLabels = [
        ["设备功能", "权限", "更新", "关于"],
        ["Spotlight 翻页器", "速度挡位", "长按下一页", "演示效果", "当前特效", "背景遮罩", "演讲计时", "课堂倒计时"],
        ["小米遥控器", "双击间隔", "长按阈值", "语音输入", "语音触发键", "音频驱动", "虚拟音频设备"],
        ["鼠标滚动", "滚动步长", "滚动速度", "平滑时长"],
    ]
    let effectCases: [(Effect, [String], [String])] = [
        (.spotlight, ["光圈半径", "背景遮罩"], ["光点大小", "边框粗细", "放大倍数"]),
        (.laser, ["光点大小"], ["光圈半径", "背景遮罩", "边框粗细", "放大倍数"]),
        (.magnify, ["镜头半径", "背景遮罩", "放大倍数"], ["光点大小", "边框粗细"]),
        (.box, ["边框粗细", "背景遮罩"], ["光圈半径", "光点大小", "放大倍数"]),
    ]
    for (effect, expected, unwanted) in effectCases {
        panel.setEffect(effect)
        tabs.selectTabViewItem(tabs.tabViewItems[1])
        window.layoutIfNeeded()
        guard let page = tabs.tabViewItems[1].view else {
            throw MessageError("Missing Spotlight page for effect options")
        }
        let labels = Set(controls(in: page).compactMap { ($0 as? NSTextField)?.stringValue })
        for label in expected where !labels.contains(label) {
            throw MessageError("Effect \(effect) is missing option \(label); got \(labels.sorted())")
        }
        for label in unwanted where labels.contains(label) {
            throw MessageError("Effect \(effect) still shows unrelated option \(label)")
        }
    }
    for scenario in 0..<3 {
        let connected = scenario != 0
        let custom = scenario == 2 ? 150 : 10
        panel.apply(settings: Settings(pointerSpeedPreset: scenario == 0 ? .default : scenario == 1 ? .full100 : .custom(custom),
                                       pointerSpeedCustom: custom))
        panel.applyVoice(VoiceInputSettings(driverMode: scenario == 2 ? .bundled : .existing))
        panel.setVoiceDevices([
            AudioOutputDevice(id: 1, uid: "MiRemoteV2ch_UID", name: "MiRemoteV 2ch"),
            AudioOutputDevice(id: 2, uid: "OrangeBeam2ch_UID", name: "OrangeBeam 2ch"),
        ], selectedUID: scenario == 2 ? "OrangeBeam2ch_UID" : "MiRemoteV2ch_UID")
        panel.setVoiceDriverStatus(
            scenario == 2 ? "橙现驱动已安装并加载：OrangeBeam 2ch" : "现有驱动：MiRemoteV 2ch",
            actionTitle: scenario == 2 ? "卸载驱动…" : nil,
            actionEnabled: true
        )
        panel.setStatus(color: connected ? .systemGreen : .systemOrange,
                        text: connected ? "已连接 Logitech Spotlight · Bluetooth Low Energy" : "等待 Spotlight",
                        shortText: connected ? "蓝牙已连接" : "未找到")
        panel.setXiaomiHeaderStatus(color: connected ? .systemGreen : .secondaryLabelColor,
                                    text: connected ? "已连接 · 按键映射已启用" : "等待小米遥控器",
                                    shortText: connected ? "已连接 · 映射启用" : "等待连接")
        panel.setEffect(.box)
        panel.setMessage(connected ? String(repeating: "连接诊断：Spotlight 已就绪。", count: 18) : "")
        let readback = ["连接 Spotlight 后生效", "硬件读回：12.00x (0c00) · 退出恢复 24.00x (1800)",
                        "硬件原值：24.00x (1800)"][scenario]
        panel.setPointerReadback(readback, actual: [nil, 0x0c00, 0x1800][scenario], original: connected ? 0x1800 : nil)
        panel.setElapsed(seconds: connected ? 359_999 : nil, running: connected)
        panel.setCountdown([Countdown.idle, .paused(seconds: 5999), .overtime(since: 0)][scenario], now: 36001)
        let permissions = [[false, false, false, false], [true, false, true, true], [true, true, true, true]][scenario]
        panel.setPermissions(permissions)
        panel.setUpdateStatus(connected ? String(repeating: "更新检查失败，请稍后重试。", count: 18) : "当前已是最新版本")

        for (index, item) in tabs.tabViewItems.enumerated() {
            tabs.selectTabViewItem(item)
            window.layoutIfNeeded()
            guard let page = item.view, page.window === window else {
                throw MessageError("Missing visible AppKit page \(item.label)")
            }
            let pageControls = controls(in: page)
            let labels = pageControls.compactMap { ($0 as? NSTextField)?.stringValue }
            guard requiredLabels[index].allSatisfy(labels.contains) else {
                throw MessageError("Missing settings content on \(item.label)")
            }
            if item.label == "Spotlight" {
                let expectedReadback = ["连接 Spotlight 后生效", "当前速度：50% · 断开后恢复 100%", "当前速度：100%（设备原值）"][scenario]
                guard let segment = pageControls.compactMap({ $0 as? NSSegmentedControl }).first,
                      segment.selectedSegment == [3, 3, 4][scenario],
                      labels.contains("\(custom)%"),
                      pageControls.contains(where: { ($0 as? NSTextField)?.stringValue == expectedReadback && $0.toolTip == readback }) else {
                    throw MessageError("Pointer speed preset, custom percentage or readback mismatch")
                }
            }
            if item.label == "系统" {
                let visible = pageControls.compactMap { $0 as? NSButton }.filter { $0.title == "去设置" }.count
                let buttonTitles = Set(pageControls.compactMap { ($0 as? NSButton)?.title })
                guard visible == permissions.filter({ !$0 }).count,
                      buttonTitles.contains("启用 Spotlight"),
                      buttonTitles.contains("启用小米遥控器") else {
                    throw MessageError("Incorrect visible device or permission buttons")
                }
            }
            let document = (page as? NSScrollView)?.documentView ?? page
            let pageBounds = tabs.convert(document.bounds, from: document).insetBy(dx: 6, dy: 6)
            try inspect(pageControls, inside: pageBounds, in: tabs, context: item.label)
            let headerViews = root.arrangedSubviews.filter { $0 !== tabs }
            let header = headerViews.flatMap { controls(in: $0) }
            let headerLabels = header.compactMap { ($0 as? NSTextField)?.stringValue }
            func allViews(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(allViews) }
            let headerImages = headerViews.flatMap(allViews).compactMap { $0 as? NSImageView }
            let expectedSpotlightShort = connected ? "蓝牙已连接" : "未找到"
            let expectedXiaomiShort = connected ? "已连接 · 映射启用" : "等待连接"
            guard headerLabels.contains("Spotlight"),
                  headerLabels.contains("小米遥控器"),
                  headerLabels.contains(expectedSpotlightShort),
                  headerLabels.contains(expectedXiaomiShort),
                  headerImages.count >= 2,
                  headerImages.allSatisfy({ $0.image != nil }),
                  AppResources.image(forResource: "Spotlight-remote-photo", withExtension: "png") != nil,
                  AppResources.image(forResource: "RC001-remote-photo", withExtension: "png") != nil,
                  !header.contains(where: { ($0 as? NSButton)?.title.contains("Spotlight") == true }) else {
                throw MessageError("Compact device header missing above \(item.label): \(headerLabels)")
            }
            var headerBounds = content.bounds.insetBy(dx: 6, dy: 6)
            let tabTop = content.convert(tabs.bounds, from: tabs).maxY
            headerBounds.size.height = headerBounds.maxY - tabTop
            headerBounds.origin.y = tabTop
            try inspect(header, inside: headerBounds, in: content, context: "\(item.label) header")
            guard let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else {
                throw MessageError("Cannot allocate AppKit bitmap for \(item.label)")
            }
            content.cacheDisplay(in: content.bounds, to: bitmap)
        }
    }

    // System master switches change device tabs. 系统 and 鼠标 remain available.
    panel.selectTab(identifier: "system")
    panel.apply(settings: Settings(spotlightEnabled: false, xiaomiEnabled: false))
    guard tabs.tabViewItems.map(\.label) == ["系统", "鼠标"],
          (tabs.selectedTabViewItem?.identifier as? String) == "system",
          let systemPage = tabs.selectedTabViewItem?.view else {
        throw MessageError("Disabled devices should leave the System and Mouse tabs")
    }
    let systemButtons = controls(in: systemPage).compactMap { $0 as? NSButton }
    guard let spotlightSwitch = systemButtons.first(where: { $0.title == "启用 Spotlight" }),
          let xiaomiSwitch = systemButtons.first(where: { $0.title == "启用小米遥控器" }),
          spotlightSwitch.state == .off, xiaomiSwitch.state == .off else {
        throw MessageError("System device master switches missing or not off")
    }
    xiaomiSwitch.performClick(nil)
    guard tabs.tabViewItems.map(\.label) == ["系统", "小米遥控器", "鼠标"],
          (tabs.selectedTabViewItem?.identifier as? String) == "system",
          let xiaomiItem = tabs.tabViewItems.first(where: { $0.label == "小米遥控器" }),
          let xiaomiPage = xiaomiItem.view else {
        throw MessageError("Enabling Xiaomi should add its tab and keep System selected")
    }
    window.layoutIfNeeded()
    let subordinate = controls(in: xiaomiPage).compactMap { $0 as? NSButton }
    guard subordinate.first(where: { $0.title == "启用小米遥控器按键映射" })?.isEnabled == true,
          subordinate.first(where: { $0.title == "启用语音输入" })?.isEnabled == true else {
        throw MessageError("Xiaomi tab controls should be enabled after enabling the master switch")
    }
    spotlightSwitch.performClick(nil)
    guard tabs.tabViewItems.map(\.label) == ["系统", "Spotlight", "小米遥控器", "鼠标"],
          (tabs.selectedTabViewItem?.identifier as? String) == "system" else {
        throw MessageError("Enabling both devices should show all four tabs")
    }
    // Removing the currently selected device tab falls back to 系统.
    tabs.selectTabViewItem(xiaomiItem)
    panel.apply(settings: Settings(spotlightEnabled: true, xiaomiEnabled: false))
    guard tabs.tabViewItems.map(\.label) == ["系统", "Spotlight", "鼠标"],
          (tabs.selectedTabViewItem?.identifier as? String) == "system" else {
        throw MessageError("Removing the selected Xiaomi tab should fall back to System")
    }
    tabs.selectTabViewItem(tabs.tabViewItems[1])
    panel.apply(settings: Settings(spotlightEnabled: false, xiaomiEnabled: false))
    guard tabs.tabViewItems.map(\.label) == ["系统", "鼠标"],
          (tabs.selectedTabViewItem?.identifier as? String) == "system" else {
        throw MessageError("Removing the selected Spotlight tab should fall back to System")
    }
    guard let mouseItem = tabs.tabViewItems.first(where: { ($0.identifier as? String) == "mouse" }),
          let mousePage = mouseItem.view else {
        throw MessageError("Missing Mouse settings page")
    }
    let panelSize = window.frame.size
    tabs.selectTabViewItem(mouseItem)
    var updates: [MouseScrollSettings] = []
    panel.onMouseScrollChanged = { updates.append($0) }
    var settings = Settings()
    settings.mouseScroll.reverseHorizontal = true
    settings.mouseScroll.step = 21.5
    settings.mouseScroll.speed = 1.25
    settings.mouseScroll.duration = 2.20
    panel.apply(settings: settings)
    window.layoutIfNeeded()

    let mouseControls = controls(in: mousePage)
    let buttons = mouseControls.compactMap { $0 as? NSButton }
    let sliders = mouseControls.compactMap { $0 as? NSSlider }
    let labels = mouseControls.compactMap { ($0 as? NSTextField)?.stringValue }
    guard tabs.selectedTabViewItem === mouseItem, updates.isEmpty,
          let vertical = buttons.first(where: { $0.title == "反转垂直滚动" }), vertical.state == .off,
          let horizontal = buttons.first(where: { $0.title == "反转水平滚动" }), horizontal.state == .on,
          let smooth = buttons.first(where: { $0.title == "平滑滚动" }), smooth.state == .off,
          let exceptions = buttons.first(where: { $0.title == "应用例外（1）…" }),
          let mousePanel = exceptions.target as? MousePanelView,
          let reset = buttons.first(where: { $0.title == "恢复默认" }),
          sliders.count == 3,
          let step = sliders.first(where: { $0.minValue == 1 && $0.maxValue == 100 }),
          let speed = sliders.first(where: { $0.minValue == 0.5 && $0.maxValue == 5 }),
          let duration = sliders.first(where: { $0.minValue == 0.1 && $0.maxValue == 5 }),
          step.doubleValue == 21.5, speed.doubleValue == 1.25, duration.doubleValue == 2.20,
          !step.isEnabled, !speed.isEnabled, !duration.isEnabled,
          ["21.5", "1.25", "2.20"].allSatisfy(labels.contains),
          labels.contains(where: { $0.contains("Mos") }) else {
        throw MessageError("Mouse settings readback or slider ranges mismatch")
    }
    func send(_ control: NSControl) throws {
        guard control.sendAction(control.action, to: control.target) else {
            throw MessageError("Missing Mouse control action")
        }
    }
    vertical.state = .on
    try send(vertical)
    horizontal.state = .off
    try send(horizontal)
    smooth.state = .on
    try send(smooth)
    guard step.isEnabled, speed.isEnabled, duration.isEnabled else {
        throw MessageError("Smoothing sliders should be available when enabled")
    }
    step.doubleValue = 100
    try send(step)
    speed.doubleValue = 5
    try send(speed)
    duration.doubleValue = 0.1
    try send(duration)
    var editorInputs: [[String: ScrollException]] = []
    mousePanel.editExceptions = { rules in
        editorInputs.append(rules)
        return nil
    }
    try send(exceptions)
    guard updates.count == 6, exceptions.title == "应用例外（1）…",
          editorInputs == [settings.mouseScroll.exceptions] else {
        throw MessageError("Canceling Mouse exceptions changed settings or the count")
    }
    let savedRules: [String: ScrollException] = ["com.example.one": .smooth, "com.example.two": .reverse]
    mousePanel.editExceptions = { rules in
        editorInputs.append(rules)
        return savedRules
    }
    try send(exceptions)
    guard exceptions.title == "应用例外（2）…",
          editorInputs == [settings.mouseScroll.exceptions, settings.mouseScroll.exceptions] else {
        throw MessageError("Saving Mouse exceptions did not update the count")
    }
    window.layoutIfNeeded()
    let mouseDocument = (mousePage as? NSScrollView)?.documentView ?? mousePage
    let mouseBounds = tabs.convert(mouseDocument.bounds, from: mouseDocument).insetBy(dx: 6, dy: 6)
    try inspect(mouseControls, inside: mouseBounds, in: tabs, context: "鼠标应用例外保存后")
    var expectedAfterEdit = updates[5]
    expectedAfterEdit.exceptions = savedRules
    guard updates.count == 7, updates.last == expectedAfterEdit,
          updates[0].reverseVertical && updates[0].reverseHorizontal,
          updates[1].reverseVertical && !updates[1].reverseHorizontal,
          let latest = updates.last, latest.smooth,
          updates[5].exceptions == settings.mouseScroll.exceptions,
          updates[3].step == 100 && updates[3].speed == 1.25 && updates[3].duration == 2.20,
          updates[4].step == 100 && updates[4].speed == 5 && updates[4].duration == 2.20,
          latest.step == 100 && latest.speed == 5 && latest.duration == 0.1 else {
        throw MessageError("Mouse settings callbacks did not preserve independent changes")
    }
    try send(reset)
    window.layoutIfNeeded()
    let resetLabels = mouseControls.compactMap { ($0 as? NSTextField)?.stringValue }
    guard updates.count == 8, updates.last == MouseScrollSettings(),
          vertical.state == .off, horizontal.state == .off, smooth.state == .off, exceptions.title == "应用例外（1）…",
          updates.last?.exceptions == ["cc.ffitch.shottr": [.smooth, .reverse]],
          !step.isEnabled, !speed.isEnabled, !duration.isEnabled,
          step.doubleValue == 33.6, speed.doubleValue == 2.70, duration.doubleValue == 4.35,
          ["33.6", "2.70", "4.35"].allSatisfy(resetLabels.contains) else {
        throw MessageError("Mouse reset did not restore defaults")
    }
    guard window.frame.size == panelSize else {
        throw MessageError("Mouse settings resized the panel")
    }
    print("PASS four native settings pages: layout, device tabs and Mouse settings callbacks")
}

private func qaApplicationEdges() throws {
    let data = Data(#"[{"tag_name":"draft","html_url":"a","draft":true},{"tag_name":"missing"},{"tag_name":"v1","html_url":"b"}]"#.utf8)
    let releases = try UpdateChecker.parseReleases(data)
    let bounds = tileBounds(extent: CGRect(x: 10, y: 20, width: 1920, height: 1080), center: .zero, radius: 60, zoom: 2, scale: 2)
    let toast = ToastPresenter()
    defer { toast.retire() }
    let shownAt = Date(timeIntervalSince1970: 100)
    toast.show("测试提醒", now: shownAt)
    let toastShown = toast.isShowing && toast.text == "测试提醒" && toast.expiresAt == shownAt.addingTimeInterval(5)
    toast.expireIfNeeded(now: shownAt.addingTimeInterval(4.9))
    let toastStillShown = toast.isShowing
    toast.expireIfNeeded(now: shownAt.addingTimeInterval(5))
    let toastExpired = !toast.isShowing
    let scheduler = UpdateChecker()
    scheduler.deferNextCheck(now: 100, delay: 30)
    let delayed = scheduler.updateDueAt == 130
    let notYetDue = !scheduler.maybeCheck(now: 129, settings: Settings(updateCheck: .daily), unixNow: 1_000, isDemo: false)
    scheduler.rescheduleNow()
    let reset = scheduler.updateDueAt == 0
    let disabled = !scheduler.maybeCheck(now: 0, settings: Settings(updateCheck: .off), unixNow: 1_000)
    let cooledDown = scheduler.updateDueAt == UpdateChecker.duePeriod
    guard releases.count == 1, releases.first?.tag == "v1",
          let bounds, bounds.pixelRect == CGRect(x: 10, y: 20, width: 316, height: 316),
          bounds.pointRect == CGRect(x: 0, y: 0, width: 158, height: 158),
          rectContains(outer: bounds.pointRect, inner: .zero),
          !rectContains(outer: bounds.pointRect, inner: bounds.pointRect.offsetBy(dx: 1, dy: 0)),
          delayed, notYetDue, reset, disabled, cooledDown,
          toastShown, toastStillShown, toastExpired else {
        throw MessageError("Unexpected release filtering, update scheduling or magnifier tile bounds")
    }
    print("PASS release filtering, update scheduling, toast lifetime and magnifier edge/cache bounds")
}

private func qaCountdown(directory: URL) throws {
    let countdown = CountdownOverlay(rememberFrame: false)
    defer { countdown.retire() }
    let panel = countdown.panel
    guard panel.isMovable, panel.canBecomeKey, !panel.ignoresMouseEvents,
          panel.styleMask.contains([.titled, .closable, .resizable]) else {
        throw MessageError("Countdown needs an interactive, movable window")
    }
    let normal = panel.frame
    panel.setContentSize(panel.contentMinSize)
    countdown.open(minutes: 5, seconds: 150)
    guard countdown.input.stringValue == "02:30", let surface = panel.contentView else { throw MessageError("Clock duration not restored") }
    // The presenter window must stay below the menu bar so it never covers the
    // status item; both the fullscreen toggle and drags clamp to visibleFrame.
    let screenNow = panel.screen ?? NSScreen.screens.first ?? NSScreen.main!
    let visibleNow = screenNow.visibleFrame
    _ = countdown.perform(Selector(("toggleScreenSize")))
    guard visibleNow.insetBy(dx: -1, dy: -1).contains(panel.frame) else {
        throw MessageError("Countdown fullscreen covers the menu bar: \(panel.frame) visible=\(visibleNow)")
    }
    _ = countdown.perform(Selector(("toggleScreenSize")))
    panel.setFrame(screenNow.frame, display: true)
    countdown.windowDidMove(Notification(name: NSWindow.didMoveNotification, object: panel))
    guard visibleNow.insetBy(dx: -1, dy: -1).contains(panel.frame) else {
        throw MessageError("Countdown drag covers the menu bar: \(panel.frame) visible=\(visibleNow)")
    }
    func allViews(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(allViews) }
    if let popup = allViews(surface).compactMap({ $0 as? NSPopUpButton }).first {
        let rect = surface.convert(popup.bounds, from: popup)
        guard surface.bounds.contains(rect) else {
            throw MessageError("Presentation screen selector is outside the setup panel: \(rect) vs \(surface.bounds)")
        }
    } else {
        throw MessageError("Presentation screen selector is missing")
    }
    func inspectClock() throws {
        panel.layoutIfNeeded()
        guard let footer = surface.subviews.first(where: { $0 is NSStackView }),
              surface.bounds.contains(footer.frame), surface.bounds.contains(countdown.time.frame),
              !footer.frame.intersects(countdown.time.frame) else {
            throw MessageError("Clock layout at minimum size: \(surface.subviews.map { $0.frame })")
        }
    }
    try inspectClock()
    countdown.render(.paused(seconds: 150))
    try inspectClock()
    countdown.render(.overtime(seconds: 60))
    try inspectClock()
    guard countdown.time.stringValue == "+01:00" else { throw MessageError("Invalid overtime display") }
    countdown.hide()
    panel.setFrame(normal, display: false)
    print("PASS minimum clock size, restored duration, pause and overtime")
    var requested: UInt32?
    countdown.onStart = { requested = $0 }
    countdown.open(minutes: 5)
    panel.layoutIfNeeded()
    guard let field = countdown.input.currentEditor() as? NSTextView,
          let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) else {
        throw MessageError("Countdown input unavailable")
    }
    field.insertText("02:30", replacementRange: NSRange(location: 0, length: field.string.utf16.count))
    field.interpretKeyEvents([enter])
    guard requested == 150 else { throw MessageError("Return failed to start 02:30, got \(String(describing: requested))") }
    print("PASS countdown Return 02:30 -> 150 seconds")
    countdown.hide()
    let level = panel.level
    if level.rawValue <= Int(CGWindowLevelForKey(.screenSaverWindow)) {
        throw MessageError("Countdown level \(level.rawValue) is not above the black screen")
    }
    countdown.render(.setup(minutes: 5, adjust: .unavailable))
    let setupFrame = panel.frame
    if !panel.isVisible {
        throw MessageError("Countdown setup panel is not visible")
    }
    if countdown.time.stringValue != "5 分钟" {
        throw MessageError("Countdown setup time is \(countdown.time.stringValue)")
    }
    let hint = countdown.hint.stringValue
    if hint != "无法用翻页键调整，3 秒后按 5 分钟开始" {
        throw MessageError("Countdown setup hint is \(hint)")
    }
    guard let content = panel.contentView else {
        throw MessageError("Countdown panel has no content view")
    }
    panel.layoutIfNeeded()
    let contentRect = content.bounds
    guard let layer = content.bitmapImageRepForCachingDisplay(in: contentRect) else {
        throw MessageError("Cannot allocate the countdown QA bitmap")
    }
    content.cacheDisplay(in: contentRect, to: layer)
    try writePNG(layer, to: directory.appendingPathComponent("countdown-setup.png"))
    var ink = 0
    var white = 0
    for y in 0..<layer.pixelsHigh {
        for x in 0..<layer.pixelsWide {
            guard let color = layer.colorAt(x: x, y: y) else { continue }
            if color.alphaComponent > 0.5 {
                ink += 1
                if color.redComponent > 0.9
                    && color.greenComponent > 0.9
                    && color.blueComponent > 0.9 {
                    white += 1
                }
            }
        }
    }
    if ink == 0 || white == 0 {
        throw MessageError("countdown-setup.png has no text: ink=\(ink) white=\(white)")
    }
    panel.setFrameOrigin(NSPoint(x: setupFrame.minX + 15, y: setupFrame.minY - 10))
    let moved = panel.frame
    countdown.render(.running(seconds: 11))
    let runningFrame = panel.frame
    guard moved != setupFrame,
          runningFrame != moved,
          runningFrame.width <= 400,
          runningFrame.height <= 180,
          panel.styleMask.contains(.fullSizeContentView),
          panel.titleVisibility == .hidden else {
        throw MessageError("Countdown did not collapse into a compact HUD: \(runningFrame) vs \(moved)")
    }
    countdown.updateTools(inside: true)
    panel.layoutIfNeeded()
    if let surface = panel.contentView {
        func subviews(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(subviews) }
        let buttons = subviews(surface).compactMap { $0 as? NSButton }.filter { !$0.isHidden }
        let toolButtons = buttons.filter { ["暂停", "继续", "重开", "−1 分钟", "+1 分钟", "结束计时"].contains($0.title) }
        guard toolButtons.count >= 4 else {
            throw MessageError("Compact HUD hover tools are missing: \(buttons.map(\.title))")
        }
        for button in toolButtons {
            let rect = surface.convert(button.bounds, from: button)
            guard surface.bounds.contains(rect), !rect.intersects(countdown.time.frame) else {
                throw MessageError("Compact HUD tool \(button.title) overlaps or leaves bounds: \(rect) vs \(countdown.time.frame)")
            }
        }
    }
    if countdown.time.stringValue != "00:11" || (countdown.time.textColor == .systemRed) {
        throw MessageError("Countdown at 11 s is not white 00:11")
    }
    countdown.render(.running(seconds: 10))
    if countdown.time.stringValue != "00:10" || !(countdown.time.textColor == .systemRed) {
        throw MessageError("Countdown at 10 s is not red 00:10")
    }
    countdown.render(.up)
    if countdown.time.stringValue != "时间到" {
        throw MessageError("Countdown finish time is \(countdown.time.stringValue)")
    }
    countdown.hide()
    if panel.isVisible {
        throw MessageError("Countdown panel stays visible when idle")
    }
    print(
        String(
            format: "PASS countdown window: level=%d setup=%.0fx%.0f running=%.0fx%.0f text=5 分钟/00:11/00:10/时间到 ink=%d white=%d",
            level.rawValue,
            setupFrame.size.width,
            setupFrame.size.height,
            runningFrame.size.width,
            runningFrame.size.height,
            ink,
            white
        )
    )
}

private func qaCountdownScreens() throws {
    let primaryID: UInt32 = 100
    let projectorID: UInt32 = 200
    let sideID: UInt32 = 300
    let primary = CountdownScreenSpec(id: primaryID, name: "MacBook", frame: NSRect(x: 0, y: 0, width: 1440, height: 900), isPrimary: true)
    let projector = CountdownScreenSpec(id: projectorID, name: "Projector", frame: NSRect(x: 1440, y: 0, width: 1920, height: 1080), isPrimary: false)
    let side = CountdownScreenSpec(id: sideID, name: "Side", frame: NSRect(x: -1280, y: 0, width: 1280, height: 720), isPrimary: false)

    let single = CountdownScreenLayout.presentationScreenID(specs: [primary], preferredID: nil)
    let singlePresenter = CountdownScreenLayout.presenterScreenID(specs: [primary], presentationID: single)
    guard single == nil, singlePresenter == primaryID,
          CountdownScreenLayout.auxiliaryScreenIDs(specs: [primary], presentationID: single, presenterID: singlePresenter).isEmpty else {
        throw MessageError("Single-screen countdown roles are wrong")
    }

    let twoSpecs = [primary, projector]
    let autoPresentation = CountdownScreenLayout.presentationScreenID(specs: twoSpecs, preferredID: nil)
    let autoPresenter = CountdownScreenLayout.presenterScreenID(specs: twoSpecs, presentationID: autoPresentation)
    guard autoPresentation == projectorID, autoPresenter == primaryID,
          CountdownScreenLayout.auxiliaryScreenIDs(specs: twoSpecs, presentationID: autoPresentation, presenterID: autoPresenter).isEmpty else {
        throw MessageError("Two-screen auto countdown roles are wrong")
    }
    let manualPresentation = CountdownScreenLayout.presentationScreenID(specs: twoSpecs, preferredID: primaryID)
    let manualPresenter = CountdownScreenLayout.presenterScreenID(specs: twoSpecs, presentationID: manualPresentation)
    guard manualPresentation == primaryID, manualPresenter == projectorID else {
        throw MessageError("Manual primary presentation role did not swap the presenter screen")
    }
    let fallback = CountdownScreenLayout.presentationScreenID(specs: twoSpecs, preferredID: 9999)
    guard fallback == projectorID else {
        throw MessageError("Disconnected presentation screen did not fall back")
    }

    let threeSpecs = [primary, projector, side]
    let threePresentation = CountdownScreenLayout.presentationScreenID(specs: threeSpecs, preferredID: nil)
    let threePresenter = CountdownScreenLayout.presenterScreenID(specs: threeSpecs, presentationID: threePresentation)
    guard threePresentation == projectorID, threePresenter == primaryID,
          CountdownScreenLayout.auxiliaryScreenIDs(specs: threeSpecs, presentationID: threePresentation, presenterID: threePresenter) == [sideID] else {
        throw MessageError("Three-screen countdown roles are wrong")
    }

    // Exercise the real window creation/update path with synthetic screen specs.
    let overlay = CountdownOverlay(rememberFrame: false)
    defer { overlay.retire() }
    overlay.open(minutes: 5)
    let realPrimaryID = (NSScreen.screens.first?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? primaryID
    let realPrimaryFrame = NSScreen.screens.first?.frame ?? primary.frame
    let realSpecs = [
        CountdownScreenSpec(id: realPrimaryID, name: "Primary", frame: realPrimaryFrame, isPrimary: true),
        CountdownScreenSpec(id: realPrimaryID &+ 1, name: "Projector", frame: NSRect(x: realPrimaryFrame.maxX, y: realPrimaryFrame.minY, width: 1920, height: 1080), isPrimary: false),
        CountdownScreenSpec(id: realPrimaryID &+ 2, name: "Side", frame: NSRect(x: realPrimaryFrame.minX - 1280, y: realPrimaryFrame.minY, width: 1280, height: 720), isPrimary: false),
    ]
    overlay.applyScreenLayout(realSpecs)
    guard let audience = overlay.audienceWindow,
          audience.isVisible,
          audience.frame == realSpecs[1].frame,
          audience.ignoresMouseEvents,
          !audience.canBecomeKey,
          audience.level.rawValue > Int(CGWindowLevelForKey(.screenSaverWindow)),
          audience.collectionBehavior.contains(.fullScreenAuxiliary),
          overlay.auxiliaryWindowCount == 1,
          let audienceView = audience.contentView as? CountdownAudienceView,
          audienceView.timeLabel.stringValue == "05:00" else {
        throw MessageError("Audience/auxiliary countdown windows were not created correctly")
    }
    audienceView.layoutSubtreeIfNeeded()
    guard audienceView.timeLabel.frame.width > 0,
          audienceView.bounds.contains(audienceView.timeLabel.frame),
          audienceView.bounds.contains(audienceView.titleLabel.frame) else {
        throw MessageError("Audience countdown text layout is invalid")
    }
    if let bitmap = audienceView.bitmapImageRepForCachingDisplay(in: audienceView.bounds) {
        audienceView.cacheDisplay(in: audienceView.bounds, to: bitmap)
        guard let corner = bitmap.colorAt(x: 4, y: 4),
              corner.alphaComponent > 0.1,
              corner.alphaComponent < 0.99 else {
            throw MessageError("Audience countdown background is not semi-transparent")
        }
    } else {
        throw MessageError("Cannot render audience countdown background")
    }

    overlay.render(.running(seconds: 65))
    guard audienceView.timeLabel.stringValue == "01:05",
          !(audienceView.timeLabel.textColor == .systemRed),
          overlay.panel.frame.width <= 400,
          overlay.panel.frame.height <= 180 else {
        throw MessageError("Audience countdown did not update with the running clock")
    }
    overlay.render(.running(seconds: 5))
    guard audienceView.timeLabel.stringValue == "00:05",
          audienceView.timeLabel.textColor == .systemRed else {
        throw MessageError("Audience countdown did not turn red at five seconds")
    }
    overlay.render(.up)
    guard audienceView.timeLabel.stringValue == "时间到" else {
        throw MessageError("Audience countdown did not show time up")
    }
    overlay.hide()
    guard !audience.isVisible else {
        throw MessageError("Audience countdown stayed visible after hide")
    }

    let actualSpecs = NSScreen.screens.enumerated().map { index, screen in
        CountdownScreenSpec(
            id: screenDisplayID(screen),
            name: screen.localizedName,
            frame: screen.frame,
            isPrimary: index == 0
        )
    }
    if actualSpecs.count > 1 {
        let actual = CountdownOverlay(rememberFrame: false)
        defer { actual.retire() }
        actual.open(minutes: 1)
        actual.applyScreenLayout(actualSpecs)
        guard let actualAudience = actual.audienceWindow,
              actualAudience.frame == actualSpecs[1].frame,
              actual.auxiliaryWindowCount == max(0, actualSpecs.count - 2) else {
            throw MessageError("Actual multi-display countdown windows do not match screen roles")
        }
        actual.hide()
    }
    print("PASS countdown screens: single/two/three-screen roles, fullscreen audience and compact presenter HUD")
}


func runRenderQATests(directory: URL) throws {
    guard Thread.isMainThread else {
        throw MessageError("Render QA must run on main")
    }
    _ = NSApplication.shared
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try qaRemoteWorker()
    try qaApplicationEdges()
    try qaCountdownCoordinator()
    try qaUpdateCoordinator()
    try qaTalkTimerCoordinator()
    try qaRemoteStatusPresenter()
    try qaMenuBar()
    try qaTabs()
    try qaCountdown(directory: directory)
    try qaCountdownScreens()
    NSGraphicsContext.current = nil
}
