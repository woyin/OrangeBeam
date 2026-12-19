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

/// IOHIDManager enumerates asynchronously, so the managers stay referenced for
/// the whole process: the interface device references they hand out are only
/// valid while their manager is alive.
private var retainedManagers: [IOHIDManager] = []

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
    let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    IOHIDManagerSetDeviceMatching(manager, [kIOHIDVendorIDKey: LOGITECH_VENDOR] as CFDictionary)
    retainedManagers.append(manager)
    let runLoop = CFRunLoopGetCurrent()!
    IOHIDManagerScheduleWithRunLoop(manager, runLoop, CFRunLoopMode.defaultMode.rawValue)

    // Device matching arrives on the run loop; wait for the collection list to
    // stop growing, but never hang when nothing is connected.
    let deadline = Date().addingTimeInterval(1.5)
    var previous = 0
    var stable = 0
    var emptySamples = 0
    var sawAny = false
    while Date() < deadline {
        CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.05, false)
        let count = IOHIDManagerCopyDevices(manager).map { CFSetGetCount($0) } ?? 0
        if count > 0 {
            sawAny = true
            stable = count == previous ? stable + 1 : 0
            if stable >= 2 { break }
        } else if !sawAny {
            emptySamples += 1
            if emptySamples >= 10 { break }
        }
        previous = count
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

/// One open Spotlight interface. Reports are delivered by a dedicated thread's
/// run loop, exactly as IOKit requires; reads are served from a condition-guarded
/// queue so the HID++ transport can stay synchronous.
final class HIDDeviceSession {
    let device: IOHIDDevice
    private let bufferSize: Int
    private let reportBuffer: UnsafeMutablePointer<UInt8>
    private let condition = NSCondition()
    private var pending: [[UInt8]] = []
    private var closed = false
    private var runLoop: CFRunLoop?
    private var threadFinished = false
    private var thread: Thread?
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
        self.thread = worker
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
        IOHIDDeviceScheduleWithRunLoop(device, loop, CFRunLoopMode.defaultMode.rawValue)
        condition.lock()
        runLoop = loop
        condition.broadcast()
        condition.unlock()

        CFRunLoopRun()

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
        condition.lock()
        if !closed { pending.append(bytes) }
        condition.broadcast()
        condition.unlock()
    }

    /// Wait up to milliseconds for one raw report; nil means the wait expired.
    func readTimeout(_ milliseconds: Int) -> [UInt8]? {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(Double(max(milliseconds, 1)) / 1000.0)
        while pending.isEmpty && !closed {
            if !condition.wait(until: deadline) { break }
        }
        guard !pending.isEmpty else { return nil }
        return pending.removeFirst()
    }

    /// Write one raw report. HID++ reports always carry report ID 0x11, which is
    /// both the IOHIDDeviceSetReport reportID and the first buffer byte.
    func write(_ bytes: [UInt8]) throws {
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
        let loop = runLoop
        condition.broadcast()
        condition.unlock()

        if let loop { CFRunLoopStop(loop) }
        condition.lock()
        let deadline = Date().addingTimeInterval(2.0)
        while !threadFinished && Date() < deadline {
            condition.wait(until: min(deadline, Date().addingTimeInterval(0.02)))
        }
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
func transact(_ session: HIDDeviceSession, request: Report) throws -> Report {
    try transactObserving(session, request: request) { _ in }
}

/// Like transact, but hands every other HID++ report read while waiting to
/// `other`, so button notifications are not lost during a live session.
func transactObserving(
    _ session: HIDDeviceSession,
    request: Report,
    other: (Report) -> Void
) throws -> Report {
    try ensureInputAvailable()
    // A single request is outstanding. A hard deadline still applies if input is busy.
    let deadline = Date().addingTimeInterval(1.2)
    let bytes = request.bytes
    try session.write(bytes)
    while true {
        try ensureInputAvailable()
        let remaining = deadline.timeIntervalSinceNow
        if remaining <= 0 {
            throw MessageError(
                "HID++ request timed out; wake the remote, check interface/slot and permissions"
            )
        }
        let timeout = min(max(Int((remaining * 1000).rounded(.up)), 1), 100)
        guard let data = session.readTimeout(timeout) else { continue }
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
func resolveFeature(_ session: HIDDeviceSession, index: UInt8, code: UInt16) throws -> UInt8? {
    let request = featureRequest(device: index, code: code)
    let reply = try transact(session, request: request)
    return try featureIndex(reply: reply, request: request)
}
