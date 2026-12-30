import AppKit
import OrangeBeamCore

final class MousePanelView: NSView {
    var onSettingsChanged: ((MouseScrollSettings) -> Void)?
    var editExceptions: @MainActor ([String: ScrollException]) -> [String: ScrollException]? = ScrollExceptionsEditor.edit

    private var settings: MouseScrollSettings
    private let vertical = NSButton(checkboxWithTitle: "反转垂直滚动", target: nil, action: nil)
    private let horizontal = NSButton(checkboxWithTitle: "反转水平滚动", target: nil, action: nil)
    private let smooth = NSButton(checkboxWithTitle: "平滑滚动", target: nil, action: nil)
    private let exceptions = NSButton(title: "", target: nil, action: nil)
    private let step = NSSlider(value: 33.6, minValue: 1, maxValue: 100, target: nil, action: nil)
    private let speed = NSSlider(value: 2.70, minValue: 0.5, maxValue: 5, target: nil, action: nil)
    private let duration = NSSlider(value: 4.35, minValue: 0.1, maxValue: 5, target: nil, action: nil)
    private let stepValue = NSTextField(labelWithString: "")
    private let speedValue = NSTextField(labelWithString: "")
    private let durationValue = NSTextField(labelWithString: "")
    private let reset = NSButton(title: "恢复默认", target: nil, action: nil)

    init(settings: MouseScrollSettings, contentWidth: CGFloat) {
        self.settings = settings
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: contentWidth).isActive = true

        let heading = NSTextField(labelWithString: "鼠标滚动")
        heading.font = .boldSystemFont(ofSize: 13)
        let hint = NSTextField(wrappingLabelWithString: "使用橙现的滚动功能时，请关闭 Mos 中对应的滚动功能，以免滚轮被重复处理。")
        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .secondaryLabelColor
        hint.preferredMaxLayoutWidth = contentWidth
        hint.toolTip = hint.stringValue

        for control in [vertical, horizontal, smooth, step, speed, duration] as [NSControl] {
            control.target = self
            control.action = #selector(change(_:))
        }
        exceptions.target = self
        exceptions.action = #selector(openExceptions(_:))
        reset.target = self
        reset.action = #selector(resetDefaults(_:))
        for slider in [step, speed, duration] {
            slider.isContinuous = false
        }

        let durationRow = sliderRow("平滑时长", slider: duration, value: durationValue)
        let stack = NSStackView(views: [
            heading, vertical, horizontal, smooth,
            sliderRow("滚动步长", slider: step, value: stepValue),
            sliderRow("滚动速度", slider: speed, value: speedValue),
            durationRow,
            exceptions, reset, hint,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(16, after: durationRow)
        stack.setCustomSpacing(16, after: exceptions)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            hint.widthAnchor.constraint(equalTo: widthAnchor),
        ])
        apply(settings: settings)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func apply(settings: MouseScrollSettings) {
        self.settings = settings
        vertical.state = settings.reverseVertical ? .on : .off
        horizontal.state = settings.reverseHorizontal ? .on : .off
        smooth.state = settings.smooth ? .on : .off
        exceptions.title = "应用例外（\(settings.exceptions.count)）…"
        step.doubleValue = settings.step
        speed.doubleValue = settings.speed
        duration.doubleValue = settings.duration
        stepValue.stringValue = String(format: "%.1f", step.doubleValue)
        speedValue.stringValue = String(format: "%.2f", speed.doubleValue)
        durationValue.stringValue = String(format: "%.2f", duration.doubleValue)
        for slider in [step, speed, duration] {
            slider.isEnabled = settings.smooth
        }
    }

    private func sliderRow(_ title: String, slider: NSSlider, value: NSTextField) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        slider.setAccessibilityLabel(title)
        value.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        value.alignment = .right
        for view in [label, slider, value] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            label.widthAnchor.constraint(equalToConstant: 76),
            slider.widthAnchor.constraint(equalToConstant: 160),
            value.widthAnchor.constraint(equalToConstant: 64),
        ])
        let row = NSStackView(views: [label, slider, value])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    @objc private func change(_ sender: NSControl) {
        var updated = settings
        switch sender {
        case vertical: updated.reverseVertical = vertical.state == .on
        case horizontal: updated.reverseHorizontal = horizontal.state == .on
        case smooth: updated.smooth = smooth.state == .on
        case step: updated.step = (step.doubleValue * 10).rounded() / 10
        case speed: updated.speed = (speed.doubleValue * 100).rounded() / 100
        case duration: updated.duration = (duration.doubleValue * 100).rounded() / 100
        default: return
        }
        submit(updated)
    }

    @objc private func openExceptions(_ sender: NSButton) {
        guard let rules = editExceptions(settings.exceptions) else { return }
        var updated = settings
        updated.exceptions = rules
        apply(settings: updated)
        onSettingsChanged?(updated)
    }

    @objc private func resetDefaults(_ sender: NSButton) {
        submit(MouseScrollSettings())
    }

    private func submit(_ updated: MouseScrollSettings) {
        let changed = updated != settings
        apply(settings: updated)
        if changed { onSettingsChanged?(updated) }
    }
}
