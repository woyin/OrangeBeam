import AppKit
import Foundation
@testable import OrangeBeamAppKit
import OrangeBeamCore

private final class WeakBox<T: AnyObject> {
    weak var value: T?
    init(_ value: T) { self.value = value }
}

private final class RecordingXiaomiMonitorDelegate: XiaomiHIDMonitorDelegate {
    var events: [String] = []
    func xiaomiMonitor(_ monitor: XiaomiHIDMonitor, didChange state: XiaomiHIDConnectionState) {
        events.append("state:\(state)")
    }
    func xiaomiMonitor(_ monitor: XiaomiHIDMonitor, didPress button: XiaomiButton) {
        events.append("press:\(button.rawValue)")
    }
    func xiaomiMonitor(_ monitor: XiaomiHIDMonitor, didRelease button: XiaomiButton) {
        events.append("release:\(button.rawValue)")
    }
    func xiaomiMonitorVoiceKey(_ monitor: XiaomiHIDMonitor, pressed: Bool) {
        events.append("voice:\(pressed)")
    }
}

/// 假设备：拦截全部设备级 IOKit 调用，并保留每次注册的回调上下文，
/// 以便按 IOKit 的行为在注销/重开后补投递输入报告。
private final class FakeHIDDevice {
    struct Registration {
        let handle: UnsafeMutableRawPointer
        let callback: IOHIDReportCallback
        let context: UnsafeMutableRawPointer
        let buffer: UnsafeMutablePointer<UInt8>
        let length: Int
    }

    // 非空占位句柄；所有 IOKit 调用都经 hooks 拦截，不会解引用它。
    let ref = UnsafeMutableRawPointer(bitPattern: 0x1000)!
    private(set) var registrations: [Registration] = []
    private(set) var openCount = 0
    private(set) var closeCount = 0
    private(set) var maxSizeCalls = 0
    private(set) var scheduleCount = 0
    private(set) var unscheduleCount = 0
    var scheduled = false
    var defaultReportSize = 64
    var reportSizes: [UInt: Int] = [:]

    var hooks: XiaomiHIDDeviceHooks {
        var hooks = XiaomiHIDDeviceHooks()
        hooks.open = { [weak self] _, _ in self?.openCount += 1; return kIOReturnSuccess }
        hooks.close = { [weak self] _ in self?.closeCount += 1 }
        hooks.stringProperty = { _, _ in "小米遥控器" }
        hooks.maxInputReportSize = { [weak self] handle in
            self?.maxSizeCalls += 1
            return self?.reportSizes[UInt(bitPattern: handle)] ?? self?.defaultReportSize ?? 64
        }
        hooks.registerReport = { [weak self] handle, buffer, length, callback, context in
            // 注销（callback == nil）不会撤销已经登记的条目，这里保留旧条目。
            guard let callback, let context else { return }
            self?.registrations.append(Registration(handle: handle, callback: callback, context: context, buffer: buffer, length: length))
        }
        hooks.schedule = { [weak self] _, _ in self?.scheduled = true; self?.scheduleCount += 1 }
        hooks.unschedule = { [weak self] _, _ in self?.scheduled = false; self?.unscheduleCount += 1 }
        return hooks
    }

    func registration(for handle: UnsafeMutableRawPointer) -> Registration? {
        registrations.last { $0.handle == handle }
    }

    /// 投递一次空报告，释放当前按下的按键。
    func deliverRelease(_ registration: Registration) {
        registration.buffer[0] = 0
        registration.buffer[1] = 0
        registration.callback(
            registration.context,
            kIOReturnSuccess,
            registration.handle,
            kIOHIDReportTypeInput,
            1,
            registration.buffer,
            2
        )
    }

    /// 以该条目登记的发送方（设备句柄）投递一次 F5 语音键按下报告。
    func deliverPress(_ registration: Registration) {
        registration.buffer[0] = UInt8(XiaomiVoiceUsage.f5 & 0xFF)
        registration.buffer[1] = UInt8(XiaomiVoiceUsage.f5 >> 8)
        registration.callback(
            registration.context,
            kIOReturnSuccess,
            registration.handle,
            kIOHIDReportTypeInput,
            1,
            registration.buffer,
            2
        )
    }
}

private final class MemoryHID {
    var table: [HIDUsageMapping]
    var writes = 0
    var reject = Set<Int>()
    var failAfterWrite = Set<Int>()
    var unreadable = false
    var beforeWrite: (() -> Void)?

    init(_ table: [HIDUsageMapping]) { self.table = table }

    func service(_ key: String) -> XiaomiHIDMappingManager.Service {
        .init(key: key, read: { self.unreadable ? nil : self.table }, write: { mappings in
            self.beforeWrite?()
            self.writes += 1
            if self.reject.contains(self.writes) { return false }
            self.table = mappings
            return !self.failAfterWrite.contains(self.writes)
        })
    }
}

func runXiaomiIntegrationTests() {
    let voice = HIDUsageMapping(source: XiaomiHIDMappingPolicy.voiceSource, destination: 123)
    let power = HIDUsageMapping(source: XiaomiHIDMappingPolicy.powerSource, destination: 456)
    func apply(_ manager: XiaomiHIDMappingManager, custom: Bool = false) -> Bool {
        manager.apply(customMappingEnabled: custom, voiceMappingEnabled: !custom,
                      voiceKeyMode: .function, functionTapEnabled: false)
    }
    func recoveryURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }
    func record(_ url: URL) throws -> XiaomiHIDRecoveryRecord {
        try JSONDecoder().decode(XiaomiHIDRecoveryRecord.self, from: Data(contentsOf: url))
    }

    runTest("HID reapply rollback keeps original until exit") {
        let url = recoveryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let device = MemoryHID([voice])
        let manager = XiaomiHIDMappingManager(recoveryURL: url, services: { [device.service("a")] })
        check(apply(manager))
        let takeover = device.table
        checkEqual(takeover, [HIDUsageMapping(source: voice.source, destination: XiaomiHIDMappingPolicy.fnDestination)])
        device.failAfterWrite = [2]
        device.beforeWrite = {
            let saved = try? record(url)
            checkEqual(Set(saved?.ownedSources ?? []), XiaomiHIDMappingPolicy.ownedSources(customMappingEnabled: true, voiceMappingEnabled: true))
            checkEqual(saved?.originalsByRegistryID["a"], [voice])
        }
        check(!apply(manager, custom: true))
        device.beforeWrite = nil
        checkEqual(device.table, takeover)
        checkEqual((try? record(url))?.ownedSources, [voice.source])
        manager.restore()
        checkEqual(device.table, [voice])
        check(!FileManager.default.fileExists(atPath: url.path))
    }

    runTest("HID partial rollback, offline service and recovery across app launches") {
        let url = recoveryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let a = MemoryHID([voice, power]), b = MemoryHID([power])
        var online = [a.service("a"), b.service("b")]
        func launch() -> XiaomiHIDMappingManager {
            XiaomiHIDMappingManager(recoveryURL: url, services: { online })
        }
        let manager = launch()
        check(apply(manager))
        a.reject = [3]
        b.failAfterWrite = [2]
        check(!apply(manager, custom: true))
        checkEqual(a.writes, 3)
        checkEqual(b.writes, 3)
        b.table[0] = HIDUsageMapping(source: power.source, destination: 789)
        let edited = b.table[0]
        online = [a.service("a")]
        check(apply(launch(), custom: true))
        checkEqual(try record(url).originalsByRegistryID["a"], [power])
        launch().restore()
        checkEqual(Set(a.table.map(\.destination)), [voice.destination, power.destination])
        checkEqual(try record(url).originalsByRegistryID, ["b": []])
        online = [b.service("b")]
        b.unreadable = true
        launch().recoverLeftovers()
        checkEqual(b.writes, 3)
        b.unreadable = false
        launch().recoverLeftovers()
        checkEqual(b.table, [edited])
        check(!FileManager.default.fileExists(atPath: url.path))
    }

    runTest("HID recovery retries only failed services and discards prior boot records") {
        let url = recoveryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let a = MemoryHID([voice]), b = MemoryHID([])
        let manager = XiaomiHIDMappingManager(recoveryURL: url, services: { [a.service("a"), b.service("b")] })
        check(apply(manager))
        b.reject = [2]
        manager.restore()
        checkEqual(a.table, [voice])
        checkEqual(try record(url).originalsByRegistryID, ["b": []])
        manager.recoverLeftovers()
        checkEqual(a.writes, 2)
        checkEqual(b.table, [])
        let stale = XiaomiHIDRecoveryRecord(bootSession: "prior-boot", originalsByRegistryID: ["b": [voice]])
        try JSONEncoder().encode(stale).write(to: url)
        manager.restore()
        checkEqual(b.writes, 3)
        check(!FileManager.default.fileExists(atPath: url.path))
    }

    runTest("HID malformed rows invalidate the entire snapshot") {
        checkEqual(XiaomiHIDMappingManager.decodeMappings([voice.property]), [voice])
        checkEqual(XiaomiHIDMappingManager.decodeMappings([voice.property, [:]]), nil)
        checkEqual(XiaomiHIDMappingManager.decodeMappings("invalid"), nil)
    }

    runTest("HID invalid recovery or unreadable snapshot prevents writes") {
        let url = recoveryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let device = MemoryHID([voice])
        let services = { [device.service("a")] }
        var messages: [String] = []
        let logger: (String) -> Void = { messages.append($0) }
        check(!apply(XiaomiHIDMappingManager(recoveryURL: nil, services: services, logger: logger)))
        check(messages.contains { $0.contains("cannot load recovery record: no storage location") },
              "missing diagnostics: \(messages)")
        let manager = XiaomiHIDMappingManager(recoveryURL: url, services: services, logger: logger)
        device.unreadable = true
        check(!apply(manager))
        device.unreadable = false
        let invalid = Data("{".utf8)
        try invalid.write(to: url)
        messages.removeAll()
        check(!apply(manager))
        check(messages.contains { $0.contains("cannot load recovery record") }, "missing diagnostics: \(messages)")
        check(!messages.contains { $0.contains(url.path) }, "log leaks recovery path: \(messages)")
        manager.restore()
        manager.recoverLeftovers()
        checkEqual(try Data(contentsOf: url), invalid)
        checkEqual(device.writes, 0)
    }

    runTest("HID recovery diagnostics log validation failures without leaking paths") {
        let url = recoveryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var messages: [String] = []
        let device = MemoryHID([voice])
        let manager = XiaomiHIDMappingManager(
            recoveryURL: url, services: { [device.service("a")] }, logger: { messages.append($0) }
        )
        try JSONEncoder().encode(XiaomiHIDRecoveryRecord(bootSession: "")).write(to: url)
        check(!apply(manager))
        check(messages.contains { $0.contains("failed validation") }, "missing diagnostics: \(messages)")
        check(!messages.contains { $0.contains(url.path) }, "log leaks recovery path: \(messages)")
        checkEqual(device.writes, 0)
    }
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

    runTest("xiaomi device callback context is reused across reopens and reconnects") {
        let fake = FakeHIDDevice()
        let monitor = XiaomiHIDMonitor(hooks: fake.hooks)
        monitor.running = true
        monitor.openDevice(fake.ref)
        guard let first = fake.registrations.first else {
            check(false, "device callback was not registered")
            return
        }
        let registration = Unmanaged<XiaomiDeviceRegistration>.fromOpaque(first.context).takeUnretainedValue()
        let weakRegistration = WeakBox(registration)

        // 1000 次 seize 重配式重开（同一设备句柄）
        for _ in 0..<1000 {
            monitor.closeDevice()
            monitor.openDevice(fake.ref)
        }
        check(fake.registrations.count == 1, "same handle must reuse one callback entry")
        check(fake.maxSizeCalls == 1, "report buffer must be allocated once")
        check(fake.registrations.allSatisfy { $0.buffer == first.buffer && $0.context == first.context },
              "reopen must reuse the same buffer and context")
        check(weakRegistration.value === registration, "registration must stay alive")

        // 200 次重连（每次都是新的设备对象句柄）
        for i in 0..<200 {
            let handle = UnsafeMutableRawPointer(bitPattern: 0x20000 + i * 0x100)!
            monitor.closeDevice()
            monitor.openDevice(handle)
        }
        check(fake.maxSizeCalls == 201, "each new device handle is measured once")
        let bufferCount = Set(fake.registrations.map { UInt(bitPattern: $0.buffer) }).count
        let contextCount = Set(fake.registrations.map { UInt(bitPattern: $0.context) }).count
        check(bufferCount == 1, "one buffer per monitor")
        check(contextCount == 1, "one callback context per monitor")
        check(weakRegistration.value === registration, "registration identity must not change")
        // deviceEntries 是假设备按设备对象记录的 IOKit 条目数；自身分配始终为 1 注册/1 上下文/1 缓冲。
        print("XIAOMI_RESOURCE reopens=1000 reconnects=200 deviceEntries=\(fake.registrations.count) buffers=\(bufferCount) contexts=\(contextCount) maxSizeCalls=\(fake.maxSizeCalls) open=\(fake.openCount) close=\(fake.closeCount)")
    }

    runTest("xiaomi device callback drops closed and stale-device events") {
        let fake = FakeHIDDevice()
        let monitor = XiaomiHIDMonitor(hooks: fake.hooks)
        let recorder = RecordingXiaomiMonitorDelegate()
        monitor.delegate = recorder
        monitor.running = true
        monitor.openDevice(fake.ref)
        guard let first = fake.registrations.first else {
            check(false, "device callback was not registered")
            return
        }
        let weakRegistration = WeakBox(Unmanaged<XiaomiDeviceRegistration>.fromOpaque(first.context).takeUnretainedValue())
        fake.deliverPress(first)
        checkEqual(recorder.events.filter { $0 == "voice:true" }.count, 1)

        // 关闭后上下文与缓冲仍存活，迟到回调安全丢弃
        monitor.closeDevice()
        check(weakRegistration.value != nil, "callback context must outlive close")
        let before = recorder.events.count
        fake.deliverPress(first)
        check(recorder.events.count == before, "closed device must not deliver")

        // 重连到新设备句柄后，旧设备条目的迟到回调不能进入新绑定
        let newHandle = UnsafeMutableRawPointer(bitPattern: 0x30000)!
        monitor.openDevice(newHandle)
        fake.deliverPress(first)
        check(recorder.events.count == before, "stale device entry must not reach the new binding")
        guard let live = fake.registrations.last, live.handle == newHandle else {
            check(false, "new device handle was not registered")
            return
        }
        fake.deliverPress(live)
        check(recorder.events.count == before + 1, "live binding must deliver exactly once")
    }

    runTest("xiaomi duplicate open and stop are idempotent") {
        let fake = FakeHIDDevice()
        let monitor = XiaomiHIDMonitor(hooks: fake.hooks)
        monitor.running = true
        monitor.openDevice(fake.ref)
        monitor.openDevice(fake.ref)
        check(fake.openCount == 1, "duplicate open must be a no-op")
        check(fake.registrations.count == 1, "duplicate open must not register twice")

        let recorder = RecordingXiaomiMonitorDelegate()
        monitor.delegate = recorder
        monitor.stop()
        check(!monitor.isRunning)
        let before = recorder.events.count
        if let reg = fake.registrations.first {
            fake.deliverPress(reg)
        }
        check(recorder.events.count == before, "stopped monitor must not deliver")

        // 停用释放了句柄记录：再次启动时同一句柄需要重新登记
        let registrationsAfterStop = fake.registrations.count
        monitor.running = true
        monitor.openDevice(fake.ref)
        check(fake.registrations.count == registrationsAfterStop + 1, "restart must register a fresh entry")
    }

    runTest("xiaomi monitor exit releases the registration") {
        let fake = FakeHIDDevice()
        var monitor: XiaomiHIDMonitor? = XiaomiHIDMonitor(hooks: fake.hooks)
        monitor!.running = true
        monitor!.openDevice(fake.ref)
        guard let reg = fake.registrations.first else {
            check(false, "device callback was not registered")
            return
        }
        let weakRegistration = WeakBox(Unmanaged<XiaomiDeviceRegistration>.fromOpaque(reg.context).takeUnretainedValue())
        monitor!.stop()
        monitor = nil
        check(weakRegistration.value == nil, "registration and report buffer must be released on exit")
    }

    runTest("xiaomi late removal after new match clears stale handle") {
        let fake = FakeHIDDevice()
        let monitor = XiaomiHIDMonitor(hooks: fake.hooks)
        let recorder = RecordingXiaomiMonitorDelegate()
        monitor.delegate = recorder
        monitor.running = true
        let oldHandle = fake.ref
        let newHandle = UnsafeMutableRawPointer(bitPattern: 0x40000)!
        monitor.handleDeviceMatched(handle: oldHandle)
        guard let oldEntry = fake.registration(for: oldHandle) else {
            check(false, "old device was not registered")
            return
        }
        let registration = Unmanaged<XiaomiDeviceRegistration>.fromOpaque(oldEntry.context).takeUnretainedValue()
        checkEqual(registration.registeredHandleCount, 1)

        // 新设备匹配先于旧设备移除回调到达。
        monitor.handleDeviceMatched(handle: newHandle)
        check(registration.registeredHandleCount == 2, "both handles are registered until removal")
        guard let newEntry = fake.registration(for: newHandle) else {
            check(false, "new device was not registered")
            return
        }
        fake.deliverPress(newEntry)
        checkEqual(recorder.events.filter { $0 == "voice:true" }.count, 1)

        // 旧设备的迟到移除只能清理旧句柄，不能解绑新设备或丢弃新事件。
        monitor.handleDeviceRemoved(handle: oldHandle)
        check(registration.registeredHandleCount == 1, "late removal must clear the stale handle")
        check(registration.boundDevice == newHandle, "old removal must not unbind the new device")
        fake.deliverPress(oldEntry)
        check(recorder.events.filter { $0 == "voice:true" }.count == 1, "stale entry must stay dropped")
        fake.deliverRelease(newEntry)
        fake.deliverPress(newEntry)
        check(recorder.events.filter { $0 == "voice:true" }.count == 2, "new device must keep delivering")
        checkEqual(recorder.events.filter { $0 == "voice:false" }.count, 1)
    }

    runTest("xiaomi interleaved matches and late removals stay bounded") {
        let fake = FakeHIDDevice()
        let monitor = XiaomiHIDMonitor(hooks: fake.hooks)
        let recorder = RecordingXiaomiMonitorDelegate()
        monitor.delegate = recorder
        monitor.running = true
        var previous = fake.ref
        monitor.handleDeviceMatched(handle: previous)
        guard let firstEntry = fake.registration(for: previous) else {
            check(false, "first device was not registered")
            return
        }
        let registration = Unmanaged<XiaomiDeviceRegistration>.fromOpaque(firstEntry.context).takeUnretainedValue()
        let iterations = 1200
        for i in 0..<iterations {
            let next = UnsafeMutableRawPointer(bitPattern: 0x50000 + i * 0x10)!
            monitor.handleDeviceMatched(handle: next)
            if registration.registeredHandleCount != 2 {
                check(false, "iteration \(i): expected 2 handles, got \(registration.registeredHandleCount)")
                return
            }
            monitor.handleDeviceRemoved(handle: previous)
            if registration.registeredHandleCount != 1 {
                check(false, "iteration \(i): expected 1 handle, got \(registration.registeredHandleCount)")
                return
            }
            guard let entry = fake.registration(for: next) else {
                check(false, "iteration \(i): new device was not registered")
                return
            }
            fake.deliverPress(entry)
            fake.deliverRelease(entry)
            previous = next
        }
        check(recorder.events.filter { $0 == "voice:true" }.count == iterations, "each new device delivers one press")
        check(recorder.events.filter { $0 == "voice:false" }.count == iterations, "each new device delivers one release")
        monitor.handleDeviceRemoved(handle: previous)
        check(registration.registeredHandleCount == 0, "all handles are cleared after final removal")
    }

    runTest("xiaomi reused handle registers a fresh entry only after removal") {
        let fake = FakeHIDDevice()
        let monitor = XiaomiHIDMonitor(hooks: fake.hooks)
        let recorder = RecordingXiaomiMonitorDelegate()
        monitor.delegate = recorder
        monitor.running = true
        let handle = fake.ref
        monitor.handleDeviceMatched(handle: handle)
        let initialCount = fake.registrations.count
        monitor.closeDevice()
        monitor.openDevice(handle)
        check(fake.registrations.count == initialCount, "same handle reopen must reuse its entry")

        monitor.handleDeviceRemoved(handle: handle)
        monitor.handleDeviceMatched(handle: handle)
        check(fake.registrations.count == initialCount + 1, "reused handle after removal needs a fresh entry")
        guard let entry = fake.registration(for: handle) else {
            check(false, "reused handle was not registered")
            return
        }
        fake.deliverPress(entry)
        check(recorder.events.filter { $0 == "voice:true" }.count == 1, "reused handle must deliver once")
    }

    runTest("xiaomi same-device reopen delivers input once") {
        let fake = FakeHIDDevice()
        let monitor = XiaomiHIDMonitor(hooks: fake.hooks)
        let recorder = RecordingXiaomiMonitorDelegate()
        monitor.delegate = recorder
        monitor.running = true
        let handle = fake.ref
        monitor.handleDeviceMatched(handle: handle)
        guard let entry = fake.registration(for: handle) else {
            check(false, "device was not registered")
            return
        }
        fake.deliverPress(entry)
        checkEqual(recorder.events.filter { $0 == "voice:true" }.count, 1)
        monitor.closeDevice()
        monitor.openDevice(handle)
        check(fake.registrations.count == 1, "reopen must not register a second entry")
        fake.deliverPress(entry)
        check(recorder.events.filter { $0 == "voice:true" }.count == 2, "reopened device must deliver exactly once")
    }

    runTest("xiaomi report buffer follows larger device limits") {
        let fake = FakeHIDDevice()
        let monitor = XiaomiHIDMonitor(hooks: fake.hooks)
        let recorder = RecordingXiaomiMonitorDelegate()
        monitor.delegate = recorder
        monitor.running = true
        let smallHandle = fake.ref
        let largeHandle = UnsafeMutableRawPointer(bitPattern: 0x60000)!
        let smallerHandle = UnsafeMutableRawPointer(bitPattern: 0x61000)!
        fake.reportSizes[UInt(bitPattern: largeHandle)] = 4096
        fake.reportSizes[UInt(bitPattern: smallerHandle)] = 128
        monitor.handleDeviceMatched(handle: smallHandle)
        guard let smallEntry = fake.registration(for: smallHandle) else {
            check(false, "small device was not registered")
            return
        }
        check(smallEntry.length == 64, "first device sizes the buffer to its limit")

        monitor.handleDeviceMatched(handle: largeHandle)
        guard let largeEntry = fake.registration(for: largeHandle) else {
            check(false, "large device was not registered")
            return
        }
        check(largeEntry.length == 4096, "larger later device gets a larger buffer")
        check(largeEntry.buffer != smallEntry.buffer, "growth must allocate a new buffer")
        check(Set(fake.registrations.map { UInt(bitPattern: $0.buffer) }).count == 2, "old buffer is retained for old entries")
        fake.deliverPress(largeEntry)
        check(recorder.events.filter { $0 == "voice:true" }.count == 1, "larger device must deliver input")

        monitor.handleDeviceRemoved(handle: smallHandle)
        monitor.handleDeviceMatched(handle: smallerHandle)
        guard let smallerEntry = fake.registration(for: smallerHandle) else {
            check(false, "smaller device was not registered")
            return
        }
        check(smallerEntry.length == 4096, "buffer is never shrunk")
        check(smallerEntry.buffer == largeEntry.buffer, "smaller device reuses the grown buffer")
    }

    runTest("xiaomi stop clears handles and drops late callbacks") {
        let fake = FakeHIDDevice()
        let monitor = XiaomiHIDMonitor(hooks: fake.hooks)
        let recorder = RecordingXiaomiMonitorDelegate()
        monitor.delegate = recorder
        monitor.running = true
        let oldHandle = fake.ref
        let newHandle = UnsafeMutableRawPointer(bitPattern: 0x70000)!
        monitor.handleDeviceMatched(handle: oldHandle)
        monitor.handleDeviceMatched(handle: newHandle)
        guard let oldEntry = fake.registration(for: oldHandle),
              let newEntry = fake.registration(for: newHandle) else {
            check(false, "devices were not registered")
            return
        }
        let registration = Unmanaged<XiaomiDeviceRegistration>.fromOpaque(newEntry.context).takeUnretainedValue()
        monitor.stop()
        check(registration.registeredHandleCount == 0, "stop must clear every handle record")
        let before = recorder.events.count
        fake.deliverPress(oldEntry)
        fake.deliverPress(newEntry)
        monitor.handleDeviceRemoved(handle: oldHandle)
        monitor.handleDeviceRemoved(handle: newHandle)
        check(recorder.events.count == before, "stopped monitor must drop late callbacks")

        let countBeforeRestart = fake.registrations.count
        monitor.running = true
        monitor.handleDeviceMatched(handle: newHandle)
        check(fake.registrations.count == countBeforeRestart + 1, "restart must register a fresh entry")
    }
}
