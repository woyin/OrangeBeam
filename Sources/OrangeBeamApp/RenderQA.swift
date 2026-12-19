import AppKit
import CoreGraphics
import CoreImage
import Foundation
import OrangeBeamCore

private func qaBitmap() throws -> NSBitmapImageRep {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: 800,
        pixelsHigh: 450,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        throw MessageError("Cannot allocate QA bitmap")
    }
    return rep
}

private func beginQAContext(_ bitmap: NSBitmapImageRep) throws {
    guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
        throw MessageError("Cannot create graphics context")
    }
    NSGraphicsContext.current = context
}

private func qaImage(_ bitmap: NSBitmapImageRep) throws -> NSImage {
    guard let cgImage = bitmap.cgImage else {
        throw MessageError("Missing CGImage")
    }
    return NSImage(cgImage: cgImage, size: NSSize(width: 800.0, height: 450.0))
}

private func qaBytes(_ bitmap: NSBitmapImageRep) -> Data {
    guard let pointer = bitmap.bitmapData else { return Data() }
    return Data(bytes: pointer, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
}

private func writePNG(_ bitmap: NSBitmapImageRep, to url: URL) throws {
    guard let png = bitmap.representation(using: .png, properties: [:]) else {
        throw MessageError("PNG encoding failed")
    }
    try png.write(to: url)
}

private func drawSyntheticSource(bounds: NSRect) {
    NSColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1.0).setFill()
    bounds.fill(using: .copy)
    for row in 0..<5 {
        for column in 0..<9 {
            let x = 40.0 + CGFloat(column) * 80.0
            let y = 30.0 + CGFloat(row) * 80.0
            let color: NSColor
            if (row + column) % 2 == 0 {
                color = NSColor(srgbRed: 0.16, green: 0.41, blue: 0.80, alpha: 1.0)
            } else {
                color = NSColor(srgbRed: 0.95, green: 0.61, blue: 0.17, alpha: 1.0)
            }
            color.setFill()
            NSBezierPath(
                rect: NSRect(x: x, y: y, width: 45.0, height: 35.0)
            ).fill()
            NSColor(srgbRed: 0.12, green: 0.17, blue: 0.24, alpha: 1.0).setFill()
            NSBezierPath(
                rect: NSRect(x: x, y: y + 43.0, width: 55.0, height: 3.0)
            ).fill()
            NSBezierPath(
                rect: NSRect(x: x, y: y + 50.0, width: 35.0, height: 3.0)
            ).fill()
        }
    }
}

private func differingByteCount(_ a: Data, _ b: Data) -> Int? {
    guard a.count == b.count else { return nil }
    var differing = 0
    for (lhs, rhs) in zip(a, b) where lhs != rhs {
        differing += 1
    }
    return differing
}

private func qaMagnifyViewBitmap(
    bounds: NSRect,
    center: NSPoint,
    image: NSImage,
    imageRect: NSRect?
) throws -> NSBitmapImageRep {
    let view = OverlayView(frame: bounds)
    view.effect = .magnify
    view.center = center
    view.radius = 60.0
    view.shade = 0.6
    view.zoom = 2.0
    view.image = image
    view.imageRect = imageRect
    let layer = try qaBitmap()
    try beginQAContext(layer)
    view.draw(bounds)
    return layer
}

/// Offscreen magnifier: the pointer-local tile must render exactly the pixels
/// the whole-screen frame rendered, and a 4K frame must cost less to rasterize.
private func qaMagnifyTile(
    background: NSBitmapImageRep,
    bounds: NSRect
) throws {
    let ciContext = CIContext(options: nil)
    guard let plain = background.cgImage else {
        throw MessageError("Missing CGImage")
    }
    let ciSource = CIImage(cgImage: plain)
    guard let fullCG = ciContext.createCGImage(ciSource, from: bounds) else {
        throw MessageError("Full-frame rasterization failed")
    }
    let fullImage = NSImage(cgImage: fullCG, size: bounds.size)
    for pointer in [NSPoint(x: 400.0, y: 225.0), NSPoint(x: 90.0, y: 70.0)] {
        guard let tile = tileBounds(
            extent: bounds,
            center: pointer,
            radius: 60.0,
            zoom: 2.0,
            scale: 1.0
        ) else {
            throw MessageError("tileBounds returned no tile for the QA view")
        }
        guard let tileCG = ciContext.createCGImage(ciSource, from: tile.pixelRect) else {
            throw MessageError("Tile rasterization failed")
        }
        let tileImage = NSImage(cgImage: tileCG, size: tile.pointRect.size)
        let whole = try qaMagnifyViewBitmap(
            bounds: bounds,
            center: pointer,
            image: fullImage,
            imageRect: nil
        )
        let crop = try qaMagnifyViewBitmap(
            bounds: bounds,
            center: pointer,
            image: tileImage,
            imageRect: tile.pointRect
        )
        guard let differing = differingByteCount(qaBytes(whole), qaBytes(crop)) else {
            throw MessageError("magnify tile crop produced a different bitmap size")
        }
        if differing != 0 {
            throw MessageError(
                String(
                    format: "magnify tile crop at (%.0f, %.0f): %d bytes differ",
                    pointer.x,
                    pointer.y,
                    differing
                )
            )
        }
    }
    print("PASS magnify tile crop: identical (radius=60, zoom=2, centre and lower left)")
    let extent4k = NSRect(x: 0.0, y: 0.0, width: 3840.0, height: 2160.0)
    guard let tile4k = tileBounds(
        extent: extent4k,
        center: NSPoint(x: 960.0, y: 540.0),
        radius: 150.0,
        zoom: 2.0,
        scale: 2.0
    ) else {
        throw MessageError("4K tile bounds returned no tile")
    }
    let share = tile4k.pixelRect.size.width * tile4k.pixelRect.size.height
        / (extent4k.size.width * extent4k.size.height) * 100.0
    if share >= 10.0 {
        throw MessageError(
            String(format: "4K magnifier tile is unexpectedly large: %.1f%%", share)
        )
    }
    print(
        String(
            format: "PASS magnify 4K tile footprint: %.0fx%.0f of 3840x2160 (%.1f%% of full screen)",
            tile4k.pixelRect.size.width,
            tile4k.pixelRect.size.height,
            share
        )
    )
}

/// Compare actual controls to the bezel, including tabs selected after launch.
private func qaTabs() throws {
    let panel = ControlPanel(settings: Settings())
    let window = panel.window
    guard let content = window.contentView,
          let root = content.subviews.first as? NSStackView,
          let tabs = root.arrangedSubviews.compactMap({ $0 as? NSTabView }).first else {
        throw MessageError("Missing tabs")
    }
    let expectedTabs = ["演示特效", "遥控器", "计时", "通用"]
    guard tabs.tabViewItems.map(\.label) == expectedTabs else {
        throw MessageError("Expected four settings pages, got \(tabs.tabViewItems.map(\.label))")
    }

    func controls(in view: NSView) -> [NSControl] {
        if view.isHidden { return [] }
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

    let requiredLabels = [["当前特效", "背景遮罩"], ["速度挡位", "长按下一页"],
                          ["演讲计时", "课堂倒计时"], ["权限", "更新", "关于"]]
    for scenario in 0..<3 {
        let connected = scenario != 0
        let custom = scenario == 2 ? 150 : 10
        panel.apply(settings: Settings(pointerSpeedPreset: scenario == 0 ? .default : scenario == 1 ? .full100 : .custom(custom),
                                       pointerSpeedCustom: custom))
        panel.setStatus(color: connected ? .systemGreen : .systemOrange,
                        text: connected ? "已连接 Logitech Spotlight · Bluetooth Low Energy" : "等待遥控器")
        panel.setConnectButton(connected: connected)
        panel.setEffect(.box)
        panel.setMessage(connected ? String(repeating: "连接诊断：遥控器已就绪。", count: 18) : "")
        let readback = ["连接遥控器后生效", "硬件读回：12.00x (0c00) · 退出恢复 24.00x (1800)",
                        "硬件原值：24.00x (1800)"][scenario]
        panel.setPointerReadback(readback, actual: [nil, 0x0c00, 0x1800][scenario], original: connected ? 0x1800 : nil)
        panel.setElapsed(seconds: connected ? 359_999 : nil, running: connected)
        panel.setCountdown([Countdown.idle, .paused(seconds: 5999), .overtime(since: 0)][scenario], now: 36001)
        let permissions = [[false, false, false], [true, false, true], [true, true, true]][scenario]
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
            if index == 1 {
                let expectedReadback = ["连接遥控器后生效", "当前速度：50% · 断开后恢复 100%", "当前速度：100%（设备原值）"][scenario]
                guard let segment = pageControls.compactMap({ $0 as? NSSegmentedControl }).first,
                      segment.selectedSegment == [3, 3, 4][scenario],
                      labels.contains("\(custom)%"),
                      pageControls.contains(where: { ($0 as? NSTextField)?.stringValue == expectedReadback && $0.toolTip == readback }) else {
                    throw MessageError("Pointer speed preset, custom percentage or readback mismatch")
                }
            }
            if index == 3 {
                let visible = pageControls.compactMap { $0 as? NSButton }.filter { $0.title == "去设置" }.count
                guard visible == permissions.filter({ !$0 }).count else {
                    throw MessageError("Incorrect visible permission buttons")
                }
            }
            try inspect(pageControls, inside: tabs.contentRect.insetBy(dx: 6, dy: 6), in: tabs, context: item.label)
            let header = root.arrangedSubviews.filter { $0 !== tabs }.flatMap { controls(in: $0) }
            let connectTitle = connected ? "断开遥控器" : "连接遥控器"
            guard header.contains(where: { ($0 as? NSButton)?.title == connectTitle && $0.window === window }) else {
                throw MessageError("Connection control missing above \(item.label)")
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
    print("PASS four native settings pages: 12 AppKit renders, connection header, speed readback and permission states within bounds")
}

private func qaApplicationEdges() throws {
    let data = Data(#"[{"tag_name":"draft","html_url":"a","draft":true},{"tag_name":"missing"},{"tag_name":"v1","html_url":"b"}]"#.utf8)
    let releases = try UpdateChecker.parseReleases(data)
    let bounds = tileBounds(extent: CGRect(x: 10, y: 20, width: 1920, height: 1080), center: .zero, radius: 60, zoom: 2, scale: 2)
    guard releases.count == 1, releases.first?.tag == "v1",
          let bounds, bounds.pixelRect == CGRect(x: 10, y: 20, width: 316, height: 316),
          bounds.pointRect == CGRect(x: 0, y: 0, width: 158, height: 158),
          rectContains(outer: bounds.pointRect, inner: .zero),
          !rectContains(outer: bounds.pointRect, inner: bounds.pointRect.offsetBy(dx: 1, dy: 0)) else {
        throw MessageError("Unexpected release filtering or magnifier tile bounds")
    }
    print("PASS release filtering and magnifier edge/cache bounds")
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
    guard moved != setupFrame, runningFrame == moved else {
        throw MessageError("Countdown moved back when starting")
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

/// Deterministic offscreen checks of the same NSView drawing used by live
/// panels. Synthetic imagery only: no desktop capture or screen permission.
func runRenderFixtures(directory: URL) throws {
    guard Thread.isMainThread else {
        throw MessageError("Render QA must run on main")
    }
    _ = NSApplication.shared
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: true
    )
    let bounds = NSRect(x: 0.0, y: 0.0, width: 800.0, height: 450.0)

    let background = try qaBitmap()
    try beginQAContext(background)
    drawSyntheticSource(bounds: bounds)
    try writePNG(background, to: directory.appendingPathComponent("synthetic-source.png"))
    let source = try qaImage(background)

    let effects: [(String, Effect)] = [
        ("spotlight", .spotlight),
        ("laser", .laser),
        ("magnify", .magnify),
        ("box", .box),
    ]
    for (name, effect) in effects {
        let view = OverlayView(frame: bounds)
        view.effect = effect
        view.center = NSPoint(x: 400.0, y: 225.0)
        view.radius = 100.0
        view.shade = 0.6
        view.zoom = 2.0
        if effect == .magnify {
            view.image = source
        }
        if effect == .box {
            view.boxDraw = .rect(NSRect(x: 300.0, y: 150.0, width: 200.0, height: 150.0))
        }
        let layer = try qaBitmap()
        try beginQAContext(layer)
        view.draw(bounds)
        guard let corner = layer.colorAt(x: 10, y: 10),
              let center = layer.colorAt(x: 400, y: 225) else {
            throw MessageError("Missing corner pixel")
        }
        let cornerAlpha = corner.alphaComponent
        let centerAlpha = center.alphaComponent
        switch effect {
        case .spotlight:
            if abs(cornerAlpha - 0.6) > 0.02 || centerAlpha > 0.01 {
                throw MessageError("Spotlight transparency check failed")
            }
        case .laser:
            if cornerAlpha > 0.01 || centerAlpha < 0.99 {
                throw MessageError("Laser transparency check failed")
            }
        case .magnify:
            if centerAlpha < 0.99 {
                throw MessageError("Magnifier image check failed")
            }
        case .box:
            if abs(cornerAlpha - 0.6) > 0.02 || centerAlpha > 0.01 {
                throw MessageError("Box transparency check failed")
            }
        }
        let result = try qaBitmap()
        try beginQAContext(result)
        source.draw(in: bounds, from: .zero, operation: .copy, fraction: 1.0)
        try qaImage(layer).draw(
            in: bounds,
            from: .zero,
            operation: .sourceOver,
            fraction: 1.0
        )
        try writePNG(result, to: directory.appendingPathComponent("\(name).png"))
        print(
            String(
                format: "PASS %@: corner alpha=%.3f, center alpha=%.3f",
                name,
                cornerAlpha,
                centerAlpha
            )
        )
    }

    // Partial repaint: after a move, repainting only the computed dirty region
    // must leave exactly the pixels a full repaint would produce.
    let scenarios: [(String, Effect, (OverlayView) -> Void)] = [
        ("spotlight move", .spotlight, { $0.center = NSPoint(x: 530.0, y: 190.0) }),
        ("spotlight resize", .spotlight, { $0.radius = 160.0 }),
        ("laser move", .laser, { $0.center = NSPoint(x: 610.0, y: 300.0) }),
        ("magnifier move", .magnify, { $0.center = NSPoint(x: 450.0, y: 260.0) }),
        ("box drag", .box, {
            $0.boxDraw = .rect(NSRect(x: 260.0, y: 120.0, width: 330.0, height: 210.0))
        }),
    ]
    for (name, effect, change) in scenarios {
        let view = OverlayView(frame: bounds)
        view.effect = effect
        view.center = NSPoint(x: 400.0, y: 225.0)
        view.radius = 100.0
        view.shade = 0.6
        view.zoom = 2.0
        if effect == .magnify {
            view.image = source
        }
        if effect == .box {
            view.boxDraw = .rect(NSRect(x: 300.0, y: 150.0, width: 200.0, height: 150.0))
        }
        let partial = try qaBitmap()
        try beginQAContext(partial)
        view.draw(bounds)
        let before = view.look()
        change(view)
        guard case let .partial(dirty) = repaintRegion(
            before: before,
            after: view.look(),
            contentChanged: false
        ) else {
            throw MessageError("\(name): expected a partial repaint")
        }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: dirty).addClip()
        view.draw(dirty)
        NSGraphicsContext.restoreGraphicsState()

        let full = try qaBitmap()
        try beginQAContext(full)
        view.draw(bounds)
        guard let differing = differingByteCount(qaBytes(partial), qaBytes(full)) else {
            throw MessageError("\(name): partial repaint produced a different bitmap size")
        }
        if differing != 0 {
            throw MessageError("\(name): partial repaint differs in \(differing) bytes")
        }
        let area = dirty.size.width * dirty.size.height / (800.0 * 450.0) * 100.0
        print(
            String(
                format: "PASS partial repaint, %@: identical, repainted %.1f%% of the view",
                name,
                area
            )
        )
    }

    try qaMagnifyTile(background: background, bounds: bounds)
    try qaRemoteWorker()
    try qaApplicationEdges()
    try qaTabs()
    try qaCountdown(directory: directory)
    NSGraphicsContext.current = nil
}
