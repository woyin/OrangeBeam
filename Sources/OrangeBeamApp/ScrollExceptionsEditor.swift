import AppKit
import OrangeBeamCore
import UniformTypeIdentifiers

struct ScrollExceptionsDraft {
    enum Addition: Equatable {
        case added(String)
        case invalid
        case duplicate
    }

    private(set) var rules: [String: ScrollException] = [:]

    init(_ rules: [String: ScrollException]) {
        for (rawID, options) in rules {
            guard let id = ScrollException.normalizedBundleID(rawID) else { continue }
            self.rules[id, default: []].formUnion(options)
        }
    }

    var bundleIDs: [String] { rules.keys.sorted() }

    func result(saving: Bool) -> [String: ScrollException]? {
        saving ? rules.filter { !$0.value.isEmpty } : nil
    }

    mutating func add(_ rawID: String) -> Addition {
        guard let id = ScrollException.normalizedBundleID(rawID) else { return .invalid }
        guard rules[id] == nil else { return .duplicate }
        rules[id] = [.smooth, .reverse]
        return .added(id)
    }

    mutating func set(_ option: ScrollException, disabled: Bool, for id: String) {
        guard var options = rules[id] else { return }
        if disabled {
            options.insert(option)
        } else {
            options.remove(option)
        }
        rules[id] = options
    }

    mutating func remove(_ id: String) {
        rules.removeValue(forKey: id)
    }
}

final class ExceptionDeleteButton: NSButton {
    private var hoverArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
        let point = window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) }
        setHovered(point.map { visibleRect.contains($0) } ?? false)
    }

    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    func setHovered(_ hovered: Bool) {
        layer?.backgroundColor = hovered ? NSColor.systemBlue.cgColor : nil
        contentTintColor = hovered ? .white : nil
    }
}

@MainActor
final class ScrollExceptionsEditor: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private enum Column: String, CaseIterable {
        case app, bundleID, smooth, reverse, remove

        var heading: String {
            switch self {
            case .app: return "应用"
            case .bundleID: return "Bundle ID"
            case .smooth: return "禁用平滑"
            case .reverse: return "禁用反转"
            case .remove: return "操作"
            }
        }

        var width: CGFloat {
            switch self {
            case .app: return 154
            case .bundleID: return 240
            case .smooth, .reverse: return 76
            case .remove: return 68
            }
        }
    }

    private var draft: ScrollExceptionsDraft
    private let applicationURL: (String) -> URL?
    private var chosenURLs: [String: URL] = [:]
    private let input = NSTextField()
    private let status = NSTextField(labelWithString: "")
    let table = NSTableView()

    init(_ rules: [String: ScrollException], applicationURL: @escaping (String) -> URL?) {
        draft = ScrollExceptionsDraft(rules)
        self.applicationURL = applicationURL
        super.init()
    }

    static func edit(_ rules: [String: ScrollException]) -> [String: ScrollException]? {
        let editor = ScrollExceptionsEditor(rules) {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 390),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.title = "滚动应用例外"
        window.contentView = editor.makeContentView()
        window.center()
        let response = NSApp.runModal(for: window)
        window.orderOut(nil)
        return editor.draft.result(saving: response == .OK)
    }

    func makeContentView() -> NSView {
        let content = NSView()
        table.style = .plain
        table.intercellSpacing = NSSize(width: 8, height: 2)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        for column in Column.allCases {
            let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.rawValue))
            tableColumn.title = column.heading
            let flexible = column == .bundleID
            tableColumn.minWidth = flexible ? 140 : column.width
            tableColumn.resizingMask = flexible ? [.autoresizingMask] : []
            tableColumn.width = column.width
            if column != .app && !flexible { tableColumn.headerCell.alignment = .center }
            table.addTableColumn(tableColumn)
        }
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 29
        table.usesAlternatingRowBackgroundColors = true
        table.allowsColumnReordering = false
        table.allowsColumnResizing = false

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = table

        let choose = NSButton(title: "＋ 选择应用…", target: self, action: #selector(chooseApplication))
        input.placeholderString = "输入 Bundle ID"
        input.setAccessibilityLabel("应用 Bundle ID")
        let add = NSButton(title: "添加 ID", target: self, action: #selector(addBundleID))
        let additions = NSStackView(views: [choose, input, add])
        for button in [choose, add] {
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        updateStatus()

        let cancel = NSButton(title: "取消", target: self, action: #selector(cancelEditing))
        cancel.keyEquivalent = "\u{1b}"
        let save = NSButton(title: "保存", target: self, action: #selector(saveEditing))
        save.keyEquivalent = "\r"
        let actions = NSStackView(views: [cancel, save])

        for view in [scroll, additions, status, actions] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            additions.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 12),
            additions.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            additions.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            status.topAnchor.constraint(equalTo: additions.bottomAnchor, constant: 6),
            status.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            status.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            actions.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 12),
            actions.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            actions.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
        ])
        return content
    }

    func numberOfRows(in tableView: NSTableView) -> Int { draft.rules.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let column = Column(rawValue: tableColumn.identifier.rawValue) else { return nil }
        let id = draft.bundleIDs[row]
        switch column {
        case .app:
            return applicationView(for: id)
        case .bundleID:
            let label = NSTextField(labelWithString: id)
            label.isSelectable = true
            label.lineBreakMode = .byTruncatingMiddle
            label.toolTip = id
            let view = NSView()
            label.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                label.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            ])
            return view
        case .smooth, .reverse:
            let option: ScrollException = column == .smooth ? .smooth : .reverse
            let button = NSButton(checkboxWithTitle: "", target: self,
                                  action: column == .smooth ? #selector(toggleSmooth(_:)) : #selector(toggleReverse(_:)))
            button.state = draft.rules[id]?.contains(option) == true ? .on : .off
            button.setAccessibilityLabel("\(column.heading)：\(id)")
            return centered(button)
        case .remove:
            let button = ExceptionDeleteButton(title: "删除", target: self, action: #selector(removeRule(_:)))
            button.isBordered = false
            button.wantsLayer = true
            button.layer?.cornerRadius = 5
            button.widthAnchor.constraint(equalToConstant: 52).isActive = true
            button.heightAnchor.constraint(equalToConstant: 23).isActive = true
            button.setAccessibilityLabel("删除 \(id)")
            return centered(button)
        }
    }

    private func applicationView(for id: String) -> NSView {
        let url = chosenURLs[id] ?? applicationURL(id)
        let name = applicationName(url) ?? "未知应用"
        let icon = NSImageView()
        icon.image = url.map { NSWorkspace.shared.icon(forFile: $0.path) }
            ?? NSImage(systemSymbolName: "app", accessibilityDescription: nil)
        icon.imageScaling = .scaleProportionallyUpOrDown
        let label = NSTextField(labelWithString: name)
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = name
        let view = NSStackView(views: [icon, label])
        view.spacing = 6
        view.alignment = .centerY
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 20),
            icon.heightAnchor.constraint(equalToConstant: 20),
        ])
        return view
    }

    private func centered(_ button: NSButton) -> NSView {
        let view = NSView()
        button.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(button)
        NSLayoutConstraint.activate([
            button.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            button.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        return view
    }

    private func applicationName(_ url: URL?) -> String? {
        let bundle = url.flatMap { Bundle(url: $0) }
        return (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url?.deletingPathExtension().lastPathComponent
    }

    static func applicationPanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.title = "选择应用"
        panel.prompt = "添加"
        panel.allowedContentTypes = [.applicationBundle]
        panel.treatsFilePackagesAsDirectories = false
        return panel
    }

    @objc private func chooseApplication() {
        let panel = Self.applicationPanel()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard url.pathExtension.lowercased() == "app", let id = Bundle(url: url)?.bundleIdentifier else {
            updateStatus("所选应用没有有效的 Bundle ID。")
            return
        }
        add(id, applicationURL: url)
    }

    @objc private func addBundleID() {
        if add(input.stringValue, applicationURL: nil) {
            input.stringValue = ""
        }
    }

    @discardableResult
    private func add(_ rawID: String, applicationURL: URL?) -> Bool {
        switch draft.add(rawID) {
        case .added(let id):
            chosenURLs[id] = applicationURL
            table.reloadData()
            if let row = draft.bundleIDs.firstIndex(of: id) {
                table.scrollRowToVisible(row)
            }
            updateStatus()
            return true
        case .invalid:
            updateStatus("请输入有效的 Bundle ID，例如 com.example.app。")
        case .duplicate:
            updateStatus("该 Bundle ID 已在列表中。")
        }
        return false
    }

    private func updateStatus(_ message: String? = nil) {
        status.stringValue = message ?? (draft.rules.isEmpty
            ? "暂无应用例外。"
            : "应用的两项均未勾选时，保存后会从例外列表移除。")
    }

    @objc private func toggleSmooth(_ sender: NSButton) { toggle(.smooth, sender: sender) }
    @objc private func toggleReverse(_ sender: NSButton) { toggle(.reverse, sender: sender) }

    private func toggle(_ option: ScrollException, sender: NSButton) {
        let row = table.row(for: sender)
        guard row >= 0 else { return }
        draft.set(option, disabled: sender.state == .on, for: draft.bundleIDs[row])
        updateStatus()
    }

    @objc private func removeRule(_ sender: NSButton) {
        let row = table.row(for: sender)
        guard row >= 0 else { return }
        let id = draft.bundleIDs[row]
        let name = applicationName(chosenURLs[id] ?? applicationURL(id)) ?? id
        let alert = NSAlert()
        alert.messageText = "删除“\(name)”的滚动例外？"
        alert.informativeText = "保存后，该应用将使用全局滚动设置。不会删除应用本身。"
        alert.addButton(withTitle: "取消").keyEquivalent = "\r"
        alert.addButton(withTitle: "删除").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        draft.remove(id)
        chosenURLs.removeValue(forKey: id)
        table.reloadData()
        updateStatus()
    }

    @objc private func cancelEditing() { NSApp.stopModal(withCode: .cancel) }
    @objc private func saveEditing() { NSApp.stopModal(withCode: .OK) }
}
