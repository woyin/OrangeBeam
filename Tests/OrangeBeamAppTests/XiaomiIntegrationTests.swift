import AppKit
import Foundation
@testable import OrangeBeamAppKit
import OrangeBeamCore

func runXiaomiIntegrationTests() {
    runTest("xiaomi settings persistence roundtrip") {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("orangebeam-xiaomi-qa-\(UUID().uuidString)")
        let previous = ProcessInfo.processInfo.environment["ORANGE_BEAM_SUPPORT_DIR"]
        setenv("ORANGE_BEAM_SUPPORT_DIR", directory.path, 1)
        defer {
            if let previous {
                setenv("ORANGE_BEAM_SUPPORT_DIR", previous, 1)
            } else {
                unsetenv("ORANGE_BEAM_SUPPORT_DIR")
            }
            try? FileManager.default.removeItem(at: directory)
        }

        var xiaomi = XiaomiRemoteSettings.defaultSettings
        xiaomi.enabled = false
        xiaomi.profile.doubleClickMilliseconds = 400
        xiaomi.profile.setBinding(
            ButtonBinding(single: RemoteAction(kind: .commandCopy), holdMode: .repeatSingle),
            for: .ok
        )
        do {
            try AppStorage.saveXiaomiSettings(xiaomi)
            let loaded = AppStorage.loadXiaomiSettings()
            checkEqual(loaded, xiaomi)
        } catch {
            check(false, "save xiaomi settings failed: \(error)")
        }

        var voice = VoiceInputSettings.defaultSettings
        voice.enabled = false
        voice.tool = .typeless
        voice.mode = .translate
        voice.voiceKeyMode = .rightOption
        voice.outputLevelPercent = 250
        voice.autoSwitchInputSource = true
        voice.targetInputSourceID = "com.example.input"
        voice.driverMode = .bundled
        do {
            try AppStorage.saveVoiceSettings(voice)
            let loaded = AppStorage.loadVoiceSettings()
            checkEqual(loaded, voice)
        } catch {
            check(false, "save voice settings failed: \(error)")
        }

        var legacy = XiaomiRemoteSettings.defaultSettings
        legacy.profile.setBinding(
            ButtonBinding(single: RemoteAction(kind: .arrowUp),
                          long: RemoteAction(kind: .escape),
                          holdMode: .repeatSingle),
            for: .up
        )
        do {
            try AppStorage.saveXiaomiSettings(legacy)
            let migrated = AppStorage.loadXiaomiSettings()
            checkEqual(migrated.profile.binding(for: .up).holdMode, .once)
            let reloaded = AppStorage.loadXiaomiSettings()
            checkEqual(reloaded.profile.binding(for: .up).holdMode, .once)
        } catch {
            check(false, "legacy xiaomi migration failed: \(error)")
        }
    }

    runTest("xiaomi hid mapping restore without record is a no-op") {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("orangebeam-hid-qa-\(UUID().uuidString)")
        let url = directory.appendingPathComponent("recovery.json")
        let manager = XiaomiHIDMappingManager(recoveryURL: url)
        manager.restore()
        check(!FileManager.default.fileExists(atPath: url.path))
        check(!manager.isApplied)
    }

    runTest("feature master switches expose disabled status") {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("orangebeam-master-qa-\(UUID().uuidString)")
        let url = directory.appendingPathComponent("recovery.json")
        let xiaomi = XiaomiRemoteCoordinator(settings: .defaultSettings, recoveryURL: url)
        xiaomi.setFeatureEnabled(false)
        checkEqual(xiaomi.statusText, "已停用")
        checkEqual(xiaomi.shortStatusText, "已停用")
        check(!xiaomi.featureEnabled)
        let voice = VoiceInputCoordinator(settings: .defaultSettings)
        voice.setFeatureEnabled(false)
        checkEqual(voice.statusText, "已停用")
        check(!voice.featureEnabled)
    }

    runTest("xiaomi coordinator stop before start is a no-op") {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("orangebeam-coordinator-qa-\(UUID().uuidString)")
        let url = directory.appendingPathComponent("recovery.json")
        let coordinator = XiaomiRemoteCoordinator(settings: .defaultSettings, recoveryURL: url)
        coordinator.stop()
        check(!FileManager.default.fileExists(atPath: url.path))
    }

    runTest("xiaomi mapping editor renders all cards") {
        let controller = XiaomiMappingEditorWindowController(profile: .defaultProfile)
        guard let window = controller.window, let content = window.contentView else {
            check(false, "missing mapping editor content")
            return
        }
        window.setContentSize(NSSize(width: 960, height: 740))
        content.layoutSubtreeIfNeeded()
        guard let canvas = content.subviews.first(where: { $0.frame.width == 940 && $0.frame.height == 640 }) else {
            check(false, "missing mapping canvas")
            return
        }
        let cards = canvas.subviews.filter { $0.frame.width == 300 && $0.frame.height == 78 }
        checkEqual(cards.count, 13)
        for card in cards {
            check(card.frame.minX >= 0 && card.frame.maxX <= 940, "card outside canvas: \(card.frame)")
            check(card.frame.minY >= 0 && card.frame.maxY <= 640, "card outside canvas vertically: \(card.frame)")
        }
        checkEqual(content.bounds.size, NSSize(width: 960, height: 740))
        guard let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else {
            check(false, "cannot allocate mapping editor bitmap")
            return
        }
        content.cacheDisplay(in: content.bounds, to: bitmap)
        check(bitmap.pixelsWide > 0 && bitmap.pixelsHigh > 0, "empty mapping editor render")
        if let data = bitmap.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: "/tmp/orangebeam-xiaomi-editor.png"))
        }
    }

    runTest("xiaomi mapping sheets render and save") {
        func buttons(in view: NSView) -> [NSButton] {
            if let button = view as? NSButton { return [button] }
            return view.subviews.flatMap { buttons(in: $0) }
        }
        var savedAction: RemoteAction?
        let actionSheet = XiaomiActionEditorSheetController(
            button: .ok,
            trigger: .singleClick,
            action: RemoteAction(kind: .returnKey)
        )
        actionSheet.onSave = { savedAction = $0 }
        guard let actionContent = actionSheet.window.contentView else {
            check(false, "missing action sheet content")
            return
        }
        actionContent.layoutSubtreeIfNeeded()
        let actionScrolls = actionContent.subviews.compactMap { $0 as? NSScrollView }
        checkEqual(actionScrolls.count, 2)
        for scroll in actionScrolls {
            let docWidth = scroll.documentView?.frame.width ?? 0
            check(docWidth <= scroll.frame.width, "table wider than scroll view: \(docWidth) > \(scroll.frame.width)")
        }
        guard let actionBitmap = actionContent.bitmapImageRepForCachingDisplay(in: actionContent.bounds) else {
            check(false, "cannot allocate action sheet bitmap")
            return
        }
        actionContent.cacheDisplay(in: actionContent.bounds, to: actionBitmap)
        if let data = actionBitmap.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: "/tmp/orangebeam-xiaomi-action-sheet.png"))
        }
        check(actionBitmap.pixelsWide > 0 && actionBitmap.pixelsHigh > 0, "empty action sheet render")
        let actionSave = buttons(in: actionContent).first { $0.title == "保存" }
        check(actionSave?.isEnabled == true, "action save should be enabled for a standard action")
        actionSave?.performClick(nil)
        checkEqual(savedAction?.kind, .returnKey)

        var savedMode: ButtonHoldMode?
        let holdSheet = XiaomiHoldEditorSheetController(button: .ok, mode: .once)
        holdSheet.onSave = { savedMode = $0 }
        guard let holdContent = holdSheet.window.contentView else {
            check(false, "missing hold sheet content")
            return
        }
        holdContent.layoutSubtreeIfNeeded()
        guard let holdBitmap = holdContent.bitmapImageRepForCachingDisplay(in: holdContent.bounds) else {
            check(false, "cannot allocate hold sheet bitmap")
            return
        }
        holdContent.cacheDisplay(in: holdContent.bounds, to: holdBitmap)
        if let data = holdBitmap.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: "/tmp/orangebeam-xiaomi-hold-sheet.png"))
        }
        check(holdBitmap.pixelsWide > 0 && holdBitmap.pixelsHigh > 0, "empty hold sheet render")
        let singleHold = buttons(in: holdContent).first { $0.title == ButtonHoldMode.singleHold.displayName }
        singleHold?.performClick(nil)
        let holdSave = buttons(in: holdContent).first { $0.title == "保存" }
        holdSave?.performClick(nil)
        checkEqual(savedMode, .singleHold)

        savedMode = nil
        let longHoldSheet = XiaomiHoldEditorSheetController(
            button: .up,
            mode: .repeatSingle,
            longPressConfigured: true
        )
        longHoldSheet.onSave = { savedMode = $0 }
        guard let longContent = longHoldSheet.window.contentView else {
            check(false, "missing long-press hold sheet content")
            return
        }
        longContent.layoutSubtreeIfNeeded()
        let repeatRadio = buttons(in: longContent).first { $0.title == ButtonHoldMode.repeatSingle.displayName }
        check(repeatRadio?.isEnabled == false, "repeatSingle should be disabled when long press is configured")
        let longSave = buttons(in: longContent).first { $0.title == "保存" }
        longSave?.performClick(nil)
        checkEqual(savedMode, .once)
    }
}
