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

private let xiaomiDeviceInputReportCallback: IOHIDReportCallback = { context, result, _, _, reportID, report, reportLength in
    guard result == kIOReturnSuccess, let context else { return }
    let registration = Unmanaged<XiaomiDeviceRegistration>.fromOpaque(context).takeUnretainedValue()
    registration.monitor?.handleInputReport(source: .device, reportID: reportID, report: report, length: Int(reportLength))
}

/// Keeps the device-level report buffer alive for as long as the device is
/// scheduled. macOS 27 can stop delivering IOHIDManager reports after the
/// native UserKeyMapping table is written; the device callback is the reliable
/// path there. Both callbacks are registered and deduplicated.
private final class XiaomiDeviceRegistration {
    weak var monitor: XiaomiHIDMonitor?
    private let buffer: UnsafeMutablePointer<UInt8>
    private let length: Int
    private let loop: CFRunLoop

    init(monitor: XiaomiHIDMonitor, device: IOHIDDevice, loop: CFRunLoop) {
        self.monitor = monitor
        self.loop = loop
        let maxLength = (IOHIDDeviceGetProperty(device, kIOHIDMaxInputReportSizeKey as CFString) as? NSNumber)?.intValue ?? 4096
        self.length = max(64, maxLength)
        self.buffer = .allocate(capacity: length)
    }

    func register(on device: IOHIDDevice) {
        IOHIDDeviceRegisterInputReportCallback(
            device,
            buffer,
            length,
            xiaomiDeviceInputReportCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )
        IOHIDDeviceScheduleWithRunLoop(device, loop, CFRunLoopMode.commonModes.rawValue)
    }

    func unregister(from device: IOHIDDevice) {
        monitor = nil
        IOHIDDeviceRegisterInputReportCallback(device, buffer, length, nil, Unmanaged.passUnretained(self).toOpaque())
        IOHIDDeviceUnscheduleFromRunLoop(device, loop, CFRunLoopMode.commonModes.rawValue)
    }

    deinit { buffer.deallocate() }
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
    private var device: IOHIDDevice?
    private var deviceRegistration: XiaomiDeviceRegistration?
    private var running = false
    private var activeUsages: Set<UInt16> = []
    private var state: XiaomiHIDConnectionState = .stopped
    private var reports = XiaomiReportFilter()
    private var receivedReport = false

    init() {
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
        if sender == Unmanaged.passUnretained(device).toOpaque() { return true }
        guard let manager else { return false }
        return sender == Unmanaged.passUnretained(manager).toOpaque()
    }

    fileprivate func handleDeviceMatched(_ device: IOHIDDevice) {
        guard running else { return }
        // IOHIDManagerCopyDevices and the manager matching callback can both
        // report the same device during startup. Re-opening it would tear down
        // a registration that is already delivering reports.
        if let current = self.device, CFEqual(current, device) { return }
        if self.device != nil {
            closeDevice()
            updateState(.waiting)
        }
        openDevice(device)
    }

    private func openDevice(_ device: IOHIDDevice) {
        var result = IOHIDDeviceOpen(device, IOOptionBits(seizeEnabled ? kIOHIDOptionsTypeSeizeDevice : kIOHIDOptionsTypeNone))
        if result != kIOReturnSuccess && seizeEnabled {
            logStandardError("XIAOMI HID seize failed: \(result); retrying without seize")
            seizeEnabled = false
            result = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        guard result == kIOReturnSuccess else {
            logStandardError("XIAOMI HID device open failed: \(result)")
            updateState(.failed("无法打开小米遥控器"))
            return
        }
        logStandardError("XIAOMI HID device opened seize=\(seizeEnabled) result=\(result)")
        self.device = device
        receivedReport = false
        let registration = XiaomiDeviceRegistration(monitor: self, device: device, loop: CFRunLoopGetMain())
        self.deviceRegistration = registration
        // Register the device-level path before the coordinator writes the
        // UserKeyMapping table, because that write can silence manager reports
        // on macOS 27.
        registration.register(on: device)
        let name = (IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String) ?? "小米遥控器"
        if !isConnected { updateState(.connected(name: name)) }
    }

    fileprivate func handleDeviceRemoved(_ device: IOHIDDevice) {
        guard let current = self.device, CFEqual(current, device) else { return }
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

    private func closeDevice() {
        activeUsages.removeAll()
        reports = XiaomiReportFilter()
        guard let device else { return }
        deviceRegistration?.unregister(from: device)
        deviceRegistration = nil
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        self.device = nil
    }

    private func teardown() {
        if let manager {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            self.manager = nil
        }
    }
}
