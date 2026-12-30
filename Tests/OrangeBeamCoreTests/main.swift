import Foundation
import OrangeBeamCore

private var passedTests = 0
private var passedAssertions = 0
private var failedTests = 0

func check(_ condition: @autoclosure () -> Bool, _ message: String = "", file: String = #fileID, line: Int = #line) {
    if condition() {
        passedAssertions += 1
    } else {
        failedTests += 1
        fputs("FAIL [\(file):\(line)] \(message)\n", stderr)
    }
}

func checkEqual<T: Equatable>(_ a: T, _ b: T, _ message: String = "", file: String = #fileID, line: Int = #line) {
    if a == b {
        passedAssertions += 1
    } else {
        failedTests += 1
        fputs("FAIL [\(file):\(line)] \(message): \(a) != \(b)\n", stderr)
    }
}

func runTest(_ name: String, _ body: () throws -> Void) {
    let before = failedTests
    do {
        try body()
    } catch {
        failedTests += 1
        fputs("FAIL [\(name)] unexpected error: \(error)\n", stderr)
    }
    if failedTests == before {
        passedTests += 1
    }
}

// MARK: - Protocol Tests
runTest("isSpotlight_ids") {
    check(isSpotlight(vendor: LOGITECH_VENDOR, product: 0xc53e))
    check(isSpotlight(vendor: LOGITECH_VENDOR, product: 0xb503))
    check(!isSpotlight(vendor: LOGITECH_VENDOR, product: 0xc548))
    check(!isSpotlight(vendor: 0x05ac, product: 0xb503))
}

runTest("report_request_and_reply") {
    let req = featureRequest(device: 1, code: 0x2205)
    checkEqual(req.bytes.count, 20)
    checkEqual(req.device, 1)
    checkEqual(req.feature, 0)
    checkEqual(req.function, 0)
    checkEqual(req.softwareId, SOFTWARE_ID)
    checkEqual(Array(req.payload.prefix(2)), [0x22, 0x05])

    var replyBytes = [UInt8](repeating: 0, count: 20)
    replyBytes[0] = 0x11
    replyBytes[1] = 0x01
    replyBytes[2] = 0x00
    replyBytes[3] = SOFTWARE_ID
    replyBytes[4] = 0x0a
    let reply = try Report.parse(replyBytes)
    checkEqual(reply.responseTo(req), .reply)
    checkEqual(try featureIndex(reply: reply, request: req), 0x0a)

    replyBytes[4] = 0x00
    let unavail = try Report.parse(replyBytes)
    checkEqual(try featureIndex(reply: unavail, request: req), nil)
}

runTest("report_error_matching") {
    let req = try Report.request(device: 1, feature: 0x0a, function: 1, softwareId: SOFTWARE_ID, payload: [0x0a, 0x00])
    var err = [UInt8](repeating: 0, count: 20)
    err[0] = 0x11
    err[1] = 0x01
    err[2] = 0xfe
    err[3] = 0x0a
    err[4] = (1 << 4) | SOFTWARE_ID
    err[5] = 0x05
    let parsed = try Report.parse(err)
    checkEqual(parsed.responseTo(req), .error(legacy: false, code: 0x05))
}

// MARK: - PointerSpeed Tests
runTest("pointer_speed_scaling_and_presets") {
    checkEqual(rawToScale(0x1400), 20.0)
    checkEqual(rawToScale(0x0a00), 10.0)
    checkEqual(rawToScale(0x0100), 1.0)
    checkEqual(scaleToRaw(20.0), 0x1400)
    checkEqual(scaleToRaw(10.0), 0x0a00)

    checkEqual(PointerSpeedPreset.default.targetRaw(baseline: 0x1400), 0x1400)
    checkEqual(PointerSpeedPreset.slow25.targetRaw(baseline: 0x1400), 0x0500)
    checkEqual(PointerSpeedPreset.half50.targetRaw(baseline: 0x1400), 0x0a00)
    checkEqual(PointerSpeedPreset.medium75.targetRaw(baseline: 0x1400), 0x0f00)
    checkEqual(PointerSpeedPreset.full100.targetRaw(baseline: 0x1400), 0x1400)
    checkEqual(PointerSpeedPreset.custom(50).targetRaw(baseline: 0x1400), 0x0a00)
    checkEqual(PointerSpeedPreset.custom(150).targetRaw(baseline: 0x1400), 0x1e00)
    checkEqual(clampSpeedPercent(1), MIN_SPEED_PERCENT)
    checkEqual(clampSpeedPercent(500), MAX_SPEED_PERCENT)
}

runTest("pointer_speed_lease_write_update_restore") {
    var hwSpeed: UInt16 = 0x1400
    var writeCount = 0
    let transport: Transport = { req in
        var bytes = [UInt8](repeating: 0, count: 20)
        bytes[0] = 0x11
        bytes[1] = req.device
        bytes[2] = req.feature
        bytes[3] = (req.function << 4) | req.softwareId
        if req.function == 0 {
            bytes[4] = UInt8(hwSpeed >> 8)
            bytes[5] = UInt8(hwSpeed & 0xff)
        } else if req.function == 1 {
            writeCount += 1
            hwSpeed = UInt16(req.payload[0]) << 8 | UInt16(req.payload[1])
            // Simulate empty ack (zeros) to verify readback verification works
        }
        return try Report.parse(bytes)
    }

    let lease = try TemporaryPointerSpeed.start(transact: transport, device: 1, feature: 0x0a, targetRaw: 0x0a00)
    checkEqual(lease.originalRaw, 0x1400)
    checkEqual(lease.actualRaw, 0x0a00)
    check(lease.applied)
    checkEqual(hwSpeed, 0x0a00)

    try lease.update(transact: transport, preset: .slow25)
    checkEqual(lease.actualRaw, 0x0500)
    checkEqual(hwSpeed, 0x0500)

    try lease.finish(transact: transport)
    checkEqual(hwSpeed, 0x1400)
    checkEqual(lease.actualRaw, 0x1400)
    check(!lease.applied)
    check(writeCount == 3)
}

runTest("pointer_speed_lease_default_noop") {
    var writes = 0
    let transport: Transport = { req in
        var bytes = [UInt8](repeating: 0, count: 20)
        bytes[0] = 0x11
        bytes[1] = req.device
        bytes[2] = req.feature
        bytes[3] = (req.function << 4) | req.softwareId
        if req.function == 0 {
            bytes[4] = 0x14
            bytes[5] = 0x00
        } else {
            writes += 1
        }
        return try Report.parse(bytes)
    }
    let lease = try TemporaryPointerSpeed.start(transact: transport, device: 1, feature: 0x0a, targetRaw: 0x1400)
    checkEqual(writes, 0)
    check(!lease.applied)
    try lease.finish(transact: transport)
    checkEqual(writes, 0)
}

// MARK: - Controls Tests
runTest("controls_notification_and_unrestored_roundtrip") {
    checkEqual(notificationAddress(bluetooth: true, receiverSlot: 1), 0xff)
    checkEqual(notificationAddress(bluetooth: false, receiverSlot: 2), 2)

    let rawPress: [UInt8] = [0x11, 0xff, 0x07, 0x00, 0x00, 0xd8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
    let rawRelease: [UInt8] = [0x11, 0xff, 0x07, 0x00, 0x00, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
    checkEqual(topButtonState(try Report.parse(rawPress), notificationIndex: 0xff, feature: 0x07), true)
    checkEqual(topButtonState(try Report.parse(rawRelease), notificationIndex: 0xff, feature: 0x07), false)

    let entries: Unrestored = [
        UnrestoredEntry(cid: TOP_HOLD, reporting: Reporting(flags: 0, mappedTo: TOP_HOLD)),
        UnrestoredEntry(cid: NEXT_HOLD, reporting: Reporting(flags: 0, mappedTo: NEXT_HOLD)),
    ]
    let formatted = formatUnrestored(entries)
    checkEqual(parseUnrestored(formatted), entries)
}

// MARK: - Presentation Tests
runTest("presentation_rect_and_states") {
    let screen = Rect(x: -1440, y: 0, width: 1440, height: 900)
    checkEqual(screen.localPoint(Point(x: -100, y: 200)), Point(x: 1340, y: 200))
    checkEqual(screen.localPoint(Point(x: 0, y: 200)), nil)

    var p = Presentation()
    check(!p.active(0))
    p.preview(10, seconds: 5)
    check(p.active(12))
    check(!p.active(16))
    p.setRemoteHeld(true)
    check(p.active(100))
    p.hide()
    check(!p.active(100))
}

runTest("countdown_input") {
    checkEqual(Countdown.parseDuration(" 15 "), 900)
    checkEqual(Countdown.parseDuration("0:05"), 5)
    checkEqual(Countdown.parseDuration("12：30"), 750)
    for invalid in ["", "0", "0:00", "-1", "1:60", "1:2", "100", "1:00:00", "9999999999999"] {
        checkEqual(Countdown.parseDuration(invalid), nil)
    }
}

// MARK: - Countdown Tests
runTest("countdown_state_machine") {
    var cd = Countdown.idle
    cd.toggle(10, lastMinutes: 5)
    check(cd.wantsPageKeys())

    cd.adjust(2, now: 11)
    checkEqual(cd.tick(14.5), .started(7))
    check(!cd.wantsPageKeys())
    checkEqual(cd.tick(14.5 + 7 * 60 + 0.1), .timeUp)
    checkEqual(cd.tick(14.5 + 7 * 60 + 6.0), .closed)
    checkEqual(cd, .idle)
}

// MARK: - Settings Tests
runTest("settings_roundtrip_and_backward_compat") {
    let legacy = """
    cycle=spotlight,laser
    next-hold=play-from-current
    back-hold=black-screen
    radius=180
    shade=0.55
    zoom=3
    """
    let parsedLegacy = Settings.parse(legacy)
    checkEqual(parsedLegacy.radius, 180)
    checkEqual(parsedLegacy.shade, 0.55)
    checkEqual(parsedLegacy.zoom, 3.0)
    checkEqual(parsedLegacy.pointerSpeedPreset, .default)
    checkEqual(parsedLegacy.pointerSpeedCustom, 50)

    var custom = parsedLegacy
    custom.pointerSpeedPreset = .custom(65)
    custom.pointerSpeedCustom = 65
    let roundtrip = Settings.parse(custom.serialize())
    checkEqual(roundtrip.pointerSpeedPreset, .custom(65))
    checkEqual(roundtrip.pointerSpeedCustom, 65)
}

// MARK: - Update & Instance & Signals Tests
runTest("update_version_compare") {
    let v1 = Version.parse("1.0.0-beta.2")!
    let v2 = Version.parse("1.0.0")!
    checkEqual(v1.compare(to: v2), .less)
    let rel = Release(tag: "v1.0.0", prerelease: false, url: "https://example.com")
    checkEqual(newerRelease(current: v1, releases: [rel])?.release, rel)
}

runTest("instance_lock_and_signals") {
    let lockPath = FileManager.default.temporaryDirectory.appendingPathComponent("ob-test-\(UUID().uuidString).lock")
    defer { try? FileManager.default.removeItem(at: lockPath) }
    let lock1 = try InstanceLock.acquire(lockPath)
    check(lock1 != nil, "first lock should succeed")
    let lock2 = try InstanceLock.acquire(lockPath)
    check(lock2 == nil, "second lock should return nil")
    lock1?.release()

    let sig = try StopSignals.install()
    checkEqual(sig.received(), 0)
}

runRegressionTests()
runSpeedRecoveryTests()
runClockTests()
runXiaomiRemoteModelTests()
runATVVProtocolTests()
runVoiceInputModelTests()
runHIDMappingModelTests()
runButtonGestureEngineTests()
runUpdateTests()

runMouseSettingsTests()
runMouseScrollMotionTests()

print("OrangeBeamCoreTests: \(passedTests) passed, \(failedTests) failed (\(passedAssertions) assertions)")
exit(failedTests == 0 ? 0 : 1)
