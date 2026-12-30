import AppKit
import OrangeBeamCore
@testable import OrangeBeamAppKit

@MainActor
func runScrollExceptionsEditorTests() {
    runTest("scroll exception draft normalizes IDs and preserves existing choices on duplicates") {
        var draft = ScrollExceptionsDraft([
            " Com.Example.App ": .smooth,
            "com.example.app": .reverse,
            "com.example.single": .smooth,
        ])
        check(draft.bundleIDs == ["com.example.app", "com.example.single"], "normalized, sorted IDs")
        check(draft.rules["com.example.app"] == [.smooth, .reverse], "duplicates merge existing flags")
        check(draft.add("COM.EXAMPLE.SINGLE") == .duplicate, "case-insensitive duplicate")
        check(draft.rules["com.example.single"] == .smooth, "duplicate leaves options intact")
        check(draft.add("invalid bundle/id") == .invalid, "invalid manual ID is rejected")
        check(draft.add(" COM.Example.New\n") == .added("com.example.new"), "trimmed manual ID")
        check(draft.rules["com.example.new"] == [.smooth, .reverse], "both options disabled for new rows")
    }

    runTest("scroll exception draft saves single options and distinguishes clearing from cancelling") {
        var draft = ScrollExceptionsDraft(["com.example.app": [.smooth, .reverse]])
        draft.set(.smooth, disabled: false, for: "com.example.app")
        check(draft.result(saving: true) == ["com.example.app": .reverse], "independent checkbox")
        draft.set(.reverse, disabled: false, for: "com.example.app")
        check(draft.bundleIDs == ["com.example.app"], "unchecked row can be edited until save")
        check(draft.result(saving: true) == [:], "unchecked row is omitted from saved rules")
        draft.set(.smooth, disabled: true, for: "com.example.app")
        check(draft.result(saving: true) == ["com.example.app": .smooth], "checkbox can be re-enabled")
        draft.remove("com.example.app")
        check(draft.result(saving: true) == [:], "deleting the final row saves an explicit empty list")
        check(draft.result(saving: false) == nil, "cancel discards draft")
    }

    runTest("scroll exception editor builds a scrollable list without opening a window") {
        let editor = ScrollExceptionsEditor(["com.example.missing": .smooth], applicationURL: { _ in nil })
        let content = editor.makeContentView()
        let table = editor.table
        let scroll = content.subviews.compactMap { $0 as? NSScrollView }.first
        check(scroll?.documentView === table && scroll?.hasVerticalScroller == true, "table is scrollable")
        check(table.tableColumns.map(\.title) == ["应用", "Bundle ID", "禁用平滑", "禁用反转", "操作"], "editor columns")
        check(table.numberOfRows == 1 && content.window == nil, "populated editor remains offscreen")

        @MainActor func cell(_ column: Int) -> NSView? {
            editor.tableView(table, viewFor: table.tableColumns[column], row: 0)
        }
        @MainActor func button(_ column: Int) -> NSButton? {
            cell(column)?.subviews.compactMap { $0 as? NSButton }.first
        }
        let appView = cell(0) as? NSStackView
        check(appView?.views.contains { $0 is NSImageView } == true, "fallback app icon")
        check(appView?.views.compactMap { $0 as? NSTextField }.first?.stringValue == "未知应用", "fallback app name")
        check((cell(1)?.subviews.first as? NSTextField)?.stringValue == "com.example.missing", "visible Bundle ID")
        check(button(2)?.state == NSControl.StateValue.on && button(3)?.state == NSControl.StateValue.off, "visible independent options")
        check(button(4)?.title == "删除", "row has a delete button")

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 390), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = content
        scroll?.scrollerStyle = .legacy
        content.layoutSubtreeIfNeeded()
        table.layoutSubtreeIfNeeded()
        let last = table.rect(ofColumn: 4)
        if let idCell = table.view(atColumn: 1, row: 0, makeIfNecessary: true),
           let label = idCell.subviews.first as? NSTextField {
            check(abs(label.frame.midY - idCell.bounds.midY) <= 1, "Bundle ID vertically centered")
        } else { check(false, "missing Bundle ID view") }
        check(last.maxX <= table.visibleRect.maxX + 0.5 && last.width >= 64, "delete column fully visible with legacy scrollbar")
        check(table.tableColumns.suffix(3).allSatisfy { $0.headerCell.alignment == .center }, "headers align with controls")
        check(ScrollExceptionsEditor.applicationPanel().directoryURL?.path == "/Applications", "picker starts in Applications")
        if let delete = button(4) as? ExceptionDeleteButton {
            delete.setHovered(true)
            check(delete.layer?.backgroundColor == NSColor.systemBlue.cgColor, "blue hover background")
            delete.setHovered(false)
            check(delete.layer?.backgroundColor == nil, "clear on exit")
        } else { check(false, "missing hover button") }
        if let delete = table.view(atColumn: 4, row: 0, makeIfNecessary: true)?.subviews.first as? NSButton {
            for confirmed in [false, true] {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    let modal = NSApp.modalWindow
                    check(modal?.defaultButtonCell?.title == "取消", "return key cancels deletion")
                    NSApp.stopModal(withCode: confirmed ? .alertSecondButtonReturn : .alertFirstButtonReturn)
                }
                delete.performClick(nil)
                check(table.numberOfRows == (confirmed ? 0 : 1), "only explicit confirmation removes a rule")
            }
        } else { check(false, "missing delete action") }
        let emptyEditor = ScrollExceptionsEditor([:], applicationURL: { _ in nil })
        let emptyContent = emptyEditor.makeContentView()
        check(emptyEditor.table.numberOfRows == 0, "explicitly empty list has no default row")
        check(emptyContent.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue == "暂无应用例外。" }, "empty state is visible")
    }
}
