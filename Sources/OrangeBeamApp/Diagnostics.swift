import Darwin
import Foundation
import OrangeBeamCore

// Read-only queries, bounded input captures and temporary control diagnostics.

private let reprogControlsV4: UInt16 = 0x1b04
private let presenterControl: UInt16 = 0x1a00

private func hexByte(_ value: UInt8) -> String {
    String(format: "%02x", Int(value))
}

private func scaleText(_ raw: UInt16) -> String {
    String(format: "%.2fx", rawToScale(raw))
}

/// Milliseconds since `start`, right-aligned to eight columns like the reference
/// diagnostics, so captured report lines stay aligned.
private func millis(_ start: Date) -> String {
    String(format: "%8d", Int(Date().timeIntervalSince(start) * 1000))
}

private func hexBytes(_ data: ArraySlice<UInt8>) -> String {
    data.map { String(format: " %02x", Int($0)) }.joined()
}

private func writeLine(_ text: String) {
    print(text)
    fflush(stdout)
}

/// The HID++ transport bound to one open interface.
private func transport(_ session: HIDDeviceSession) -> Transport {
    { request in try transact(session, request: request) }
}

func list(_ interfaces: [HIDInterfaceInfo]) {
    if interfaces.isEmpty {
        print("No first-generation Spotlight interfaces found (046d:c53e / 046d:b503).")
        return
    }
    for (number, info) in interfaces.enumerated() {
        let interface = info.interfaceNumber.map(String.init) ?? "-"
        print(
            "\(number): \(hex4(info.vendorId)):\(hex4(info.productId)) "
                + "usage=\(hex4(info.usagePage)):\(hex4(info.usage)) "
                + "interface=\(interface) bus=\(info.transport) \(info.product)"
        )
    }
}

func probe(_ session: HIDDeviceSession, index: UInt8) throws {
    let features: [(UInt16, String)] = [
        (0x0001, "FEATURE_SET"),
        (0x1000, "BATTERY_STATUS"),
        (0x1004, "UNIFIED_BATTERY"),
        (0x1a00, "PRESENTER_CONTROL"),
        (0x1a01, "SENSOR_3D"),
        (0x1b04, "REPROG_CONTROLS_V4"),
        (0x2205, "POINTER_SPEED"),
    ]
    for (code, name) in features {
        let request = featureRequest(device: index, code: code)
        let reply = try transact(session, request: request)
        let padded = name.padding(toLength: 22, withPad: " ", startingAt: 0)
        if let feature = try featureIndex(reply: reply, request: request) {
            print("\(hex4(code)) \(padded) index=\(hexByte(feature))")
        } else {
            print("\(hex4(code)) \(padded) unavailable")
        }
    }
}

func inspect(_ session: HIDDeviceSession, index: UInt8) throws {
    if let feature = try resolveFeature(session, index: index, code: 0x1000) {
        let reply = try transact(session, request: try Report.request(device: index, feature: feature, function: 0, softwareId: SOFTWARE_ID))
        let payload = reply.payload
        guard payload.count >= 3 else {
            throw MessageError("Truncated BATTERY_STATUS response")
        }
        print(
            "BATTERY_STATUS current=\(payload[0]) next=\(payload[1]) status=0x\(hexByte(payload[2]))"
        )
    } else {
        print("BATTERY_STATUS unavailable")
    }
    if let feature = try resolveFeature(session, index: index, code: POINTER_SPEED_FEATURE) {
        let reply = try transact(session, request: try Report.request(device: index, feature: feature, function: 0, softwareId: SOFTWARE_ID))
        let payload = reply.payload
        guard payload.count >= 2 else {
            throw MessageError("Truncated POINTER_SPEED response")
        }
        let raw = UInt16(payload[0]) << 8 | UInt16(payload[1])
        print(
            "POINTER_SPEED raw=0x\(hex4(raw)) scale=\(scaleText(raw)) "
                + "payload=\(hexByte(payload[0])) \(hexByte(payload[1])) "
                + "\(hexByte(payload.count > 2 ? payload[2] : 0)) \(hexByte(payload.count > 3 ? payload[3] : 0))"
        )
    } else {
        print("POINTER_SPEED unavailable")
    }
    guard let feature = try resolveFeature(session, index: index, code: reprogControlsV4) else {
        print("REPROG_CONTROLS_V4 unavailable")
        return
    }
    let countReply = try transact(session, request: try Report.request(device: index, feature: feature, function: 0, softwareId: SOFTWARE_ID))
    guard let count = countReply.payload.first else {
        throw MessageError("Truncated control count reply")
    }
    if count > 32 {
        throw MessageError("Unexpected control count for a first-generation Spotlight (maximum 32)")
    }
    print("REPROG_CONTROLS_V4 controls=\(count)")
    for position in 0..<count {
        let infoReply = try transact(
            session,
            request: try Report.request(device: index, feature: feature, function: 1, softwareId: SOFTWARE_ID, payload: [position])
        )
        let payload = infoReply.payload
        guard payload.count >= 9 else {
            throw MessageError("Truncated getControlInfo response")
        }
        let cid = UInt16(payload[0]) << 8 | UInt16(payload[1])
        let task = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let capabilities = UInt16(payload[4]) | (UInt16(payload[8]) << 8)
        let reportingReply = try transact(
            session,
            request: try Report.request(
                device: index,
                feature: feature,
                function: 2,
                softwareId: SOFTWARE_ID,
                payload: [UInt8(cid >> 8), UInt8(cid & 0xff)]
            )
        )
        let reporting = reportingReply.payload
        guard reporting.count >= 6,
              reporting[0] == UInt8(cid >> 8),
              reporting[1] == UInt8(cid & 0xff)
        else {
            throw MessageError("Truncated or mismatched getCidReporting response")
        }
        let flags = UInt16(reporting[2]) | (UInt16(reporting[5]) << 8)
        let mappedValue = UInt16(reporting[3]) << 8 | UInt16(reporting[4])
        let mapped = mappedValue == 0 ? cid : mappedValue
        print(
            "control=\(position) cid=\(hex4(cid)) task=\(hex4(task)) "
                + "capabilities=\(hex4(capabilities)) reporting=\(hex4(flags)) mapped_to=\(hex4(mapped))"
        )
    }
}

func capture(_ session: HIDDeviceSession, seconds: UInt64) throws {
    let start = Date()
    let duration = TimeInterval(seconds)
    var reports = 0
    logStandardError("Reading this Spotlight interface for \(seconds)s. Press/move/release its buttons.")
    while Date().timeIntervalSince(start) < duration {
        try ensureInputAvailable()
        let remaining = duration - Date().timeIntervalSince(start)
        let timeout = Int(min(max(remaining * 1000, 1), 100))
        guard let data = session.readTimeout(timeout) else { continue }
        try ensureInputAvailable()
        reports += 1
        writeLine(millis(start) + "ms" + hexBytes(data[...]))
    }
    logStandardError(
        "Captured \(reports) reports. No reports may mean the wrong interface, a sleeping device, or missing input permissions."
    )
}

private func controlName(_ cid: UInt16) -> String {
    switch cid {
    case TOP_HOLD: return "top-hold"
    case SWITCH_HIGHLIGHT: return "double-click"
    case NEXT_HOLD: return "next-hold"
    case BACK_HOLD: return "back-hold"
    case 0x0050: return "top-click"
    case NEXT_SHORT: return "next-short"
    case BACK_SHORT: return "back-short"
    default: return "unknown"
    }
}

private func keyboardLine(_ milliseconds: String, _ data: [UInt8]) -> String {
    let keys = data[min(2, data.count)...]
        .filter { $0 != 0 }
        .map { key -> String in
            switch key {
            case 0x4f: return "RightArrow"
            case 0x50: return "LeftArrow"
            default: return String(format: "key-%02x", Int(key))
            }
        }
    return milliseconds + "ms KEYBOARD " + (keys.isEmpty ? "released" : keys.joined(separator: "+"))
}

func watchTop(
    _ session: HIDDeviceSession,
    index: UInt8,
    notificationIndex: UInt8,
    seconds: UInt64
) throws {
    let stop = try StopSignals.install()
    guard let feature = try resolveFeature(session, index: index, code: reprogControlsV4) else {
        throw MessageError("REPROG_CONTROLS_V4 is unavailable")
    }
    if stop.received() != 0 {
        throw MessageError("Stopped before configuring the top button")
    }
    let lease = try TemporaryTopButton.start(transport: transport(session), index: index, feature: feature)
    let original = lease.original
    logStandardError(
        "READY top-hold notifications enabled; index=\(index) feature=\(hexByte(feature)) "
            + "original_flags=\(hex4(original.flags)) original_mapping=\(hex4(original.mappedTo)). "
            + "Hold/move/keep still/release the top button within \(seconds)s."
    )
    var captured: Error?
    do {
        let start = Date()
        let deadline = start.addingTimeInterval(TimeInterval(seconds))
        var pressed = false
        var reports = 0
        while Date() < deadline && stop.received() == 0 {
            try ensureInputAvailable()
            guard let data = session.readTimeout(100) else { continue }
            try ensureInputAvailable()
            reports += 1
            writeLine(millis(start) + "ms" + hexBytes(data[...]))
            guard let report = try? Report.parse(data),
                  let down = topButtonState(report, notificationIndex: notificationIndex, feature: feature)
            else { continue }
            logStandardError(
                millis(start) + "ms TOP " + (down ? "pressed" : "released")
            )
            if pressed && !down { break }
            pressed = pressed || down
        }
        logStandardError(
            "Captured \(reports) reports; signal=\(stop.received()). Restoring top setting."
        )
    } catch let error {
        captured = error
    }
    var restored: Error?
    do {
        try lease.finish()
    } catch let error {
        restored = error
    }
    switch (captured, restored) {
    case (nil, nil):
        logStandardError(
            "RESTORED and verified top flags=\(hex4(original.flags)) mapped_to=\(hex4(original.mappedTo))"
        )
    case let (.some(error), nil):
        throw MessageError("\(errorMessage(error)); top setting restored and verified")
    case let (nil, .some(error)):
        throw MessageError("RESTORE FAILED: \(errorMessage(error))")
    case let (.some(error), .some(restore)):
        throw MessageError("\(errorMessage(error)); RESTORE FAILED: \(errorMessage(restore))")
    }
}

/// Diagnostic only: diverts each gesture control separately, so the app keeps
/// native cursor motion, clicks and short-press page turns. Every lease is
/// restored in reverse order and verified by readback, as in watch-top.
func watchControls(
    _ session: HIDDeviceSession,
    index: UInt8,
    notificationIndex: UInt8,
    seconds: UInt64
) throws {
    let stop = try StopSignals.install()
    guard let feature = try resolveFeature(session, index: index, code: reprogControlsV4) else {
        throw MessageError("REPROG_CONTROLS_V4 is unavailable")
    }
    var leases: [TemporaryTopButton] = []
    var started: Error?
    for cid in [TOP_HOLD, SWITCH_HIGHLIGHT, NEXT_HOLD, BACK_HOLD] {
        if stop.received() != 0 {
            started = MessageError("Stopped before configuring every control")
            break
        }
        do {
            let lease = try TemporaryTopButton.startControl(
                transport: transport(session),
                index: index,
                feature: feature,
                cid: cid
            )
            let original = lease.original
            logStandardError(
                "DIVERTED \(hex4(cid)) \(controlName(cid)) original_flags=\(hex4(original.flags)) "
                    + "original_mapping=\(hex4(original.mappedTo))"
            )
            leases.append(lease)
        } catch let error {
            started = MessageError("\(hex4(cid)): \(errorMessage(error))")
            break
        }
    }
    var captured = started
    if captured == nil {
        logStandardError(
            "READY notifications=\(hexByte(notificationIndex)) feature=\(hexByte(feature)). "
                + "For \(seconds)s: double-click top, hold next, hold back, short-press next/back, hold top. Ctrl-C ends early."
        )
        do {
            let start = Date()
            let deadline = start.addingTimeInterval(TimeInterval(seconds))
            var held: [UInt16] = []
            var mouseButtons: [UInt8]?
            var motion = 0
            var reports = 0
            while Date() < deadline && stop.received() == 0 {
                try ensureInputAvailable()
                guard let data = session.readTimeout(100) else { continue }
                try ensureInputAvailable()
                reports += 1
                let milliseconds = millis(start)
                writeLine(milliseconds + "ms" + hexBytes(data[...]))
                switch data[0] {
                case 0x01:
                    logStandardError(keyboardLine(milliseconds, data))
                case 0x02:
                    motion += 1
                    let buttons = Array(data[1..<min(3, data.count)])
                    if mouseButtons != buttons {
                        logStandardError(
                            milliseconds + "ms MOUSE buttons="
                                + buttons.map { String(format: "%02x", Int($0)) }.joined()
                        )
                        mouseButtons = buttons
                    }
                case 0x10, 0x11:
                    guard let report = try? Report.parse(data) else { continue }
                    if let now = activeControls(report, notificationIndex: notificationIndex, feature: feature) {
                        for cid in now where !held.contains(cid) {
                            logStandardError(milliseconds + "ms PRESS   \(hex4(cid)) \(controlName(cid))")
                        }
                        for cid in held where !now.contains(cid) {
                            logStandardError(milliseconds + "ms RELEASE \(hex4(cid)) \(controlName(cid))")
                        }
                        held = now
                    } else {
                        logStandardError(
                            milliseconds + "ms HID++ other (device=\(hexByte(report.device)) "
                                + "feature=\(hexByte(report.feature)) function=\(report.function) "
                                + "swid=\(report.softwareId))"
                        )
                    }
                case let other:
                    logStandardError(
                        milliseconds + "ms REPORT id=\(hexByte(other)) len=\(data.count)"
                    )
                }
            }
            logStandardError(
                "Captured \(reports) reports (\(motion) mouse); signal=\(stop.received()). Restoring controls."
            )
        } catch let error {
            captured = error
        }
    }
    var restoreErrors: [String] = []
    while let lease = leases.popLast() {
        let cid = lease.control
        do {
            try lease.finish()
            logStandardError("RESTORED and verified \(hex4(cid))")
        } catch let error {
            restoreErrors.append("\(hex4(cid)): \(errorMessage(error))")
        }
    }
    switch (captured, restoreErrors.isEmpty) {
    case (nil, true):
        return
    case let (.some(error), true):
        throw MessageError("\(errorMessage(error)); diverted controls restored and verified")
    case (nil, false):
        throw MessageError("RESTORE FAILED: \(restoreErrors.joined(separator: "; "))")
    case let (.some(error), false):
        throw MessageError(
            "\(errorMessage(error)); RESTORE FAILED: \(restoreErrors.joined(separator: "; "))"
        )
    }
}

/// Diagnostic for the countdown takeover: diverts only the two short page keys,
/// so a native page turn and a takeover notification are distinguishable.
func watchPageKeys(
    _ session: HIDDeviceSession,
    index: UInt8,
    notificationIndex: UInt8,
    seconds: UInt64
) throws {
    let stop = try StopSignals.install()
    guard let feature = try resolveFeature(session, index: index, code: reprogControlsV4) else {
        throw MessageError("REPROG_CONTROLS_V4 is unavailable")
    }
    if stop.received() != 0 {
        throw MessageError("Stopped before configuring the page keys")
    }
    // The countdown needs the takeover duration, so the clock starts before the
    // first transaction rather than after the last one.
    let takeoverStarted = Date()
    let leases = try leaseControls(
        transport: transport(session),
        index: index,
        feature: feature,
        cids: SHORT_PAGE_KEYS,
        leftover: { _ in nil }
    )
    logStandardError("TAKEOVER ms=\(Int(Date().timeIntervalSince(takeoverStarted) * 1000))")
    for lease in leases {
        let original = lease.original
        logStandardError(
            "DIVERTED \(hex4(lease.control)) \(controlName(lease.control)) "
                + "original_flags=\(hex4(original.flags)) original_mapping=\(hex4(original.mappedTo))"
        )
    }
    var captured: Error?
    do {
        logStandardError(
            "READY notifications=\(hexByte(notificationIndex)) feature=\(hexByte(feature)). "
                + "For \(seconds)s: short-press next and back. A KEYBOARD line means the device still sends arrow keys. Ctrl-C ends early."
        )
        let start = Date()
        let deadline = start.addingTimeInterval(TimeInterval(seconds))
        var held: [UInt16] = []
        var reports = 0
        while Date() < deadline && stop.received() == 0 {
            try ensureInputAvailable()
            guard let data = session.readTimeout(100) else { continue }
            try ensureInputAvailable()
            reports += 1
            let milliseconds = millis(start)
            writeLine(milliseconds + "ms" + hexBytes(data[...]))
            switch data[0] {
            case 0x01:
                logStandardError(keyboardLine(milliseconds, data))
            case 0x10, 0x11:
                guard let report = try? Report.parse(data) else { continue }
                guard let now = activeControls(report, notificationIndex: notificationIndex, feature: feature) else {
                    logStandardError(
                        milliseconds + "ms HID++ other (device=\(hexByte(report.device)) "
                            + "feature=\(hexByte(report.feature)) function=\(report.function) "
                            + "swid=\(report.softwareId))"
                    )
                    continue
                }
                for cid in now where !held.contains(cid) {
                    logStandardError(milliseconds + "ms PRESS   \(hex4(cid)) \(controlName(cid))")
                }
                for cid in held where !now.contains(cid) {
                    logStandardError(milliseconds + "ms RELEASE \(hex4(cid)) \(controlName(cid))")
                }
                held = now
            case let other:
                logStandardError(milliseconds + "ms REPORT id=\(hexByte(other)) len=\(data.count)")
            }
        }
        logStandardError(
            "Captured \(reports) reports; signal=\(stop.received()). Restoring page keys."
        )
    } catch let error {
        captured = error
    }
    let releaseStarted = Date()
    var restoreErrors: [String] = []
    for lease in leases.reversed() {
        let cid = lease.control
        do {
            try lease.finish()
            logStandardError("RESTORED and verified \(hex4(cid))")
        } catch let error {
            restoreErrors.append("\(hex4(cid)): \(errorMessage(error))")
        }
    }
    logStandardError("RELEASE ms=\(Int(Date().timeIntervalSince(releaseStarted) * 1000))")
    switch (captured, restoreErrors.isEmpty) {
    case (nil, true):
        return
    case let (.some(error), true):
        throw MessageError("\(errorMessage(error)); page keys restored and verified")
    case (nil, false):
        throw MessageError("RESTORE FAILED: \(restoreErrors.joined(separator: "; "))")
    case let (.some(error), false):
        throw MessageError(
            "\(errorMessage(error)); RESTORE FAILED: \(restoreErrors.joined(separator: "; "))"
        )
    }
}

/// PRESENTER_CONTROL (0x1a00) function 1 {length, 0xe8, intensity}, as used
/// by Projecteur for the first-generation Spotlight. Not a configuration write.
func vibrate(_ session: HIDDeviceSession, index: UInt8, intensity: UInt8, length: UInt8) throws {
    guard let feature = try resolveFeature(session, index: index, code: presenterControl) else {
        throw MessageError("PRESENTER_CONTROL is unavailable")
    }
    let request = try Report.request(
        device: index,
        feature: feature,
        function: 1,
        softwareId: SOFTWARE_ID,
        payload: [length, 0xe8, intensity]
    )
    let reply = try transact(session, request: request)
    print(
        "VIBRATE sent feature=\(hexByte(feature)) intensity=\(intensity) length=\(length); "
            + "reply payload=\(reply.payload.map { String(format: "%02x", Int($0)) }.joined(separator: " "))"
    )
}

func recoverTop(_ session: HIDDeviceSession, index: UInt8) throws {
    guard let feature = try resolveFeature(session, index: index, code: reprogControlsV4) else {
        throw MessageError("REPROG_CONTROLS_V4 is unavailable")
    }
    try TemporaryTopButton.recoverDefault(
        transport: transport(session),
        index: index,
        feature: feature
    )
    print("RECOVERED and verified top flags=0000 mapped_to=00d8")
}

func recoverControls(_ session: HIDDeviceSession, index: UInt8) throws {
    guard let feature = try resolveFeature(session, index: index, code: reprogControlsV4) else {
        throw MessageError("REPROG_CONTROLS_V4 is unavailable")
    }
    var failures: [String] = []
    for cid in [TOP_HOLD, SWITCH_HIGHLIGHT, NEXT_HOLD, BACK_HOLD, NEXT_SHORT, BACK_SHORT] {
        do {
            try TemporaryTopButton.recoverDefaultControl(
                transport: transport(session),
                index: index,
                feature: feature,
                cid: cid
            )
            print("RECOVERED and verified \(hex4(cid)) flags=0000 mapped_to=\(hex4(cid))")
        } catch let error {
            failures.append("\(hex4(cid)): \(errorMessage(error))")
        }
    }
    if !failures.isEmpty {
        throw MessageError(failures.joined(separator: "; "))
    }
}

/// Temporarily set POINTER_SPEED to PERCENT of the device's current value,
/// hold it for `seconds`, then restore the original and verify the readback.
func testSpeed(
    _ session: HIDDeviceSession,
    index: UInt8,
    percent: Int,
    seconds: UInt64
) throws {
    let stop = try StopSignals.install()
    guard let feature = try resolveFeature(session, index: index, code: POINTER_SPEED_FEATURE) else {
        throw MessageError("POINTER_SPEED is unavailable")
    }
    let percentage = clampSpeedPercent(percent)
    let transport = transport(session)
    // Read the current value first so the percentage applies to this device's
    // own baseline instead of an assumed factory value.
    let currentReply = try transact(
        session,
        request: try getPointerSpeedRequest(device: index, feature: feature)
    )
    guard let current = parsePointerSpeed(reply: currentReply) else {
        throw MessageError("Pointer speed read returned nothing; the device setting was not changed.")
    }
    let target = PointerSpeedPreset.custom(percentage).targetRaw(baseline: current)
    print("POINTER_SPEED original raw=0x\(hex4(current)) scale=\(scaleText(current))")
    print("POINTER_SPEED requested \(percentage)% raw=0x\(hex4(target)) scale=\(scaleText(target))")
    if stop.received() != 0 {
        throw MessageError("Stopped before changing pointer speed")
    }
    let lease = try TemporaryPointerSpeed.start(
        transact: transport,
        device: index,
        feature: feature,
        targetRaw: target
    )
    print("POINTER_SPEED actual raw=0x\(hex4(lease.actualRaw)) scale=\(scaleText(lease.actualRaw))")
    if lease.actualRaw != target {
        logStandardError(
            "POINTER_SPEED firmware limited the request: asked 0x\(hex4(target)), device reported 0x\(hex4(lease.actualRaw))"
        )
    }
    logStandardError(
        "Holding pointer speed for \(seconds)s; press Ctrl-C to restore immediately."
    )
    let deadline = Date().addingTimeInterval(TimeInterval(seconds))
    while Date() < deadline && stop.received() == 0 {
        usleep(50_000)
    }
    logStandardError("Pointer speed test over; signal=\(stop.received()). Restoring original value.")
    do {
        try lease.finish(transact: transport)
    } catch let error {
        throw MessageError("RESTORE FAILED: \(errorMessage(error))")
    }
    print("POINTER_SPEED restored raw=0x\(hex4(lease.actualRaw)) scale=\(scaleText(lease.actualRaw)) (verified)")
}
