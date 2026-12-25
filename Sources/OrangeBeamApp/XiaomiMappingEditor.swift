import AppKit
import OrangeBeamCore
import UniformTypeIdentifiers

// MARK: - Shared helpers

private class XiaomiMappingFlippedView: NSView {
    override var isFlipped: Bool { true }
}

private final class XiaomiDetailBoxView: XiaomiMappingFlippedView {
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7)
        NSColor.labelColor.withAlphaComponent(0.05).setFill()
        path.fill()
        NSColor.separatorColor.withAlphaComponent(0.55).setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

private func mappingDrawText(
    _ text: String,
    in rect: NSRect,
    font: NSFont,
    color: NSColor,
    alignment: NSTextAlignment = .left,
    lineBreak: NSLineBreakMode = .byTruncatingTail
) {
    let style = NSMutableParagraphStyle()
    style.alignment = alignment
    style.lineBreakMode = lineBreak
    (text as NSString).draw(
        with: rect,
        options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
        attributes: [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: style,
        ]
    )
}

enum XiaomiMappingSelection {
    static func isValid(_ kind: RemoteActionKind, shortcut: RemoteKeyShortcut?, appBundleID: String?) -> Bool {
        switch kind {
        case .customShortcut:
            return shortcut != nil
        case .openApplication:
            return appBundleID != nil
        default:
            return true
        }
    }
}

private func mappingActionSummary(_ action: RemoteAction) -> String {
    switch action.kind {
    case .disabled:
        return "无"
    case .customShortcut:
        return action.shortcut?.displayName ?? "未录制"
    case .openApplication:
        return action.applicationName ?? "选择应用"
    case .mouseMoveUp, .mouseMoveDown, .mouseMoveLeft, .mouseMoveRight:
        return "\(action.kind.displayName) \(action.resolvedMouseMoveDistance)"
    default:
        return action.kind.displayName
    }
}

private func mappingHoldShortLabel(_ mode: ButtonHoldMode) -> String {
    switch mode {
    case .once: return "不重复"
    case .repeatSingle: return "连发单击"
    case .repeatLong: return "长按后连发"
    case .singleHold: return "按住单击"
    case .longHold: return "长按后保持"
    }
}

private func mappingHoldExplanation(_ mode: ButtonHoldMode) -> String {
    switch mode {
    case .once: return "按住时只触发一次动作。"
    case .repeatSingle: return "未设置长按动作时，按住后按固定间隔重复触发单击动作。"
    case .repeatLong: return "长按动作触发后，继续按住会重复触发长按动作。"
    case .singleHold: return "按住期间保持单击动作，适合方向键或按住类快捷键。"
    case .longHold: return "长按动作触发后保持按住，松开时结束。"
    }
}

private func mappingButtonBadge(_ button: XiaomiButton) -> String {
    switch button {
    case .power: return "电"
    case .up: return "↑"
    case .left: return "←"
    case .ok: return "OK"
    case .right: return "→"
    case .down: return "↓"
    case .back: return "返"
    case .volumeUp: return "＋"
    case .home: return "主"
    case .volumeDown: return "－"
    case .menu: return "菜"
    case .tv: return "TV"
    }
}

// MARK: - Layout

private enum XiaomiMappingLayout {
    static let cardHeight: CGFloat = 78
    static let cardWidth: CGFloat = 300
    static let remoteSize = NSSize(width: 251, height: 510)
    static let leftButtons: [XiaomiButton] = [.power, .up, .left, .back, .home, .menu]
    static let rightButtons: [XiaomiButton] = [.right, .ok, .down, .volumeUp, .volumeDown, .tv]
    // 真机图上的按键位置（相对图片框的归一化坐标）。
    static let remoteAnchors: [XiaomiButton: NSPoint] = [
        .power: NSPoint(x: 0.386, y: 0.099),
        .up: NSPoint(x: 0.502, y: 0.179),
        .left: NSPoint(x: 0.362, y: 0.246),
        .ok: NSPoint(x: 0.502, y: 0.246),
        .right: NSPoint(x: 0.638, y: 0.246),
        .down: NSPoint(x: 0.502, y: 0.317),
        .back: NSPoint(x: 0.406, y: 0.389),
        .home: NSPoint(x: 0.406, y: 0.479),
        .menu: NSPoint(x: 0.406, y: 0.569),
        .volumeUp: NSPoint(x: 0.604, y: 0.390),
        .volumeDown: NSPoint(x: 0.604, y: 0.480),
        .tv: NSPoint(x: 0.604, y: 0.569),
    ]
    static let voiceAnchor = NSPoint(x: 0.630, y: 0.099)
}

// MARK: - Card views

private final class XiaomiMappingCardView: NSView {
    let button: XiaomiButton
    var binding: ButtonBinding {
        didSet { needsDisplay = true }
    }
    var selected: Bool = false {
        didSet { needsDisplay = true }
    }
    var onEdit: ((XiaomiButton, RemoteButtonTrigger) -> Void)?
    var onEditHold: ((XiaomiButton) -> Void)?
    var onSelect: ((XiaomiButton) -> Void)?

    init(button: XiaomiButton, binding: ButtonBinding) {
        self.button = button
        self.binding = binding
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = true
        setAccessibilityRole(.group)
        setAccessibilityLabel(button.displayName)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    private var actionRowRect: NSRect {
        NSRect(x: 8, y: 34, width: bounds.width - 16, height: 38)
    }

    private func actionCellRect(at index: Int) -> NSRect {
        let row = actionRowRect
        let gap: CGFloat = 4
        let width = (row.width - gap * 2) / 3
        return NSRect(x: row.minX + CGFloat(index) * (width + gap), y: row.minY, width: width, height: row.height)
    }

    private var holdChipRect: NSRect {
        let text = "按住 · \(mappingHoldShortLabel(binding.holdMode))"
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .semibold)]
        let textWidth = ceil((text as NSString).size(withAttributes: attrs).width)
        let width = min(max(textWidth + 14, 58), 132)
        return NSRect(x: bounds.width - width - 8, y: 7, width: width, height: 22)
    }

    override func draw(_ dirtyRect: NSRect) {
        let cardPath = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        let fill = selected
            ? NSColor.controlAccentColor.withAlphaComponent(0.12)
            : NSColor.controlBackgroundColor.withAlphaComponent(0.92)
        fill.setFill()
        cardPath.fill()
        let stroke = selected
            ? NSColor.controlAccentColor.withAlphaComponent(0.70)
            : NSColor.separatorColor.withAlphaComponent(0.65)
        stroke.setStroke()
        cardPath.lineWidth = selected ? 1.5 : 1.0
        cardPath.stroke()

        // Badge
        let badgeRect = NSRect(x: 9, y: 8, width: 22, height: 20)
        let badgePath = NSBezierPath(roundedRect: badgeRect, xRadius: 5, yRadius: 5)
        NSColor.labelColor.withAlphaComponent(0.08).setFill()
        badgePath.fill()
        mappingDrawText(
            mappingButtonBadge(button),
            in: badgeRect.insetBy(dx: 1, dy: 2),
            font: NSFont.systemFont(ofSize: button == .ok || button == .tv ? 9 : 11, weight: .bold),
            color: selected ? .controlAccentColor : .labelColor,
            alignment: .center
        )

        // Title
        let chip = holdChipRect
        let titleRect = NSRect(x: 37, y: 9, width: max(40, chip.minX - 43), height: 18)
        mappingDrawText(
            button.displayName,
            in: titleRect,
            font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            color: .labelColor
        )

        // Hold chip
        let chipPath = NSBezierPath(roundedRect: chip, xRadius: 6, yRadius: 6)
        (binding.holdMode == .once
            ? NSColor.labelColor.withAlphaComponent(0.07)
            : NSColor.controlAccentColor.withAlphaComponent(0.15)).setFill()
        chipPath.fill()
        let holdText = "按住 · \(mappingHoldShortLabel(binding.holdMode))"
        mappingDrawText(
            holdText,
            in: NSRect(x: chip.minX + 5, y: chip.minY + 3, width: chip.width - 10, height: 16),
            font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            color: binding.holdMode == .once ? .secondaryLabelColor : .controlAccentColor,
            alignment: .center
        )

        // Action cells
        for (index, trigger) in RemoteButtonTrigger.allCases.enumerated() {
            let cell = actionCellRect(at: index)
            let action = binding.action(for: trigger)
            let cellPath = NSBezierPath(roundedRect: cell, xRadius: 6, yRadius: 6)
            NSColor.labelColor.withAlphaComponent(0.06).setFill()
            cellPath.fill()
            let configured = !action.isDisabled
            mappingDrawText(
                trigger.displayName,
                in: NSRect(x: cell.minX + 5, y: cell.minY + 3, width: cell.width - 10, height: 12),
                font: NSFont.systemFont(ofSize: 10, weight: .medium),
                color: .secondaryLabelColor,
                alignment: .center
            )
            mappingDrawText(
                mappingActionSummary(action),
                in: NSRect(x: cell.minX + 5, y: cell.minY + 15, width: cell.width - 10, height: 18),
                font: NSFont.systemFont(ofSize: 11.5, weight: trigger == .singleClick ? .semibold : .regular),
                color: configured ? .controlAccentColor : .secondaryLabelColor,
                alignment: .center
            )
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if holdChipRect.contains(point) {
            onEditHold?(button)
            return
        }
        for (index, trigger) in RemoteButtonTrigger.allCases.enumerated() {
            if actionCellRect(at: index).contains(point) {
                onEdit?(button, trigger)
                return
            }
        }
        onSelect?(button)
    }
}

private final class XiaomiVoiceCardView: NSView {
    var onOpenVoiceSettings: (() -> Void)?
    var voiceKeyText: String = "Fn/地球键"

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        NSColor.controlBackgroundColor.withAlphaComponent(0.92).setFill()
        path.fill()
        NSColor.separatorColor.withAlphaComponent(0.65).setStroke()
        path.lineWidth = 1
        path.stroke()

        let badgeRect = NSRect(x: 9, y: 8, width: 22, height: 20)
        let badgePath = NSBezierPath(roundedRect: badgeRect, xRadius: 5, yRadius: 5)
        NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
        badgePath.fill()
        mappingDrawText(
            "语",
            in: badgeRect.insetBy(dx: 1, dy: 2),
            font: NSFont.systemFont(ofSize: 11, weight: .bold),
            color: .controlAccentColor,
            alignment: .center
        )
        mappingDrawText(
            "语音键",
            in: NSRect(x: 37, y: 9, width: 120, height: 18),
            font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            color: .labelColor
        )
        mappingDrawText(
            "可设置",
            in: NSRect(x: bounds.width - 56, y: 10, width: 48, height: 16),
            font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            color: .controlAccentColor,
            alignment: .right
        )
        mappingDrawText(
            "\(voiceKeyText) · 在「小米遥控器」页的语音输入中修改",
            in: NSRect(x: 10, y: 36, width: bounds.width - 20, height: 30),
            font: NSFont.systemFont(ofSize: 11.5),
            color: .secondaryLabelColor,
            lineBreak: .byWordWrapping
        )
    }

    override func mouseDown(with event: NSEvent) {
        onOpenVoiceSettings?()
    }
}

// MARK: - Canvas

private enum XiaomiRemotePhotoStore {
    private static let cache = NSCache<NSString, NSImage>()

    static func image(for model: String?) -> NSImage? {
        let upper = model?.uppercased() ?? ""
        let name: String
        if upper.contains("RC003") {
            name = "RC003-remote-photo"
        } else {
            // 默认显示 RC001（小米蓝牙遥控器 2）；BLE 识别到 RC003 时切换为 2 Pro 真机图。
            name = "RC001-remote-photo"
        }
        if let cached = cache.object(forKey: name as NSString) { return cached }
        guard let url = Bundle.module.url(forResource: name, withExtension: "png"),
              let image = NSImage(contentsOf: url) else { return nil }
        cache.setObject(image, forKey: name as NSString)
        return image
    }
}

private final class XiaomiMappingCanvasView: NSView {
    var onEdit: ((XiaomiButton, RemoteButtonTrigger) -> Void)?
    var onEditHold: ((XiaomiButton) -> Void)?
    var onSelect: ((XiaomiButton) -> Void)?
    var onOpenVoiceSettings: (() -> Void)?

    private var profile: XiaomiRemoteProfile
    private var model: String?
    private var selectedButton: XiaomiButton = .up
    private var cards: [XiaomiButton: XiaomiMappingCardView] = [:]
    private let voiceCard = XiaomiVoiceCardView()
    private var remoteRect: NSRect = .zero

    init(profile: XiaomiRemoteProfile, model: String? = nil, voiceKeyText: String = "Fn/地球键") {
        self.profile = profile
        self.model = model
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = true
        setAccessibilityRole(.group)
        setAccessibilityLabel("小米遥控器按键映射画布")
        voiceCard.voiceKeyText = voiceKeyText
        for button in XiaomiButton.allCases {
            let card = XiaomiMappingCardView(button: button, binding: profile.binding(for: button))
            card.onEdit = { [weak self] button, trigger in self?.onEdit?(button, trigger) }
            card.onEditHold = { [weak self] button in self?.onEditHold?(button) }
            card.onSelect = { [weak self] button in self?.select(button, notify: true) }
            cards[button] = card
            addSubview(card)
        }
        voiceCard.onOpenVoiceSettings = { [weak self] in self?.onOpenVoiceSettings?() }
        addSubview(voiceCard)
        select(.up, notify: false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    func update(profile: XiaomiRemoteProfile) {
        self.profile = profile
        for button in XiaomiButton.allCases {
            cards[button]?.binding = profile.binding(for: button)
        }
    }

    func updateModel(_ model: String?) {
        self.model = model
        needsDisplay = true
    }

    func updateVoiceKeyText(_ text: String) {
        voiceCard.voiceKeyText = text
        voiceCard.needsDisplay = true
    }

    private func select(_ button: XiaomiButton, notify: Bool) {
        selectedButton = button
        for (key, card) in cards {
            card.selected = key == button
        }
        needsDisplay = true
        if notify {
            onSelect?(button)
        }
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let height = bounds.height
        guard width > 0, height > 0 else { return }
        let cardWidth = XiaomiMappingLayout.cardWidth
        let cardHeight = XiaomiMappingLayout.cardHeight
        let margin: CGFloat = 12

        let rightSlots: [XiaomiButton?] = [nil] + XiaomiMappingLayout.rightButtons
        let rightGap = max(4, (height - margin * 2 - CGFloat(rightSlots.count) * cardHeight) / CGFloat(max(1, rightSlots.count - 1)))
        for (index, button) in rightSlots.enumerated() {
            let y = margin + CGFloat(index) * (cardHeight + rightGap)
            let frame = NSRect(x: width - cardWidth, y: y, width: cardWidth, height: cardHeight)
            if let button {
                cards[button]?.frame = frame
            } else {
                voiceCard.frame = frame
            }
        }

        let leftButtons = XiaomiMappingLayout.leftButtons
        let leftGap = max(4, (height - margin * 2 - CGFloat(leftButtons.count) * cardHeight) / CGFloat(max(1, leftButtons.count - 1)))
        for (index, button) in leftButtons.enumerated() {
            let y = margin + CGFloat(index) * (cardHeight + leftGap)
            cards[button]?.frame = NSRect(x: 0, y: y, width: cardWidth, height: cardHeight)
        }

        let remoteSize = XiaomiMappingLayout.remoteSize
        remoteRect = NSRect(
            x: (width - remoteSize.width) / 2,
            y: (height - remoteSize.height) / 2,
            width: remoteSize.width,
            height: remoteSize.height
        )
    }

    private func remotePoint(for anchor: NSPoint) -> NSPoint {
        NSPoint(x: remoteRect.minX + remoteRect.width * anchor.x, y: remoteRect.minY + remoteRect.height * anchor.y)
    }

    private func remoteButtonRect(for button: XiaomiButton) -> NSRect {
        let anchor = XiaomiMappingLayout.remoteAnchors[button] ?? NSPoint(x: 0.5, y: 0.5)
        let point = remotePoint(for: anchor)
        let size: NSSize
        switch button {
        case .power: size = NSSize(width: 26, height: 26)
        case .ok: size = NSSize(width: 34, height: 34)
        case .up, .left, .right, .down: size = NSSize(width: 30, height: 24)
        default: size = NSSize(width: 30, height: 22)
        }
        return NSRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height)
    }

    private var voiceRemoteRect: NSRect {
        let point = remotePoint(for: XiaomiMappingLayout.voiceAnchor)
        return NSRect(x: point.x - 13, y: point.y - 13, width: 26, height: 26)
    }

    private func cardCenterY(for button: XiaomiButton) -> CGFloat {
        if let card = cards[button], card.frame.height > 0 { return card.frame.midY }
        return bounds.height / 2
    }

    private func drawConnection(from start: NSPoint, to end: NSPoint, sideLeft: Bool, selected: Bool) {
        let direction: CGFloat = sideLeft ? 1 : -1
        let arrowTip = NSPoint(x: end.x + direction * 2, y: end.y)
        let control1 = NSPoint(x: start.x + (sideLeft ? -54 : 54), y: start.y)
        let control2 = NSPoint(x: arrowTip.x - direction * 40, y: arrowTip.y)
        let path = NSBezierPath()
        path.move(to: start)
        path.curve(to: arrowTip, controlPoint1: control1, controlPoint2: control2)
        let color = selected ? NSColor.controlAccentColor : NSColor.secondaryLabelColor.withAlphaComponent(0.38)
        color.setStroke()
        path.lineWidth = selected ? 1.8 : 1.1
        path.lineCapStyle = .round
        path.stroke()

        let arrow = NSBezierPath()
        arrow.move(to: arrowTip)
        arrow.line(to: NSPoint(x: arrowTip.x - direction * 7, y: arrowTip.y - 4))
        arrow.line(to: NSPoint(x: arrowTip.x - direction * 7, y: arrowTip.y + 4))
        arrow.close()
        color.setFill()
        arrow.fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()

        // Remote photo
        let photoClip = NSBezierPath(roundedRect: remoteRect, xRadius: 14, yRadius: 14)
        NSColor.white.setFill()
        photoClip.fill()
        if let photo = XiaomiRemotePhotoStore.image(for: model) {
            NSGraphicsContext.current?.saveGraphicsState()
            photoClip.addClip()
            let imageSize = photo.size
            let scale = max(remoteRect.width / imageSize.width, remoteRect.height / imageSize.height)
            let drawSize = NSSize(width: imageSize.width * scale, height: imageSize.height * scale)
            let drawRect = NSRect(
                x: remoteRect.midX - drawSize.width / 2,
                y: remoteRect.midY - drawSize.height / 2,
                width: drawSize.width,
                height: drawSize.height
            )
            photo.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil)
            NSGraphicsContext.current?.restoreGraphicsState()
        } else {
            mappingDrawText(
                "小米遥控器图片不可用",
                in: remoteRect.insetBy(dx: 12, dy: 24),
                font: NSFont.systemFont(ofSize: 12, weight: .medium),
                color: .secondaryLabelColor,
                alignment: .center,
                lineBreak: .byWordWrapping
            )
        }
        NSColor.separatorColor.withAlphaComponent(0.65).setStroke()
        photoClip.lineWidth = 1
        photoClip.stroke()

        // Connection lines
        let leftEdgeX: CGFloat = XiaomiMappingLayout.cardWidth
        let rightEdgeX: CGFloat = bounds.width - XiaomiMappingLayout.cardWidth
        for button in XiaomiMappingLayout.leftButtons {
            let start = remotePoint(for: XiaomiMappingLayout.remoteAnchors[button] ?? NSPoint(x: 0.5, y: 0.5))
            let end = NSPoint(x: leftEdgeX, y: cardCenterY(for: button))
            drawConnection(from: start, to: end, sideLeft: true, selected: button == selectedButton)
        }
        for button in XiaomiMappingLayout.rightButtons {
            let start = remotePoint(for: XiaomiMappingLayout.remoteAnchors[button] ?? NSPoint(x: 0.5, y: 0.5))
            let end = NSPoint(x: rightEdgeX, y: cardCenterY(for: button))
            drawConnection(from: start, to: end, sideLeft: false, selected: button == selectedButton)
        }
        drawConnection(
            from: remotePoint(for: XiaomiMappingLayout.voiceAnchor),
            to: NSPoint(x: rightEdgeX, y: voiceCard.frame.midY),
            sideLeft: false,
            selected: false
        )

        // Selected anchor marker
        if let anchor = XiaomiMappingLayout.remoteAnchors[selectedButton] {
            let point = remotePoint(for: anchor)
            let dot = NSBezierPath(ovalIn: NSRect(x: point.x - 4.5, y: point.y - 4.5, width: 9, height: 9))
            NSColor.controlAccentColor.setFill()
            dot.fill()
            NSColor.white.withAlphaComponent(0.92).setStroke()
            dot.lineWidth = 1.5
            dot.stroke()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if voiceRemoteRect.contains(point) {
            onOpenVoiceSettings?()
            return
        }
        for button in XiaomiButton.allCases where remoteButtonRect(for: button).contains(point) {
            select(button, notify: true)
            return
        }
    }
}

// MARK: - Editor window

final class XiaomiMappingEditorWindowController: NSWindowController, NSWindowDelegate {
    var onProfileChanged: ((XiaomiRemoteProfile) -> Void)?
    var onOpenVoiceSettings: (() -> Void)?

    private var profile: XiaomiRemoteProfile
    private let canvas: XiaomiMappingCanvasView
    private let footerLabel = NSTextField(labelWithString: "")
    private let timingLabel = NSTextField(labelWithString: "")
    private var actionSheet: XiaomiActionEditorSheetController?
    private var holdSheet: XiaomiHoldEditorSheetController?

    init(profile: XiaomiRemoteProfile, model: String? = nil, voiceKeyText: String = "Fn/地球键") {
        self.profile = profile
        self.canvas = XiaomiMappingCanvasView(profile: profile, model: model, voiceKeyText: voiceKeyText)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 740),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "小米遥控器按键映射"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildContent(in: window)
        window.center()
        apply(profile: profile)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var isOpen: Bool {
        window?.isVisible ?? false
    }

    func setModel(_ model: String?) {
        canvas.updateModel(model)
    }

    func setVoiceKeyText(_ text: String) {
        canvas.updateVoiceKeyText(text)
    }

    private func buildContent(in window: NSWindow) {
        let root = XiaomiMappingFlippedView(frame: NSRect(x: 0, y: 0, width: 960, height: 740))
        root.autoresizingMask = [.width, .height]
        window.contentView = root

        let title = NSTextField(labelWithString: "按键映射")
        title.font = NSFont.boldSystemFont(ofSize: 16)
        title.frame = NSRect(x: 18, y: 10, width: 200, height: 22)
        root.addSubview(title)

        let subtitle = NSTextField(labelWithString: "点击小米遥控器按键定位；点击卡片上的单击/双击/长按修改动作；点击「按住」设置按住行为。")
        subtitle.font = NSFont.systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        subtitle.frame = NSRect(x: 18, y: 32, width: 600, height: 18)
        root.addSubview(subtitle)

        let resetButton = NSButton(title: "恢复默认", target: self, action: #selector(resetDefaults(_:)))
        resetButton.bezelStyle = .rounded
        resetButton.frame = NSRect(x: 764, y: 12, width: 84, height: 30)
        root.addSubview(resetButton)

        let doneButton = NSButton(title: "完成", target: self, action: #selector(done(_:)))
        doneButton.bezelStyle = .rounded
        doneButton.keyEquivalent = "\r"
        doneButton.frame = NSRect(x: 856, y: 12, width: 84, height: 30)
        root.addSubview(doneButton)

        canvas.frame = NSRect(x: 10, y: 54, width: 940, height: 640)
        canvas.autoresizingMask = []
        canvas.onEdit = { [weak self] button, trigger in self?.presentActionEditor(button: button, trigger: trigger) }
        canvas.onEditHold = { [weak self] button in self?.presentHoldEditor(button: button) }
        canvas.onOpenVoiceSettings = { [weak self] in self?.onOpenVoiceSettings?() }
        canvas.onSelect = { [weak self] button in
            self?.footerLabel.stringValue = "已选择：\(button.displayName) — 点击右侧动作格子编辑单击/双击/长按"
        }
        root.addSubview(canvas)

        footerLabel.font = NSFont.systemFont(ofSize: 11)
        footerLabel.textColor = .secondaryLabelColor
        footerLabel.frame = NSRect(x: 18, y: 704, width: 520, height: 16)
        footerLabel.stringValue = "点击动作格子修改 · 点击「按住」设置按住行为"
        root.addSubview(footerLabel)

        timingLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        timingLabel.textColor = .secondaryLabelColor
        timingLabel.alignment = .right
        timingLabel.frame = NSRect(x: 560, y: 704, width: 382, height: 16)
        root.addSubview(timingLabel)
    }

    func apply(profile: XiaomiRemoteProfile) {
        self.profile = profile
        canvas.update(profile: profile)
        timingLabel.stringValue = "双击间隔 \(profile.doubleClickMilliseconds) ms · 长按阈值 \(profile.longPressMilliseconds) ms"
    }

    private func commit(_ action: RemoteAction, for button: XiaomiButton, trigger: RemoteButtonTrigger) {
        var binding = profile.binding(for: button)
        let previousHoldMode = binding.holdMode
        binding.setAction(action, for: trigger)
        profile.setBinding(binding, for: button)
        canvas.update(profile: profile)
        onProfileChanged?(profile)
        var message = "\(button.displayName) · \(trigger.displayName)：\(mappingActionSummary(action))"
        if previousHoldMode == .repeatSingle && binding.holdMode == .once {
            message += "（已设置长按，按住模式自动改为不重复）"
        }
        footerLabel.stringValue = message
    }

    private func commit(_ mode: ButtonHoldMode, for button: XiaomiButton) {
        var binding = profile.binding(for: button)
        binding.setHoldMode(mode)
        profile.setBinding(binding, for: button)
        canvas.update(profile: profile)
        onProfileChanged?(profile)
        footerLabel.stringValue = "\(button.displayName) · 按住：\(binding.holdMode.displayName)"
    }

    private func presentActionEditor(button: XiaomiButton, trigger: RemoteButtonTrigger) {
        guard actionSheet == nil, let window else { return }
        let current = profile.binding(for: button).action(for: trigger)
        let sheet = XiaomiActionEditorSheetController(button: button, trigger: trigger, action: current)
        actionSheet = sheet
        sheet.onSave = { [weak self] action in
            self?.commit(action, for: button, trigger: trigger)
            self?.dismissActionSheet()
        }
        sheet.onCancel = { [weak self] in
            self?.dismissActionSheet()
        }
        window.beginSheet(sheet.window, completionHandler: nil)
    }

    private func dismissActionSheet() {
        guard let sheet = actionSheet else { return }
        sheet.stopRecording()
        window?.endSheet(sheet.window)
        sheet.window.orderOut(nil)
        actionSheet = nil
    }

    private func presentHoldEditor(button: XiaomiButton) {
        guard holdSheet == nil, let window else { return }
        let binding = profile.binding(for: button)
        let sheet = XiaomiHoldEditorSheetController(
            button: button,
            mode: binding.holdMode,
            longPressConfigured: binding.recognizesLong
        )
        holdSheet = sheet
        sheet.onSave = { [weak self] mode in
            self?.commit(mode, for: button)
            self?.dismissHoldSheet()
        }
        sheet.onCancel = { [weak self] in
            self?.dismissHoldSheet()
        }
        window.beginSheet(sheet.window, completionHandler: nil)
    }

    private func dismissHoldSheet() {
        guard let sheet = holdSheet else { return }
        window?.endSheet(sheet.window)
        sheet.window.orderOut(nil)
        holdSheet = nil
    }

    @objc private func resetDefaults(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "恢复默认按键映射？"
        alert.informativeText = "所有按键的单击、双击、长按和按住设置都会恢复为默认值。"
        alert.addButton(withTitle: "恢复默认")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        profile = .defaultProfile
        canvas.update(profile: profile)
        onProfileChanged?(profile)
        footerLabel.stringValue = "已恢复默认按键映射"
    }

    @objc private func done(_ sender: Any?) {
        window?.performClose(sender)
    }

    func windowWillClose(_ notification: Notification) {
        dismissActionSheet()
        dismissHoldSheet()
    }
}

// MARK: - Action editor sheet

final class XiaomiActionEditorSheetController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let window: NSWindow
    var onSave: ((RemoteAction) -> Void)?
    var onCancel: (() -> Void)?

    private let button: XiaomiButton
    private let trigger: RemoteButtonTrigger

    private let categoryTable = NSTableView()
    private let actionTable = NSTableView()
    private let detailContainer = XiaomiDetailBoxView()
    private let saveButton = NSButton(title: "保存", target: nil, action: nil)

    private let categories = RemoteActionCategory.allCases
    private var actions: [RemoteActionKind] = []
    private var selectedCategory: RemoteActionCategory
    private var selectedActionKind: RemoteActionKind
    private var shortcut: RemoteKeyShortcut?
    private var appBundleID: String?
    private var appName: String?
    private var mouseDistance: Int
    private var keyMonitor: Any?
    private var isRecording = false
    private var isUpdatingTables = false

    init(button: XiaomiButton, trigger: RemoteButtonTrigger, action: RemoteAction) {
        self.button = button
        self.trigger = trigger
        self.selectedCategory = action.kind.category
        self.selectedActionKind = action.kind
        self.shortcut = action.shortcut
        self.appBundleID = action.applicationBundleID
        self.appName = action.applicationName
        self.mouseDistance = action.resolvedMouseMoveDistance
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = "编辑动作"
        window.isReleasedWhenClosed = false
        self.window = window
        super.init()
        buildContent()
        reloadCategories(selecting: action.kind)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func buildContent() {
        let root = XiaomiMappingFlippedView(frame: NSRect(x: 0, y: 0, width: 560, height: 480))
        window.contentView = root

        let title = NSTextField(labelWithString: "\(button.displayName) · \(trigger.displayName)")
        title.font = NSFont.boldSystemFont(ofSize: 15)
        title.frame = NSRect(x: 20, y: 14, width: 520, height: 22)
        root.addSubview(title)

        let subtitle = NSTextField(labelWithString: "选择要执行的动作")
        subtitle.font = NSFont.systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        subtitle.frame = NSRect(x: 20, y: 38, width: 520, height: 16)
        root.addSubview(subtitle)

        let categoryScroll = makeTableScroll(table: categoryTable, columnWidth: 110)
        categoryScroll.frame = NSRect(x: 20, y: 66, width: 118, height: 300)
        root.addSubview(categoryScroll)

        let actionScroll = makeTableScroll(table: actionTable, columnWidth: 376)
        actionScroll.frame = NSRect(x: 150, y: 66, width: 390, height: 300)
        root.addSubview(actionScroll)

        detailContainer.frame = NSRect(x: 20, y: 374, width: 520, height: 58)
        root.addSubview(detailContainer)

        let cancelButton = NSButton(title: "取消", target: self, action: #selector(cancel(_:)))
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.frame = NSRect(x: 384, y: 440, width: 74, height: 30)
        root.addSubview(cancelButton)

        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = "\r"
        saveButton.target = self
        saveButton.action = #selector(save(_:))
        saveButton.frame = NSRect(x: 466, y: 440, width: 74, height: 30)
        root.addSubview(saveButton)
    }

    private func makeTableScroll(table: NSTableView, columnWidth: CGFloat) -> NSScrollView {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("column"))
        column.width = columnWidth
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 26
        table.intercellSpacing = NSSize(width: 0, height: 1)
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = false
        table.selectionHighlightStyle = .regular
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.autoresizingMask = [.width]
        table.delegate = self
        table.dataSource = self
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.documentView = table
        return scroll
    }

    private func reloadCategories(selecting kind: RemoteActionKind) {
        isUpdatingTables = true
        selectedCategory = kind.category
        if let index = categories.firstIndex(of: selectedCategory) {
            categoryTable.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        }
        categoryTable.reloadData()
        reloadActions(selecting: kind)
        isUpdatingTables = false
        updateDetail()
    }

    private func reloadActions(selecting kind: RemoteActionKind?) {
        actions = RemoteActionKind.allCases.filter { $0.category == selectedCategory }
        actionTable.reloadData()
        if let kind, let index = actions.firstIndex(of: kind) {
            selectedActionKind = kind
            actionTable.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            actionTable.scrollRowToVisible(index)
        } else if let first = actions.first {
            selectedActionKind = first
            actionTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            actionTable.scrollRowToVisible(0)
        }
    }

    private func updateDetail() {
        detailContainer.subviews.forEach { $0.removeFromSuperview() }
        saveButton.isEnabled = isCurrentSelectionValid

        switch selectedActionKind {
        case .disabled:
            let label = NSTextField(labelWithString: "不执行任何操作。")
            label.textColor = .secondaryLabelColor
            label.frame = NSRect(x: 0, y: 6, width: 520, height: 18)
            detailContainer.addSubview(label)

        case .customShortcut:
            let label = NSTextField(labelWithString: isRecording ? "请按下快捷键…（Esc 取消录制）" : "按下要发送的快捷键")
            label.textColor = .secondaryLabelColor
            label.frame = NSRect(x: 0, y: 2, width: 300, height: 18)
            detailContainer.addSubview(label)
            let recordTitle = isRecording ? "等待按键…" : (shortcut?.displayName ?? "点击录制快捷键")
            let recordButton = NSButton(title: recordTitle, target: self, action: #selector(toggleRecording(_:)))
            recordButton.bezelStyle = .rounded
            recordButton.frame = NSRect(x: 0, y: 22, width: 220, height: 28)
            detailContainer.addSubview(recordButton)

        case .openApplication:
            let label = NSTextField(labelWithString: appName.map { "已选择：\($0)" } ?? "选择要打开的应用")
            label.textColor = .secondaryLabelColor
            label.frame = NSRect(x: 0, y: 2, width: 520, height: 18)
            detailContainer.addSubview(label)
            let chooseButton = NSButton(title: "选择应用…", target: self, action: #selector(chooseApplication(_:)))
            chooseButton.bezelStyle = .rounded
            chooseButton.frame = NSRect(x: 0, y: 22, width: 120, height: 28)
            detailContainer.addSubview(chooseButton)

        case .mouseMoveUp, .mouseMoveDown, .mouseMoveLeft, .mouseMoveRight:
            let label = NSTextField(labelWithString: "每次移动距离（像素）")
            label.textColor = .secondaryLabelColor
            label.frame = NSRect(x: 0, y: 8, width: 240, height: 18)
            detailContainer.addSubview(label)
            let stepper = NSStepper()
            stepper.minValue = 1
            stepper.maxValue = 100
            stepper.increment = 5
            stepper.integerValue = mouseDistance
            stepper.target = self
            stepper.action = #selector(mouseDistanceChanged(_:))
            stepper.frame = NSRect(x: 250, y: 6, width: 19, height: 28)
            detailContainer.addSubview(stepper)
            let value = NSTextField(labelWithString: "\(mouseDistance) px")
            value.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            value.frame = NSRect(x: 276, y: 8, width: 80, height: 18)
            detailContainer.addSubview(value)

        default:
            let label = NSTextField(labelWithString: "执行「\(selectedActionKind.displayName)」。")
            label.textColor = .secondaryLabelColor
            label.frame = NSRect(x: 0, y: 8, width: 520, height: 18)
            detailContainer.addSubview(label)
        }
    }

    private var isCurrentSelectionValid: Bool {
        XiaomiMappingSelection.isValid(selectedActionKind, shortcut: shortcut, appBundleID: appBundleID)
    }

    private func currentAction() -> RemoteAction {
        var result = RemoteAction(kind: selectedActionKind)
        switch selectedActionKind {
        case .customShortcut:
            result.shortcut = shortcut
        case .openApplication:
            result.applicationBundleID = appBundleID
            result.applicationName = appName
        case .mouseMoveUp, .mouseMoveDown, .mouseMoveLeft, .mouseMoveRight:
            result.mouseMoveDistance = min(max(mouseDistance, 1), 100)
        default:
            break
        }
        return result
    }

    // MARK: Table data source / delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === categoryTable ? categories.count : actions.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let text: String
        if tableView === categoryTable {
            text = categories[row].displayName
        } else {
            text = actions[row].displayName
        }
        let cell = NSTableCellView()
        let field = NSTextField(labelWithString: text)
        field.font = NSFont.systemFont(ofSize: 13)
        field.lineBreakMode = .byTruncatingTail
        field.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(field)
        cell.textField = field
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            field.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
            field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isUpdatingTables, let table = notification.object as? NSTableView else { return }
        if table === categoryTable {
            let row = categoryTable.selectedRow
            guard row >= 0, row < categories.count else { return }
            selectedCategory = categories[row]
            isUpdatingTables = true
            reloadActions(selecting: nil)
            isUpdatingTables = false
            updateDetail()
        } else if table === actionTable {
            let row = actionTable.selectedRow
            guard row >= 0, row < actions.count else { return }
            selectedActionKind = actions[row]
            updateDetail()
        }
    }

    // MARK: Detail actions

    @objc private func toggleRecording(_ sender: Any?) {
        if isRecording {
            stopRecording()
            updateDetail()
            return
        }
        isRecording = true
        updateDetail()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 53 {
                self.stopRecording()
                self.updateDetail()
                return nil
            }
            self.shortcut = XiaomiActionEditorSheetController.shortcut(from: event)
            self.stopRecording()
            self.updateDetail()
            return nil
        }
    }

    func stopRecording() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        isRecording = false
    }

    @objc private func mouseDistanceChanged(_ sender: NSStepper) {
        mouseDistance = min(max(sender.integerValue, 1), 100)
        updateDetail()
    }

    @objc private func chooseApplication(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType.application]
        panel.title = "选择应用"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            self.appBundleID = Bundle(url: url)?.bundleIdentifier ?? url.path
            self.appName = url.lastPathComponent
            self.updateDetail()
        }
    }

    @objc private func save(_ sender: Any?) {
        stopRecording()
        guard isCurrentSelectionValid else { return }
        onSave?(currentAction())
    }

    @objc private func cancel(_ sender: Any?) {
        stopRecording()
        onCancel?()
    }

    private static let specialKeyLabels: [UInt16: String] = {
        var map: [UInt16: String] = [
            36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 53: "Esc",
            123: "←", 124: "→", 125: "↓", 126: "↑",
        ]
        let functionKeyCodes: [UInt16] = [
            122, 120, 99, 118, 96, 97, 98, 100, 101, 109,
            103, 111, 105, 107, 113, 106, 64, 79, 80, 90,
        ]
        for (offset, code) in functionKeyCodes.enumerated() {
            map[code] = "F\(offset + 1)"
        }
        return map
    }()

    private static func keyLabel(for event: NSEvent) -> String {
        if let special = specialKeyLabels[event.keyCode] {
            return special
        }
        if let characters = event.charactersIgnoringModifiers, !characters.isEmpty {
            return characters.uppercased()
        }
        return "Key \(event.keyCode)"
    }

    private static func shortcut(from event: NSEvent) -> RemoteKeyShortcut {
        let mask = RemoteModifier.control | RemoteModifier.option | RemoteModifier.shift | RemoteModifier.command | RemoteModifier.function
        let flags = event.modifierFlags.rawValue & mask
        return RemoteKeyShortcut(
            keyCode: event.keyCode,
            modifierFlagsRawValue: flags,
            keyLabel: keyLabel(for: event)
        )
    }
}

// MARK: - Hold editor sheet

final class XiaomiHoldEditorSheetController: NSObject {
    let window: NSWindow
    var onSave: ((ButtonHoldMode) -> Void)?
    var onCancel: (() -> Void)?

    private let button: XiaomiButton
    private let longPressConfigured: Bool
    private var selectedMode: ButtonHoldMode
    private let explanationLabel = NSTextField(labelWithString: "")
    private var radioButtons: [NSButton] = []

    init(button: XiaomiButton, mode: ButtonHoldMode, longPressConfigured: Bool = false) {
        self.button = button
        self.longPressConfigured = longPressConfigured
        self.selectedMode = (longPressConfigured && mode == .repeatSingle) ? .once : mode
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 350),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = "按住行为"
        window.isReleasedWhenClosed = false
        self.window = window
        super.init()
        buildContent()
        updateExplanation()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func buildContent() {
        let root = XiaomiMappingFlippedView(frame: NSRect(x: 0, y: 0, width: 440, height: 350))
        window.contentView = root

        let title = NSTextField(labelWithString: "\(button.displayName) · 按住行为")
        title.font = NSFont.boldSystemFont(ofSize: 15)
        title.frame = NSRect(x: 20, y: 14, width: 400, height: 22)
        root.addSubview(title)

        let subtitle = NSTextField(labelWithString: longPressConfigured
            ? "已设置长按动作；长按优先，「按住连发(单击)」不可用"
            : "选择按住该按键时的行为")
        subtitle.font = NSFont.systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        subtitle.frame = NSRect(x: 20, y: 38, width: 400, height: 16)
        root.addSubview(subtitle)

        for (index, mode) in ButtonHoldMode.allCases.enumerated() {
            let radio = NSButton(radioButtonWithTitle: mode.displayName, target: self, action: #selector(modeChanged(_:)))
            radio.tag = index
            radio.state = mode == selectedMode ? .on : .off
            let unavailable = mode == .repeatSingle && longPressConfigured
            radio.isEnabled = !unavailable
            if unavailable {
                radio.toolTip = "已设置长按动作，长按优先，按住连发不可用"
            }
            radio.frame = NSRect(x: 22, y: 68 + CGFloat(index) * 28, width: 390, height: 22)
            radioButtons.append(radio)
            root.addSubview(radio)
        }

        explanationLabel.font = NSFont.systemFont(ofSize: 12)
        explanationLabel.textColor = .secondaryLabelColor
        explanationLabel.lineBreakMode = .byWordWrapping
        explanationLabel.maximumNumberOfLines = 2
        explanationLabel.frame = NSRect(x: 22, y: 214, width: 396, height: 38)
        root.addSubview(explanationLabel)

        let cancelButton = NSButton(title: "取消", target: self, action: #selector(cancel(_:)))
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.frame = NSRect(x: 264, y: 304, width: 74, height: 30)
        root.addSubview(cancelButton)

        let saveButton = NSButton(title: "保存", target: self, action: #selector(save(_:)))
        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = "\r"
        saveButton.frame = NSRect(x: 346, y: 304, width: 74, height: 30)
        root.addSubview(saveButton)
    }

    private func updateExplanation() {
        explanationLabel.stringValue = mappingHoldExplanation(selectedMode)
    }

    @objc private func modeChanged(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < ButtonHoldMode.allCases.count else { return }
        let mode = ButtonHoldMode.allCases[sender.tag]
        guard !(mode == .repeatSingle && longPressConfigured) else { return }
        selectedMode = mode
        for radio in radioButtons {
            radio.state = radio === sender ? .on : .off
        }
        updateExplanation()
    }

    @objc private func save(_ sender: Any?) {
        onSave?(selectedMode)
    }

    @objc private func cancel(_ sender: Any?) {
        onCancel?()
    }
}
