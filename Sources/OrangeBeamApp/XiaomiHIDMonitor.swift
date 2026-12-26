import Foundation
import IOKit.hid
import OrangeBeamCore

enum XiaomiHIDConnectionState: Equatable {
    case stopped
    case waiting
    case connected(name: String)
    case failed(String)
}

protocol XiaomiHIDMonitorDelegate: AnyObject {
    func xiaomiMonitor(_ monitor: XiaomiHIDMonitor, didChange state: XiaomiHIDConnectionState)
    func xiaomiMonitor(_ monitor: XiaomiHIDMonitor, didPress button: XiaomiButton)
    func xiaomiMonitor(_ monitor: XiaomiHIDMonitor, didRelease button: XiaomiButton)
    func xiaomiMonitorVoiceKey(_ monitor: XiaomiHIDMonitor, pressed: Bool)
}

private let xiaomiDeviceMatchedCallback: IOHIDDeviceCallback = { context, _, _, device in
    guard let context else { return }
    let monitor = Unmanaged<XiaomiHIDMonitor>.fromOpaque(context).takeUnretainedValue()
    monitor.handleDeviceMatched(device)
}

private let xiaomiDeviceRemovedCallback: IOHIDDeviceCallback = { context, _, _, device in
    guard let context else { return }
    let monitor = Unmanaged<XiaomiHIDMonitor>.fromOpaque(context).takeUnretainedValue()
    monitor.handleDeviceRemoved(device)
}

private let xiaomiInputReportCallback: IOHIDReportCallback = { context, result, sender, _, reportID, report, reportLength in
    guard result == kIOReturnSuccess, let context else { return }
    let monitor = Unmanaged<XiaomiHIDMonitor>.fromOpaque(context).takeUnretainedValue()
    guard monitor.matches(sender) else { return }
    monitor.handleInputReport(source: .manager, reportID: reportID, report: report, length: Int(reportLength))
}

private let xiaomiDeviceInputReportCallback: IOHIDReportCallback = { context, result, sender, _, reportID, report, reportLength in
    guard result == kIOReturnSuccess, let context else { return }
    let registration = Unmanaged<XiaomiDeviceRegistration>.fromOpaque(context).takeUnretainedValue()
    // A callback entry belongs to the device object it was registered on and
    // can still fire after close. Deliver only while this registration is
    // bound to that exact device, so an entry left on a removed or replaced
    // device cannot inject reports into the current connection.
    guard let monitor = registration.monitor, registration.boundDevice == sender else { return }
    monitor.handleInputReport(source: .device, reportID: reportID, report: report, length: Int(reportLength))
}

/// Device-level IOKit calls. The live values call IOKit directly; tests
/// substitute a fake device that can deliver a report after unregistration.
/// Devices travel as opaque handles so a fake never fabricates an IOHIDDevice.
struct XiaomiHIDDeviceHooks {
    var open: (UnsafeMutableRawPointer, Bool) -> IOReturn = { handle, seize in
        IOHIDDeviceOpen(
            Unmanaged<IOHIDDevice>.fromOpaque(handle).takeUnretainedValue(),
            IOOptionBits(seize ? kIOHIDOptionsTypeSeizeDevice : kIOHIDOptionsTypeNone)
        )
    }
    var close: (UnsafeMutableRawPointer) -> Void = { handle in
        IOHIDDeviceClose(Unmanaged<IOHIDDevice>.fromOpaque(handle).takeUnretainedValue(), IOOptionBits(kIOHIDOptionsTypeNone))
    }
    var stringProperty: (UnsafeMutableRawPointer, CFString) -> String? = { handle, key in
        IOHIDDeviceGetProperty(Unmanaged<IOHIDDevice>.fromOpaque(handle).takeUnretainedValue(), key) as? String
    }
    var maxInputReportSize: (UnsafeMutableRawPointer) -> Int = { handle in
        let device = Unmanaged<IOHIDDevice>.fromOpaque(handle).takeUnretainedValue()
        return (IOHIDDeviceGetProperty(device, kIOHIDMaxInputReportSizeKey as CFString) as? NSNumber)?.intValue ?? 4096
    }
    var registerReport: (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt8>, Int, IOHIDReportCallback?, UnsafeMutableRawPointer?) -> Void = { handle, buffer, length, callback, context in
        IOHIDDeviceRegisterInputReportCallback(Unmanaged<IOHIDDevice>.fromOpaque(handle).takeUnretainedValue(), buffer, length, callback, context)
    }
    var schedule: (UnsafeMutableRawPointer, CFRunLoop) -> Void = { handle, loop in
        IOHIDDeviceScheduleWithRunLoop(Unmanaged<IOHIDDevice>.fromOpaque(handle).takeUnretainedValue(), loop, CFRunLoopMode.commonModes.rawValue)
    }
    var unschedule: (UnsafeMutableRawPointer, CFRunLoop) -> Void = { handle, loop in
        IOHIDDeviceUnscheduleFromRunLoop(Unmanaged<IOHIDDevice>.fromOpaque(handle).takeUnretainedValue(), loop, CFRunLoopMode.commonModes.rawValue)
    }
    static let live = XiaomiHIDDeviceHooks()
}

/// Keeps the device-level report buffer alive for as long as the device is
/// scheduled. macOS 27 can stop delivering IOHIDManager reports after the
/// native UserKeyMapping table is written; the device callback is the reliable
/// path there. Both callbacks are registered and deduplicated.
final class XiaomiDeviceRegistration {
    weak var monitor: XiaomiHIDMonitor?
    private var buffer: UnsafeMutablePointer<UInt8>?
    private var length = 0
    /// Buffers replaced by a larger device stay alive while an older device
    /// entry registered with them can still fire. Sizes only grow, so this is
    /// bounded by the number of distinct size increases.
    private var retiredBuffers: [UnsafeMutablePointer<UInt8>] = []
    private let loop: CFRunLoop
    private let hooks: XiaomiHIDDeviceHooks
    /// Device handle the callback currently delivers for; nil while closed.
    private(set) var boundDevice: UnsafeMutableRawPointer?
    /// Device objects whose callback set already holds this registration's
    /// entry. IOKit keeps that entry after close (the stale entry behind the
    /// 1.0.1 crash), so reopening the same handle only reschedules it; a
    /// second entry would deliver every report twice. Entries die with their
    /// device object, so the set is pruned on removal and teardown.
    private var registeredHandles: Set<UnsafeMutableRawPointer> = []
    var registeredHandleCount: Int { registeredHandles.count }

    init(monitor: XiaomiHIDMonitor, loop: CFRunLoop, hooks: XiaomiHIDDeviceHooks = .live) {
        self.monitor = monitor
        self.loop = loop
        self.hooks = hooks
    }

    /// Arms the single callback context for `device`. The buffer and context
    /// are allocated once with the registration and stay valid until the
    /// monitor tears down; nothing is freed on close.
    func bind(to device: UnsafeMutableRawPointer, monitor: XiaomiHIDMonitor) {
        self.monitor = monitor
        boundDevice = device
        if registeredHandles.insert(device).inserted {
            let required = max(64, hooks.maxInputReportSize(device))
            if required > length {
                if let buffer { retiredBuffers.append(buffer) }
                buffer = .allocate(capacity: required)
                length = required
            }
            hooks.registerReport(device, buffer!, length, xiaomiDeviceInputReportCallback, Unmanaged.passUnretained(self).toOpaque())
        }
        hooks.schedule(device, loop)
    }

    /// Disarms delivery without releasing the context or buffer, so a late
    /// callback from an already-scheduled device is a safe no-op.
    func unbind(from device: UnsafeMutableRawPointer) {
        monitor = nil
        boundDevice = nil
        hooks.unschedule(device, loop)
    }

    /// The device object is gone; a future object reusing its handle needs a
    /// fresh callback entry.
    func forget(_ device: UnsafeMutableRawPointer) {
        registeredHandles.remove(device)
    }

    func forgetAll() {
        registeredHandles.removeAll()
    }

    deinit {
        buffer?.deallocate()
        retiredBuffers.forEach { $0.deallocate() }
    }
}

protocol XiaomiMonitoring: AnyObject {
    var delegate: XiaomiHIDMonitorDelegate? { get set }
    var isRunning: Bool { get }
    var isConnected: Bool { get }
    var seizeEnabled: Bool { get }
    func setSeizeEnabled(_ enabled: Bool)
    func start()
    func stop()
}

/// Pair equivalent reports across callbacks, even when a release arrives
/// before the second copy of a press. Same-path taps are never debounced.
struct XiaomiReportFilter {
    enum Source { case manager, device }
    private var leading: Source?
    private var pending: [(usages: Set<UInt16>, time: UInt64)] = []

    mutating func accept(_ usages: Set<UInt16>, from source: Source, at now: UInt64) -> Bool {
        pending.removeAll { now &- $0.time >= 50_000_000 }
        if leading != source {
            if let index = pending.firstIndex(where: { $0.usages == usages }) {
                pending.removeFirst(index + 1)
                return false
            }
            pending.removeAll()
            leading = source
        }
        if pending.count >= 32 { pending.removeFirst() }
        pending.append((usages, now))
        return true
    }
}

final class XiaomiHIDMonitor: XiaomiMonitoring {
    weak var delegate: XiaomiHIDMonitorDelegate?
    private(set) var seizeEnabled: Bool

    private var manager: IOHIDManager?
    private var device: UnsafeMutableRawPointer?
    /// One registration (context + report buffer) reused for every open of
    /// this monitor. IOKit can keep calling a device's callback entry after
    /// close, so the context and buffer must outlive the device; reusing a
    /// single registration keeps that bounded for the monitor's lifetime.
    private var deviceRegistration: XiaomiDeviceRegistration?
    /// Internal so tests can drive the device path without an IOHIDManager.
    var running = false
    private var activeUsages: Set<UInt16> = []
    private var state: XiaomiHIDConnectionState = .stopped
    private var reports = XiaomiReportFilter()
    private var receivedReport = false
    private let hooks: XiaomiHIDDeviceHooks

    init(hooks: XiaomiHIDDeviceHooks = .live) {
        self.hooks = hooks
        seizeEnabled = false
    }

    deinit {
        closeDevice()
        teardown()
    }

    var isConnected: Bool {
        if case .connected = state { return true }
        return false
    }

    var isRunning: Bool { running }

    var deviceName: String? {
        if case .connected(let name) = state { return name }
        return nil
    }

    func start() {
        guard !running else { return }
        guard IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted else {
            logStandardError("XIAOMI HID input monitoring not granted")
            updateState(.failed("输入监控未授权 · 请在「系统」页授权"))
            return
        }
        running = true
        activeUsages = []

        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [String: Any] = [
            kIOHIDVendorIDKey: XiaomiHIDMappingPolicy.vendorID,
            kIOHIDProductIDKey: XiaomiHIDMappingPolicy.productID,
        ]
        IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, xiaomiDeviceMatchedCallback, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, xiaomiDeviceRemovedCallback, context)

        IOHIDManagerRegisterInputReportCallback(manager, xiaomiInputReportCallback, context)

        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        self.manager = manager

        let openResult = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard openResult == kIOReturnSuccess else {
            running = false
            teardown()
            logStandardError("XIAOMI HID manager open failed: \(openResult)")
            updateState(.failed("无法打开 HID 管理器"))
            return
        }
        updateState(.waiting)
        if let set = IOHIDManagerCopyDevices(manager) {
            let count = CFSetGetCount(set)
            var values = [UnsafeRawPointer?](repeating: nil, count: count)
            CFSetGetValues(set, &values)
            for raw in values {
                guard let raw else { continue }
                let device = Unmanaged<IOHIDDevice>.fromOpaque(raw).takeUnretainedValue()
                handleDeviceMatched(device)
            }
        }
    }

    func stop() {
        running = false
        closeDevice()
        teardown()
        updateState(.stopped)
    }

    func setSeizeEnabled(_ enabled: Bool) {
        guard seizeEnabled != enabled else { return }
        seizeEnabled = enabled
        // Reopen only this device. Restarting the manager here would cause
        // another connection callback and recursively reapply the mapping.
        if running, let device {
            closeDevice()
            openDevice(device)
        }
    }

    fileprivate func matches(_ sender: UnsafeMutableRawPointer?) -> Bool {
        guard let device, let sender else { return false }
        if sender == device { return true }
        guard let manager else { return false }
        return sender == Unmanaged.passUnretained(manager).toOpaque()
    }

    fileprivate func handleDeviceMatched(_ device: IOHIDDevice) {
        handleDeviceMatched(handle: Unmanaged.passUnretained(device).toOpaque())
    }

    func handleDeviceMatched(handle: UnsafeMutableRawPointer) {
        guard running else { return }
        // IOHIDManagerCopyDevices and the manager matching callback can both
        // report the same device during startup. Re-opening it would tear down
        // a registration that is already delivering reports.
        if let current = self.device, current == handle { return }
        if self.device != nil {
            closeDevice()
            updateState(.waiting)
        }
        openDevice(handle)
    }

    func openDevice(_ device: UnsafeMutableRawPointer) {
        // Reopening the device that is already bound must not open it twice or
        // register a second callback entry.
        if self.device == device, deviceRegistration?.boundDevice == device { return }
        var result = hooks.open(device, seizeEnabled)
        if result != kIOReturnSuccess && seizeEnabled {
            logStandardError("XIAOMI HID seize failed: \(result); retrying without seize")
            seizeEnabled = false
            result = hooks.open(device, false)
        }
        guard result == kIOReturnSuccess else {
            logStandardError("XIAOMI HID device open failed: \(result)")
            updateState(.failed("无法打开小米遥控器"))
            return
        }
        logStandardError("XIAOMI HID device opened seize=\(seizeEnabled) result=\(result)")
        self.device = device
        receivedReport = false
        let registration: XiaomiDeviceRegistration
        if let existing = deviceRegistration {
            registration = existing
        } else {
            registration = XiaomiDeviceRegistration(monitor: self, loop: CFRunLoopGetMain(), hooks: hooks)
            deviceRegistration = registration
        }
        // Register the device-level path before the coordinator writes the
        // UserKeyMapping table, because that write can silence manager reports
        // on macOS 27.
        registration.bind(to: device, monitor: self)
        let name = hooks.stringProperty(device, kIOHIDProductKey as CFString) ?? "小米遥控器"
        if !isConnected { updateState(.connected(name: name)) }
    }

    fileprivate func handleDeviceRemoved(_ device: IOHIDDevice) {
        handleDeviceRemoved(handle: Unmanaged.passUnretained(device).toOpaque())
    }

    func handleDeviceRemoved(handle: UnsafeMutableRawPointer) {
        // The device object is gone, so its callback entry is gone too; a
        // future device reusing the same handle needs a fresh entry. Forget it
        // even when a newer device was matched before this removal arrived, or
        // the stale handle would stay in the set forever.
        deviceRegistration?.forget(handle)
        guard let current = self.device, current == handle else { return }
        closeDevice()
        if running {
            updateState(.waiting)
        }
    }

    fileprivate func handleInputReport(source: XiaomiReportFilter.Source, reportID: UInt32, report: UnsafeMutablePointer<UInt8>, length: Int) {
        guard running, isConnected, device != nil, length > 0 else { return }
        let data = Data(bytes: report, count: length)
        guard var usages = RemoteHIDReportParser.usages(reportID: reportID, data: data) else { return }
        if usages.remove(XiaomiVoiceUsage.letterI) != nil { usages.insert(XiaomiVoiceUsage.f5) }
        guard reports.accept(usages, from: source, at: DispatchTime.now().uptimeNanoseconds) else { return }
        if !receivedReport {
            receivedReport = true
            logStandardError("XIAOMI HID first report received id=\(reportID) length=\(length)")
        }
        let pressed = usages.subtracting(activeUsages)
        let released = activeUsages.subtracting(usages)
        activeUsages = usages
        guard !pressed.isEmpty || !released.isEmpty else { return }

        // Both registrations use the main run loop. Deliver synchronously so
        // no queued edge can outlive the registration that produced it.
        for usage in pressed.sorted() {
            if XiaomiVoiceUsage.isVoiceUsage(usage) {
                delegate?.xiaomiMonitorVoiceKey(self, pressed: true)
            } else if let button = XiaomiButton.usageMap[usage] {
                delegate?.xiaomiMonitor(self, didPress: button)
            }
        }
        for usage in released.sorted() {
            if XiaomiVoiceUsage.isVoiceUsage(usage) {
                delegate?.xiaomiMonitorVoiceKey(self, pressed: false)
            } else if let button = XiaomiButton.usageMap[usage] {
                delegate?.xiaomiMonitor(self, didRelease: button)
            }
        }
    }

    private func updateState(_ newState: XiaomiHIDConnectionState) {
        state = newState
        let notify = { [weak self] in
            guard let self else { return }
            self.delegate?.xiaomiMonitor(self, didChange: newState)
        }
        if Thread.isMainThread {
            notify()
        } else {
            DispatchQueue.main.async(execute: notify)
        }
    }

    func closeDevice() {
        activeUsages.removeAll()
        reports = XiaomiReportFilter()
        guard let device else { return }
        deviceRegistration?.unbind(from: device)
        hooks.close(device)
        self.device = nil
    }

    private func teardown() {
        deviceRegistration?.forgetAll()
        if let manager {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            self.manager = nil
        }
    }
}
