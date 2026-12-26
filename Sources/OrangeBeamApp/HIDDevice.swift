import Foundation
import IOKit
import IOKit.hid
import OrangeBeamCore

/// One HID interface of a first-generation Spotlight, as macOS exposes it.
/// Every device the manager reports is one top-level HID collection, so the
/// vendor interface and the mouse/keyboard interfaces appear separately.
struct HIDInterfaceInfo {
    var vendorId: UInt16
    var productId: UInt16
    var usagePage: UInt16
    var usage: UInt16
    var isBluetooth: Bool
    var transport: String
    var product: String
    var locationId: UInt32
    var interfaceNumber: Int?
    var device: IOHIDDevice
}

/// The main run loop owns one manager for the process. Reconnects take a
/// snapshot of its current devices without recursively running AppKit.
private var spotlightManager: IOHIDManager?

private func property(_ device: IOHIDDevice, _ key: String) -> CFTypeRef? {
    IOHIDDeviceGetProperty(device, key as CFString)
}

private func intProperty(_ device: IOHIDDevice, _ key: String) -> Int? {
    (property(device, key) as? NSNumber)?.intValue
}

private func stringProperty(_ device: IOHIDDevice, _ key: String) -> String? {
    property(device, key) as? String
}

/// Enumerate every Spotlight HID collection, in a stable order.
func enumerateSpotlightInterfaces() throws -> [HIDInterfaceInfo] {
    precondition(Thread.isMainThread, "HID enumeration requires the main thread")
    let manager: IOHIDManager
    if let existing = spotlightManager {
        manager = existing
    } else {
        manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, [kIOHIDVendorIDKey: LOGITECH_VENDOR] as CFDictionary)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        spotlightManager = manager
    }

    var interfaces: [HIDInterfaceInfo] = []
    if let set = IOHIDManagerCopyDevices(manager) {
        let count = CFSetGetCount(set)
        var values = [UnsafeRawPointer?](repeating: nil, count: count)
        CFSetGetValues(set, &values)
        for raw in values {
            guard let raw else { continue }
            let device = Unmanaged<IOHIDDevice>.fromOpaque(raw).takeUnretainedValue()
            guard let vendorId = intProperty(device, kIOHIDVendorIDKey) else { continue }
            guard let productId = intProperty(device, kIOHIDProductIDKey) else { continue }
            let vendor = UInt16(truncatingIfNeeded: vendorId)
            let product = UInt16(truncatingIfNeeded: productId)
            guard isSpotlight(vendor: vendor, product: product) else { continue }
            let transport = stringProperty(device, kIOHIDTransportKey) ?? "?"
            interfaces.append(
                HIDInterfaceInfo(
                    vendorId: vendor,
                    productId: product,
                    usagePage: UInt16(truncatingIfNeeded: intProperty(device, kIOHIDPrimaryUsagePageKey) ?? 0),
                    usage: UInt16(truncatingIfNeeded: intProperty(device, kIOHIDPrimaryUsageKey) ?? 0),
                    isBluetooth: transport == "Bluetooth",
                    transport: transport,
                    product: stringProperty(device, kIOHIDProductKey) ?? "Spotlight",
                    locationId: UInt32(truncatingIfNeeded: intProperty(device, kIOHIDLocationIDKey) ?? 0),
                    interfaceNumber: intProperty(device, "InterfaceNumber")
                        ?? intProperty(device, "USB Interface Number"),
                    device: device
                )
            )
        }
    }
    interfaces.sort { left, right in
        if left.locationId != right.locationId { return left.locationId < right.locationId }
        if left.usagePage != right.usagePage { return left.usagePage < right.usagePage }
        return left.usage < right.usage
    }
    return interfaces
}

/// Input report callbacks carry the report data as the device sends it. hidapi
/// exposes the report ID in the first byte, so a report whose ID is missing
/// from the payload is rebuilt with that byte in front.
private let hidInputReportCallback: IOHIDReportCallback = { context, _, _, _, reportId, report, reportLength in
    guard let context, reportLength >= 0 else { return }
    let session = Unmanaged<HIDDeviceSession>.fromOpaque(context).takeUnretainedValue()
    session.receive(reportId: reportId, report: report, count: Int(reportLength))
}

private let hidRemovalCallback: IOHIDCallback = { context, _, _ in
    guard let context else { return }
    Unmanaged<HIDDeviceSession>.fromOpaque(context).takeUnretainedValue().removed()
}

protocol RemoteDeviceSession: AnyObject {
    func readReport(_ milliseconds: Int) throws -> [UInt8]?
    func write(_ bytes: [UInt8]) throws
    func checkTransaction() throws
    func close()
    /// Interrupts a blocked `readReport` so the worker can re-check stop,
    /// inbox and Secure Input state. Must be a requirement (not only an
    /// extension method) so existential calls reach the real session.
    func wakeRead()
}

extension RemoteDeviceSession {
    /// Sessions without an interruptible read keep their timeout unchanged.
    func wakeRead() {}
}

/// Overflow ends the stream instead of silently dropping a button transition.
final class HIDReportQueue {
    static let capacity = 256
    private let condition = NSCondition()
    private var pending: [[UInt8]] = []
    private var failure: String?
    /// Set by `wake()`; consumed by the next `read` so a wake that lands just
    /// before the wait starts cannot be lost.
    private var wakePending = false

    func receive(_ bytes: [UInt8]) {
        condition.lock()
        defer { condition.unlock() }
        guard failure == nil else { return }
        if pending.count == Self.capacity {
            endLocked("Spotlight 输入队列溢出，请重新连接。")
        } else {
            pending.append(bytes)
            condition.signal()
        }
    }

    func end(_ reason: String) {
        condition.lock()
        if failure == nil { endLocked(reason) }
        condition.unlock()
    }

    /// Wakes a blocked `read` early. It returns nil unless a report is queued,
    /// so callers still drain the inbox before waiting again.
    func wake() {
        condition.lock()
        wakePending = true
        condition.broadcast()
        condition.unlock()
    }

    private func endLocked(_ reason: String) {
        failure = reason
        pending.removeAll()
        condition.broadcast()
    }

    func check() throws {
        condition.lock()
        defer { condition.unlock() }
        if let failure { throw MessageError(failure) }
    }

    func read(_ milliseconds: Int) throws -> [UInt8]? {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(Double(max(milliseconds, 1)) / 1000)
        while pending.isEmpty && failure == nil && !wakePending {
            if !condition.wait(until: deadline) { break }
        }
        wakePending = false
        if let failure { throw MessageError(failure) }
        return pending.isEmpty ? nil : pending.removeFirst()
    }
}

/// One open Spotlight interface. Reports are delivered by a dedicated thread's
/// run loop, exactly as IOKit requires; reads are served from a condition-guarded
/// queue so the HID++ transport can stay synchronous.
final class HIDDeviceSession: RemoteDeviceSession {
    let device: IOHIDDevice
    private let bufferSize: Int
    private let reportBuffer: UnsafeMutablePointer<UInt8>
    private let condition = NSCondition()
    private let reports = HIDReportQueue()
    private var closed = false
    private var runLoop: CFRunLoop?
    private var threadFinished = false
    /// Learned once per interface: whether IOHIDDeviceSetReport wants the report
    /// ID byte in the buffer (the documented form) or stripped from it.
    private var payloadOmitsReportId: Bool?

    init(device: IOHIDDevice) throws {
        self.device = device
        let maxInput = (IOHIDDeviceGetProperty(device, kIOHIDMaxInputReportSizeKey as CFString) as? NSNumber)?.intValue ?? 64
        let size = max(64, maxInput)
        self.bufferSize = size
        self.reportBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        self.reportBuffer.initialize(repeating: 0, count: size)

        // Never seize the interface: the device must keep navigating slides
        // while diagnostics only observe its reports.
        let status = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        guard status == kIOReturnSuccess else {
            reportBuffer.deallocate()
            throw MessageError(
                "Cannot open Spotlight: IOReturn " + String(format: "0x%08x", Int(status))
                    + ". Wake the remote and check Input Monitoring permission."
            )
        }

        let worker = Thread { [weak self] in
            self?.runInputLoop()
        }
        worker.name = "orange-beam HID input"
        worker.start()

        condition.lock()
        let deadline = Date().addingTimeInterval(2.0)
        while runLoop == nil && !threadFinished && Date() < deadline {
            condition.wait(until: min(deadline, Date().addingTimeInterval(0.02)))
        }
        let scheduled = runLoop != nil
        condition.unlock()
        if !scheduled {
            close()
            throw MessageError("Cannot schedule the Spotlight interface on a run loop; retry after reconnecting it.")
        }
    }

    private func runInputLoop() {
        guard let loop = CFRunLoopGetCurrent() else {
            condition.lock()
            threadFinished = true
            condition.broadcast()
            condition.unlock()
            return
        }
        IOHIDDeviceRegisterInputReportCallback(
            device,
            reportBuffer,
            CFIndex(bufferSize),
            hidInputReportCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )
        IOHIDDeviceRegisterRemovalCallback(device, hidRemovalCallback, Unmanaged.passUnretained(self).toOpaque())
        IOHIDDeviceScheduleWithRunLoop(device, loop, CFRunLoopMode.defaultMode.rawValue)
        condition.lock()
        runLoop = loop
        let shouldRun = !closed
        condition.broadcast()
        condition.unlock()

        if shouldRun { CFRunLoopRun() }

        reports.end("Spotlight 输入已关闭。")
        IOHIDDeviceRegisterRemovalCallback(device, nil, nil)

        IOHIDDeviceRegisterInputReportCallback(
            device,
            reportBuffer,
            CFIndex(bufferSize),
            nil,
            nil
        )
        IOHIDDeviceUnscheduleFromRunLoop(device, loop, CFRunLoopMode.defaultMode.rawValue)
        condition.lock()
        threadFinished = true
        condition.broadcast()
        condition.unlock()
    }

    /// Called on the input thread. The buffer stays owned by IOKit; copy it out.
    func receive(reportId: UInt32, report: UnsafeMutablePointer<UInt8>?, count: Int) {
        guard count > 0, let report else { return }
        var bytes: [UInt8]
        let identifier = UInt8(truncatingIfNeeded: reportId)
        if reportId != 0 && report[0] != identifier {
            bytes = [UInt8](repeating: 0, count: count + 1)
            bytes[0] = identifier
            for index in 0..<count { bytes[index + 1] = report[index] }
        } else {
            bytes = [UInt8](repeating: 0, count: count)
            for index in 0..<count { bytes[index] = report[index] }
        }
        reports.receive(bytes)
    }

    func removed() {
        reports.end("Spotlight 已断开。")
        if let loop = CFRunLoopGetCurrent() { CFRunLoopStop(loop) }
    }

    func readReport(_ milliseconds: Int) throws -> [UInt8]? {
        try reports.read(milliseconds)
    }

    func wakeRead() {
        reports.wake()
    }

    func checkTransaction() throws {
        try reports.check()
        try ensureInputAvailable()
    }

    /// Write one raw report. HID++ reports always carry report ID 0x11, which is
    /// both the IOHIDDeviceSetReport reportID and the first buffer byte.
    func write(_ bytes: [UInt8]) throws {
        try reports.check()
        guard let first = bytes.first else {
            throw MessageError("Incomplete HID write: empty report")
        }
        let reportId = CFIndex(first)
        if payloadOmitsReportId != true,
           setReport(bytes, reportId: reportId, omitLeadingByte: false) == kIOReturnSuccess {
            payloadOmitsReportId = false
            return
        }
        if payloadOmitsReportId != false, first != 0,
           setReport(bytes, reportId: reportId, omitLeadingByte: true) == kIOReturnSuccess {
            payloadOmitsReportId = true
            return
        }
        throw MessageError(
            "Incomplete HID write: IOHIDDeviceSetReport failed. Wake the remote and check Input Monitoring permission."
        )
    }

    private func setReport(_ bytes: [UInt8], reportId: CFIndex, omitLeadingByte: Bool) -> IOReturn {
        let payload = omitLeadingByte ? Array(bytes.dropFirst()) : bytes
        return payload.withUnsafeBufferPointer { buffer in
            IOHIDDeviceSetReport(
                device,
                kIOHIDReportTypeOutput,
                reportId,
                buffer.baseAddress!,
                CFIndex(buffer.count)
            )
        }
    }

    /// Stops the input thread, removes the callback and closes the interface.
    /// Safe to call more than once.
    func close() {
        condition.lock()
        if closed {
            condition.unlock()
            return
        }
        closed = true
        let loop = threadFinished ? nil : runLoop
        condition.broadcast()
        condition.unlock()

        reports.end("Spotlight 输入已关闭。")
        if let loop {
            CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { CFRunLoopStop(loop) }
            CFRunLoopWakeUp(loop)
        }
        condition.lock()
        while !threadFinished { condition.wait() }
        condition.unlock()

        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    deinit {
        // close() removes the callback before the buffer goes away.
        close()
        reportBuffer.deallocate()
    }
}

// MARK: - HID++ transport

private func hexByte(_ value: UInt8) -> String {
    String(format: "%02x", Int(value))
}

/// Send one request and wait for its reply, dropping unrelated traffic.
func transact(_ session: RemoteDeviceSession, request: Report) throws -> Report {
    try transactObserving(session, request: request) { _ in }
}

/// Like transact, but hands every other HID++ report read while waiting to
/// `other`, so button notifications are not lost during a live session.
func transactObserving(
    _ session: RemoteDeviceSession,
    request: Report,
    raw: ([UInt8]) -> Void = { _ in },
    other: (Report) -> Void
) throws -> Report {
    try session.checkTransaction()
    // A single request is outstanding. A hard deadline still applies if input is busy.
    let deadline = Date().addingTimeInterval(1.2)
    let bytes = request.bytes
    try session.write(bytes)
    while true {
        try session.checkTransaction()
        let remaining = deadline.timeIntervalSinceNow
        if remaining <= 0 {
            throw MessageError(
                "HID++ request timed out; wake the remote, check interface/slot and permissions"
            )
        }
        let timeout = min(max(Int((remaining * 1000).rounded(.up)), 1), 100)
        guard let data = try session.readReport(timeout) else { continue }
        raw(data)
        guard let report = try? Report.parse(data) else { continue }
        switch report.responseTo(request) {
        case .reply:
            return report
        case let .error(legacy, code):
            let version = legacy ? "HID++ 1.0" : "HID++ 2.0"
            throw MessageError("Device returned " + version + " error 0x" + hexByte(code))
        case .unrelated:
            other(report)
        }
    }
}

/// Resolve a feature code through ROOT; nil means the device does not support it.
func resolveFeature(_ session: RemoteDeviceSession, index: UInt8, code: UInt16) throws -> UInt8? {
    let request = featureRequest(device: index, code: code)
    let reply = try transact(session, request: request)
    return try featureIndex(reply: reply, request: request)
}
