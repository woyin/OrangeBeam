import Foundation
import OrangeBeamCore

// Behavior recovered from the Rust tests at 615704c. All exchanges here are
// against synthetic devices; the two recorded packet sequences are read-only.
func runRegressionTests() {
    protocolRegressions()
    controlRegressions()
    presentationRegressions()
    settingsRegressions()
    updateRegressions()
    countdownRegressions()
}

private func expectError(_ message: String = "", file: String = #fileID, line: Int = #line, _ body: () throws -> Void) {
    do {
        try body()
        check(false, "expected error: \(message)", file: file, line: line)
    } catch {
        check(message.isEmpty || errorMessage(error).contains(message), "unexpected error: \(error)", file: file, line: line)
    }
}

private func protocolRegressions() {
    runTest("protocol_wire_format_and_malformed_reports") {
        checkEqual(featureRequest(device: 1, code: 0x1b04).bytes,
                   [0x11, 1, 0, 0x0a, 0x1b, 4, 0] + Array(repeating: 0, count: 13))
        for id in UInt8.min...UInt8.max {
            for length in 0...65 {
                var bytes = [UInt8](repeating: 0, count: length)
                if !bytes.isEmpty { bytes[0] = id }
                let valid = (id == 0x10 && length == 7) || (id == 0x11 && length == 20)
                checkEqual((try? Report.parse(bytes)) != nil, valid, "id=\(id), length=\(length)")
            }
        }
        expectError("invalidFunction") { _ = try Report.request(device: 1, feature: 1, function: 16, softwareId: 1) }
        for id: UInt8 in [0, 16, 255] {
            expectError("invalidSoftwareId") { _ = try Report.request(device: 1, feature: 1, function: 0, softwareId: id) }
        }
        expectError("payloadTooLong") {
            _ = try Report.request(device: 1, feature: 1, function: 0, softwareId: 1, payload: Array(repeating: 0, count: 17))
        }
        check(!isSpotlight(vendor: LOGITECH_VENDOR, product: 0xc52b))
    }
    runTest("protocol_reply_correlation_and_discovery") {
        let request = featureRequest(device: 1, code: 0x1000)
        for (device, feature, address): (UInt8, UInt8, UInt8) in [(2, 0, 0x0a), (1, 1, 0x0a), (1, 0, 0), (1, 0, 0x0b), (1, 0, 0x1a)] {
            let reply = try Report.parse([0x10, device, feature, address, 7, 0, 0])
            checkEqual(reply.responseTo(request), .unrelated)
            expectError("unrelatedResponse") { _ = try featureIndex(reply: reply, request: request) }
        }
        for index: UInt8 in [0, 1, 7, 42] {
            let reply = try Report.parse([0x10, 1, 0, 0x0a, index, 0, 0])
            checkEqual(try featureIndex(reply: reply, request: request), index == 0 ? nil : index)
        }
        for (id, length, marker): (UInt8, Int, UInt8) in [(0x10, 7, 0x8f), (0x11, 20, 0xfe)] {
            var bytes = [id, 1, marker, 0, 0x0a, 6, 0] + [UInt8](repeating: 0, count: length - 7)
            let reply = try Report.parse(bytes)
            checkEqual(reply.responseTo(request), .error(legacy: marker == 0x8f, code: 6))
            do {
                _ = try featureIndex(reply: reply, request: request)
                check(false, "correlated error must throw")
            } catch {
                checkEqual(error as? ProtocolError, .device(legacy: marker == 0x8f, code: 6))
            }
            bytes[4] = 0x0b
            checkEqual(try Report.parse(bytes).responseTo(request), .unrelated)
        }
    }
}

// A device applies an enable even if its acknowledgement is lost. The mock
// verifies exact write masks and records every exchange, including cleanup.
private final class ControlDevice {
    let controls: [UInt16]
    var state: [UInt16: Reporting]
    var unsupported: Set<UInt16> = []
    var writes: [Report] = []
    var exchanges: [Report] = []
    var emptyAck = false
    var loseEnableAck = false
    var corruptReadback = false
    var corruptRestoreReadback = false
    var rejectRestore = false

    init(_ controls: [UInt16] = [TOP_HOLD], flags: UInt16 = 0, mappedTo: UInt16? = nil) {
        self.controls = controls
        state = Dictionary(uniqueKeysWithValues: controls.map { ($0, Reporting(flags: flags, mappedTo: mappedTo ?? $0)) })
    }

    func exchange(_ req: Report) throws -> Report {
        exchanges.append(req)
        checkEqual(req.device, 1)
        checkEqual(req.feature, 7)
        let p = req.payload
        let cid = UInt16(p[0]) << 8 | UInt16(p[1])
        let payload: [UInt8]
        switch req.function {
        case 0: payload = [UInt8(controls.count + 1)]
        case 1:
            // Position zero is deliberately unrelated.
            guard Int(p[0]) <= controls.count else { throw MessageError("invalid capability position") }
            let candidate: UInt16 = p[0] == 0 ? 0x50 : controls[Int(p[0]) - 1]
            payload = [UInt8(candidate >> 8), UInt8(candidate & 0xff), 0, 0xb7,
                       candidate == 0x50 || unsupported.contains(candidate) ? 0x14 : 0x34, 0, 0, 0, 1]
        case 2:
            guard let reporting = state[cid] else { throw MessageError("unknown control") }
            let corrupt = (corruptReadback && reporting.flags & 1 != 0)
                || (corruptRestoreReadback && req.softwareId == 0x0b)
            let flags = corrupt ? reporting.flags | 0x10 : reporting.flags
            let mappedTo = reporting.mappedTo == cid ? 0 : reporting.mappedTo
            payload = [p[0], p[1], UInt8(flags & 0xff), UInt8(mappedTo >> 8),
                       UInt8(mappedTo & 0xff), UInt8(flags >> 8)]
        case 3:
            writes.append(req)
            guard var reporting = state[cid] else { throw MessageError("unknown control") }
            checkEqual(p[2] & 0xfe, 2, "only DVALID may be set")
            checkEqual(Array(p[3...4]), [0, 0], "mapping must remain unchanged")
            let enable = p[2] & 1 != 0
            if !enable && rejectRestore { throw MessageError("disconnected during restoration") }
            reporting.flags = (reporting.flags & ~1) | UInt16(p[2] & 1)
            state[cid] = reporting
            if enable && loseEnableAck { throw MessageError("enable acknowledgement lost") }
            payload = emptyAck ? Array(repeating: 0, count: 16) : p
        default: throw MessageError("unexpected function")
        }
        return try Report.request(device: req.device, feature: req.feature, function: req.function,
                                  softwareId: req.softwareId, payload: payload)
    }

    func start(_ cid: UInt16 = TOP_HOLD, previous: Reporting? = nil) throws -> TemporaryTopButton {
        try TemporaryTopButton.startOrAdopt(transport: exchange, index: 1, feature: 7, cid: cid, unrestored: previous)
    }

    func pair() throws -> [TemporaryTopButton] {
        try leaseControls(transport: exchange, index: 1, feature: 7, cids: SHORT_PAGE_KEYS, leftover: { _ in nil })
    }

    var writtenControls: [UInt16] { writes.map { UInt16($0.payload[0]) << 8 | UInt16($0.payload[1]) } }
    var functions: [UInt8] { exchanges.map(\.function) }
}

private func controlRegressions() {
    runTest("control_finish_preserves_mapping_flags_and_verifies_readback") {
        let device = ControlDevice(flags: 0x0200, mappedTo: SWITCH_HIGHLIGHT)
        let original = device.state[TOP_HOLD]
        let lease = try device.start()
        checkEqual(lease.original, original)
        checkEqual(device.state[TOP_HOLD]?.flags, 0x0201)
        try lease.finish()
        try lease.finish()
        checkEqual(device.state[TOP_HOLD], original)
        checkEqual(device.functions, [0, 1, 1, 2, 3, 2, 3, 2])
        checkEqual(device.writes.map(\.softwareId), [0x0a, 0x0b])
        checkEqual(device.exchanges.last?.softwareId, 0x0b)
    }
    runTest("control_lost_ack_and_readback_mismatch_roll_back") {
        for emptyAck in [false, true] {
            let device = ControlDevice()
            device.emptyAck = emptyAck
            let lease = try device.start()
            try lease.finish()
            checkEqual(device.state[TOP_HOLD]?.flags, 0)
            device.writes.removeAll()
            device.corruptReadback = true
            expectError("restored and verified") { _ = try device.start() }
            checkEqual(device.state[TOP_HOLD]?.flags, 0)
            checkEqual(device.writes.count, 2)
        }
        let device = ControlDevice()
        device.loseEnableAck = true
        expectError("original setting of control 00d8 restored and verified") { _ = try device.start() }
        checkEqual(device.state[TOP_HOLD]?.flags, 0)
        checkEqual(device.writes.count, 2)
        device.rejectRestore = true
        expectError("RESTORE FAILED") { _ = try device.start() }
        checkEqual(device.state[TOP_HOLD]?.flags, 1)
        checkEqual(device.writes.count, 4)
    }
    runTest("control_unwind_and_observable_restore_failure") {
        let device = ControlDevice()
        func simulateFailure() throws {
            let lease = try device.start()
            checkEqual(lease.control, TOP_HOLD)
            throw MessageError("simulated capture failure")
        }
        expectError("simulated capture failure", simulateFailure)
        checkEqual(device.state[TOP_HOLD]?.flags, 0)
        checkEqual(device.writes.count, 2)
        device.rejectRestore = true
        let lease = try device.start()
        expectError("disconnected", lease.finish)
        checkEqual(device.state[TOP_HOLD]?.flags, 1)
        checkEqual(device.writes.count, 4)
        let mismatched = ControlDevice()
        mismatched.corruptRestoreReadback = true
        let otherLease = try mismatched.start()
        expectError("restoration readback differs", otherLease.finish)
        checkEqual(mismatched.functions.suffix(2), [3, 2])
        checkEqual(mismatched.state[TOP_HOLD]?.flags, 0)
    }
    runTest("control_refuses_preexisting_diversion_and_foreign_leftovers") {
        let original = Reporting(flags: 0, mappedTo: TOP_HOLD)
        for flags: UInt16 in [1, 4, 0x10, 0x11] {
            let device = ControlDevice(flags: flags)
            expectError("already diverted") { _ = try device.start() }
            checkEqual(device.state[TOP_HOLD]?.flags, flags)
            check(device.writes.isEmpty)
        }
        for (flags, mapping): (UInt16, UInt16) in [(0x11, TOP_HOLD), (1, SWITCH_HIGHLIGHT)] {
            let device = ControlDevice(flags: flags, mappedTo: mapping)
            expectError("already diverted") { _ = try device.start(previous: original) }
            checkEqual(device.state[TOP_HOLD], Reporting(flags: flags, mappedTo: mapping))
            check(device.writes.isEmpty)
        }
        let interrupted = ControlDevice(flags: 1)
        interrupted.emptyAck = true
        let adopted = try interrupted.start(previous: original)
        check(interrupted.writes.isEmpty)
        try adopted.finish()
        checkEqual(interrupted.state[TOP_HOLD], original)
        checkEqual(interrupted.writes.count, 1)
        let clean = try interrupted.start(previous: original)
        try clean.finish()
        checkEqual(interrupted.writes.count, 3)
    }
    runTest("explicit_recovery_and_gesture_control_identity") {
        for cid in [TOP_HOLD, SWITCH_HIGHLIGHT, NEXT_HOLD, BACK_HOLD] {
            let device = ControlDevice([cid], flags: 1)
            device.emptyAck = true
            try TemporaryTopButton.recoverDefaultControl(transport: device.exchange, index: 1, feature: 7, cid: cid)
            checkEqual(device.state[cid]?.flags, 0)
            try TemporaryTopButton.recoverDefaultControl(transport: device.exchange, index: 1, feature: 7, cid: cid)
            checkEqual(device.writtenControls, [cid])
            let lease = try device.start(cid)
            checkEqual(lease.control, cid)
            checkEqual(lease.original.mappedTo, cid)
            try lease.finish()
            checkEqual(device.writtenControls, [cid, cid, cid])
            if cid != TOP_HOLD {
                expectError("does not report") { _ = try device.start() }
                checkEqual(device.writes.count, 3)
            }
            for (flags, mapping): (UInt16, UInt16) in [(0x11, cid), (5, cid), (1, cid == TOP_HOLD ? SWITCH_HIGHLIGHT : TOP_HOLD)] {
                let foreign = ControlDevice([cid], flags: flags, mappedTo: mapping)
                expectError("Recovery refused") {
                    try TemporaryTopButton.recoverDefaultControl(transport: foreign.exchange, index: 1, feature: 7, cid: cid)
                }
                check(foreign.writes.isEmpty)
            }
        }
    }
    runTest("page_key_pair_takeover_is_atomic") {
        let device = ControlDevice(SHORT_PAGE_KEYS)
        let leases = try device.pair()
        checkEqual(leases.map(\.control), SHORT_PAGE_KEYS)
        checkEqual(device.writtenControls, SHORT_PAGE_KEYS)
        checkEqual(SHORT_PAGE_KEYS.map { device.state[$0]?.flags }, [1, 1])
        for lease in leases { try lease.finish() }
        checkEqual(SHORT_PAGE_KEYS.map { device.state[$0]?.flags }, [0, 0])
        checkEqual(device.writtenControls, SHORT_PAGE_KEYS + SHORT_PAGE_KEYS)
        let half = ControlDevice(SHORT_PAGE_KEYS)
        half.state[BACK_SHORT]?.flags = 1
        expectError("00db") { _ = try half.pair() }
        checkEqual(half.writtenControls, [NEXT_SHORT, NEXT_SHORT])
        checkEqual(SHORT_PAGE_KEYS.map { half.state[$0]?.flags }, [0, 1])
        for unsupported in [false, true] {
            let refused = ControlDevice(SHORT_PAGE_KEYS, flags: unsupported ? 0 : 1)
            if unsupported { refused.unsupported.insert(NEXT_SHORT) }
            expectError { _ = try refused.pair() }
            check(refused.writes.isEmpty)
            checkEqual(SHORT_PAGE_KEYS.map { refused.state[$0]?.flags }, unsupported ? [0, 0] : [1, 1])
        }
        half.rejectRestore = true
        expectError("RESTORE FAILED") { _ = try half.pair() }
        checkEqual(SHORT_PAGE_KEYS.map { half.state[$0]?.flags }, [1, 1])
    }
    runTest("crash_record_preserves_unrelated_controls_and_restores_only_owned_keys") {
        func entry(_ cid: UInt16, _ flags: UInt16 = 0) -> UnrestoredEntry {
            UnrestoredEntry(cid: cid, reporting: Reporting(flags: flags, mappedTo: cid))
        }
        let previous = [entry(TOP_HOLD), entry(SWITCH_HIGHLIGHT, 0x0200), entry(NEXT_SHORT)]
        let leased = [entry(TOP_HOLD, 0x0200), entry(NEXT_HOLD), entry(BACK_SHORT)]
        var record = startRecord(unresolved: previous, leased: leased)
        checkEqual(record, [previous[1], previous[2]] + leased)
        mergeRecord(record: &record, cids: SHORT_PAGE_KEYS, entries: [entry(NEXT_SHORT), entry(BACK_SHORT)])
        checkEqual(record, [previous[1], leased[0], leased[1], entry(NEXT_SHORT), entry(BACK_SHORT)])
        checkEqual(parseUnrestored(formatUnrestored(record) + "zz 0 0\n00d8 0000\n00d8 0 0 extra\n"), record)
        let device = ControlDevice(SHORT_PAGE_KEYS)
        device.state[NEXT_SHORT]?.flags = 1
        let restored = restoreLeftovers(transport: device.exchange, index: 1, feature: 7, cids: SHORT_PAGE_KEYS) { cid in
            cid == NEXT_SHORT ? entry(cid).reporting : nil
        }
        checkEqual(restored, [NEXT_SHORT])
        checkEqual(device.writtenControls, [NEXT_SHORT])
        checkEqual(SHORT_PAGE_KEYS.map { device.state[$0]?.flags }, [0, 0])
        mergeRecord(record: &record, cids: restored, entries: [])
        checkEqual(record, [previous[1], leased[0], leased[1], entry(BACK_SHORT)])
        device.state[NEXT_SHORT]?.flags = 1
        let mismatched = restoreLeftovers(transport: device.exchange, index: 1, feature: 7, cids: SHORT_PAGE_KEYS) { cid in
            cid == NEXT_SHORT ? entry(cid, 0x0200).reporting : nil
        }
        check(mismatched.isEmpty)
        checkEqual(device.writtenControls, [NEXT_SHORT])
        checkEqual(device.state[NEXT_SHORT]?.flags, 1)
    }
    runTest("button_notifications_ignore_unrelated_traffic_and_preserve_recorded_holds") {
        var bytes = [UInt8](repeating: 0, count: 20)
        bytes.replaceSubrange(0..<4, with: [0x11, 1, 7, 0])
        for position in 0..<4 {
            var pressed = bytes
            pressed[5 + position * 2] = 0xd8
            checkEqual(topButtonState(try Report.parse(pressed), notificationIndex: 1, feature: 7), true)
        }
        bytes[5] = 0xd9
        checkEqual(topButtonState(try Report.parse(bytes), notificationIndex: 1, feature: 7), false)
        for (offset, value): (Int, UInt8) in [(1, 2), (2, 8), (3, 0x0a), (3, 0x10)] {
            var unrelated = bytes
            unrelated[offset] = value
            checkEqual(topButtonState(try Report.parse(unrelated), notificationIndex: 1, feature: 7), nil)
        }
        checkEqual(activeControls(try Report.parse([0x10, 1, 7, 0, 0, 0, 0]), notificationIndex: 1, feature: 7), nil)
        bytes[5] = 0xd8
        bytes[7] = 0xda
        checkEqual(activeControls(try Report.parse(bytes), notificationIndex: 1, feature: 7), [TOP_HOLD, NEXT_HOLD])
        // Resolve fixtures from the source path so the executable works outside the repo root.
        func frames(_ name: String) throws -> [Report] {
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let text = try String(contentsOf: root.appendingPathComponent("docs/qa/\(name).hex"), encoding: .utf8)
            return try text.split(whereSeparator: \.isNewline).map { line in
                let tokens = try line.split(whereSeparator: \.isWhitespace).map { token -> UInt8 in
                    guard let value = UInt8(token, radix: 16) else { throw MessageError("invalid fixture byte") }
                    return value
                }
                return try Report.parse(tokens)
            }
        }
        let address = notificationAddress(bluetooth: true, receiverSlot: 1)
        let gestures = try frames("bluetooth-gesture-controls")
        checkEqual(gestures.map { activeControls($0, notificationIndex: address, feature: 7) },
                   [[SWITCH_HIGHLIGHT], [], [NEXT_HOLD], [], [BACK_HOLD], [], [TOP_HOLD], []])
        let hold = try frames("bluetooth-top-diverted-hold")
        checkEqual(hold.count, 2)
        guard hold.count == 2 else { return }
        checkEqual(topButtonState(hold[0], notificationIndex: address, feature: 7), true)
        checkEqual(topButtonState(hold[1], notificationIndex: address, feature: 7), false)
        var presentation = Presentation()
        presentation.setRemoteHeld(topButtonState(hold[0], notificationIndex: address, feature: 7) == true)
        check(presentation.active(49.183))
        check(presentation.active(73.736))
        presentation.setRemoteHeld(topButtonState(hold[1], notificationIndex: address, feature: 7) == true)
        check(!presentation.active(73.737))
        checkEqual(topButtonState(hold[0], notificationIndex: 1, feature: 7), nil)
        checkEqual(topButtonState(hold[0], notificationIndex: address, feature: 8), nil)
    }
}

private func presentationRegressions() {
    runTest("presentation_display_geometry_and_radius_limits") {
        let left = Rect(x: -1920, y: 200, width: 1920, height: 1080)
        checkEqual(left.localPoint(Point(x: -960, y: 740)), Point(x: 960, y: 540))
        checkEqual(left.localPoint(Point(x: 0, y: 740)), nil)
        checkEqual(left.localPoint(Point(x: -960, y: 199)), nil)
        let first = Rect(x: 0, y: 0, width: 100, height: 100)
        let right = Rect(x: 100, y: 0, width: 100, height: 100)
        let edge = Point(x: 100, y: 50)
        checkEqual(first.localPoint(edge), nil)
        checkEqual(right.localPoint(edge), Point(x: 0, y: 50))
        check(!first.intersects(right))
        check(first.intersects(Rect(x: 99, y: 0, width: 100, height: 100)))
        var state = Presentation()
        state.resize(1000)
        checkEqual(state.radius, 500)
        state.resize(0.0001)
        checkEqual(state.radius, 40)
    }
    runTest("presentation_hide_latch_manual_preview_flash_and_escape") {
        var state = Presentation()
        check(!state.lingers(0))
        state.setRemoteHeld(true)
        check(!state.lingers(0))
        state.hide()
        state.setRemoteHeld(true)
        check(!state.active(100))
        state.setRemoteHeld(false)
        state.setRemoteHeld(true)
        check(state.active(101))
        state.setRemoteHeld(false)
        check(!state.active(101))
        state.toggle(102)
        state.setRemoteHeld(true)
        state.setRemoteHeld(false)
        check(state.active(103))
        check(state.lingers(103))
        state.flash(103, seconds: 1.2)
        check(state.active(105))
        state.hide()
        state.preview(5, seconds: 10)
        check(state.active(14.99))
        check(state.lingers(14.99))
        check(!state.active(15))
        check(!state.lingers(15))
        state.preview(16, seconds: 10)
        state.toggle(17)
        check(!state.active(18))
        state.flash(20, seconds: 1.2)
        check(state.active(20.5))
        check(!state.active(21.2))
        state.flash(40, seconds: 1.2)
        state.blackout = true
        state.setRemoteHeld(false)
        check(state.blackout)
        check(state.lingers(40.1))
        state.hide()
        check(!state.blackout)
        check(!state.active(40.1))
        check(!state.lingers(40.1))
    }
    runTest("presentation_box_two_holds_cancel_and_flash_preview") {
        var state = Presentation(effect: .box)
        let aim = Point(x: 50, y: 60)
        let start = Point(x: 300, y: 400)
        let end = Point(x: 100, y: 250)
        state.setRemoteHeld(true)
        state.beginBox()
        checkEqual(state.boxView(aim, now: 0), .aim(aim))
        checkEqual(state.boxView(start, now: 0), .aim(start))
        state.finishBox(start)
        state.setRemoteHeld(false)
        checkEqual(state.boxView(end, now: 0), .anchor(start))
        check(state.active(1))
        check(state.lingers(1))
        state.setRemoteHeld(true)
        state.beginBox()
        let dragged = Rect(x: 100, y: 250, width: 200, height: 150)
        checkEqual(state.boxView(end, now: 0), .rect(dragged))
        state.finishBox(end)
        state.setRemoteHeld(false)
        checkEqual(state.boxView(aim, now: 0), .rect(dragged))
        check(state.active(1))
        state.setRemoteHeld(true)
        state.beginBox()
        checkEqual(state.boxView(aim, now: 0), .aim(aim))
        state.finishBox(aim)
        state.setRemoteHeld(false)
        state.setRemoteHeld(true)
        state.beginBox()
        state.finishBox(Point(x: 53, y: 62))
        state.setRemoteHeld(false)
        checkEqual(state.boxView(aim, now: 0), nil)
        check(!state.active(1))
        state.setRemoteHeld(true)
        state.beginBox()
        state.finishBox(start)
        state.setRemoteHeld(false)
        state.setRemoteHeld(true)
        state.beginBox()
        state.hide()
        state.finishBox(end)
        state.setRemoteHeld(false)
        check(!state.hasBox())
        state.effect = .spotlight
        state.setRemoteHeld(true)
        state.beginBox()
        state.finishBox(end)
        check(!state.hasBox())
        var sample = Presentation(effect: .box)
        let point = Point(x: 500, y: 300)
        sample.flash(1, seconds: 1.2)
        checkEqual(sample.boxView(point, now: 1.5), .rect(Rect(x: 380, y: 225, width: 240, height: 150)))
        checkEqual(sample.boxView(point, now: 2.5), nil)
        sample.preview(3, seconds: 10)
        checkEqual(sample.boxView(point, now: 4), .rect(Rect(x: 380, y: 225, width: 240, height: 150)))
    }
}

private func settingsRegressions() {
    runTest("settings_defaults_roundtrip_and_damaged_values") {
        let defaults = Settings()
        checkEqual(defaults.cycle, [true, true, false, false])
        checkEqual(defaults.screenReminder, .onVibrationFailure)
        checkEqual(defaults.updateCheck, .weekly)
        checkEqual(defaults.lastUpdateCheck, nil)
        checkEqual(defaults.nextHold, .playFromCurrent)
        checkEqual(defaults.backHold, .blackScreen)
        checkEqual(defaults.spotlightEnabled, true)
        checkEqual(defaults.xiaomiEnabled, true)
        checkEqual(defaults.timers, [nil, nil, nil])
        checkEqual(defaults.countdownMinutes, 5)
        checkEqual(defaults.laserSize, DEFAULT_LASER_SIZE)
        checkEqual(defaults.boxBorder, DEFAULT_BOX_BORDER)
        let settings = Settings(cycle: [false, true, true, true], nextHold: .endShow, backHold: .none,
                                spotlightEnabled: false, xiaomiEnabled: false,
                                timers: [15, nil, 30], radius: 220, shade: 0.45, zoom: 3,
                                laserSize: 26, boxBorder: 4, screenReminder: .always,
                                countdownMinutes: 12, updateCheck: .monthly, lastUpdateCheck: 1_790_000_000)
        checkEqual(Settings.parse(settings.serialize()), settings)
        let damaged = Settings.parse("junk\nnext-hold=explode\ntimers=0,abc,601\ncycle=\n")
        checkEqual(damaged.nextHold, .playFromCurrent)
        checkEqual(damaged.timers, [nil, nil, nil])
        checkEqual(damaged.cycle, [false, false, false, false])
        checkEqual(Settings.parse("radius=9999\n").radius, 500)
        checkEqual(Settings.parse("radius=NaN\n").radius, DEFAULT_RADIUS)
        checkEqual(Settings.parse("shade=5\n").shade, 0.9)
        checkEqual(Settings.parse("shade=inf\n").shade, DEFAULT_SHADE)
        checkEqual(Settings.parse("zoom=2.4\n").zoom, 2)
        checkEqual(Settings.parse("zoom=99\n").zoom, 4)
        checkEqual(Settings.parse("spotlight_enabled=false\nxiaomi_enabled=0\n").spotlightEnabled, false)
        checkEqual(Settings.parse("spotlight_enabled=false\nxiaomi_enabled=0\n").xiaomiEnabled, false)
        checkEqual(Settings.parse("spotlight_enabled=maybe\nxiaomi_enabled=yes\n").spotlightEnabled, true)
        checkEqual(Settings.parse("spotlight_enabled=maybe\nxiaomi_enabled=yes\n").xiaomiEnabled, true)
        checkEqual(Settings.parse("laser_size=2\n").laserSize, MIN_LASER_SIZE)
        checkEqual(Settings.parse("laser_size=99\n").laserSize, MAX_LASER_SIZE)
        checkEqual(Settings.parse("laser_size=NaN\n").laserSize, DEFAULT_LASER_SIZE)
        checkEqual(Settings.parse("box_border=0\n").boxBorder, MIN_BOX_BORDER)
        checkEqual(Settings.parse("box_border=99\n").boxBorder, MAX_BOX_BORDER)
        checkEqual(Settings.parse("box_border=inf\n").boxBorder, DEFAULT_BOX_BORDER)
        let countdown = Settings(nextHold: .countdown, countdownMinutes: 25)
        checkEqual(Settings.parse(countdown.serialize()), countdown)
        check(countdown.serialize().contains("next-hold=countdown"))
        for (text, minutes): (String, UInt32) in [("radius=200", 5), ("countdown_minutes=0", 1), ("countdown_minutes=500", 99), ("countdown_minutes=x", 5)] {
            checkEqual(Settings.parse(text).countdownMinutes, minutes)
        }
    }
    runTest("settings_effect_cycle_minute_validation_and_reminder_modes") {
        var settings = Settings()
        checkEqual(settings.nextEffect(current: .spotlight, magnifyAllowed: true), .laser)
        checkEqual(settings.nextEffect(current: .laser, magnifyAllowed: true), .spotlight)
        checkEqual(settings.nextEffect(current: .magnify, magnifyAllowed: true), .spotlight)
        settings.cycle = [true, false, true, false]
        checkEqual(settings.nextEffect(current: .spotlight, magnifyAllowed: true), .magnify)
        checkEqual(settings.nextEffect(current: .spotlight, magnifyAllowed: false), .spotlight)
        settings.cycle = [false, false, true, false]
        checkEqual(settings.nextEffect(current: .spotlight, magnifyAllowed: false), nil)
        settings.cycle = [false, false, false, false]
        checkEqual(settings.nextEffect(current: .laser, magnifyAllowed: true), nil)
        settings.cycle = [true, false, false, true]
        checkEqual(settings.nextEffect(current: .spotlight, magnifyAllowed: false), .box)
        checkEqual(settings.nextEffect(current: .box, magnifyAllowed: false), .spotlight)
        checkEqual(try parseMinutes(" "), nil)
        checkEqual(try parseMinutes(" 25 "), 25)
        for bad in ["0", "601", "-1", "1.5", "x"] { expectError { _ = try parseMinutes(bad) } }
        check(!ScreenReminder.off.shows(vibrated: false))
        check(ScreenReminder.onVibrationFailure.shows(vibrated: false))
        check(!ScreenReminder.onVibrationFailure.shows(vibrated: true))
        check(ScreenReminder.always.shows(vibrated: true))
    }
    runTest("settings_directory_migration_and_instance_reacquisition") {
        let manager = FileManager.default
        let base = manager.temporaryDirectory.appendingPathComponent("ob-regression-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: base) }
        let old = base.appendingPathComponent("Spotlight RS")
        let new = base.appendingPathComponent("Orange Beam")
        try manager.createDirectory(at: old, withIntermediateDirectories: true)
        try "radius=200\n".write(to: old.appendingPathComponent("settings.conf"), atomically: true, encoding: .utf8)
        checkEqual(try migrateDir(old: old, new: new), true)
        check(!manager.fileExists(atPath: old.path))
        try manager.createDirectory(at: old, withIntermediateDirectories: true)
        try "radius=300\n".write(to: old.appendingPathComponent("settings.conf"), atomically: true, encoding: .utf8)
        checkEqual(try migrateDir(old: old, new: new), false)
        check(manager.fileExists(atPath: old.path))
        checkEqual(try String(contentsOf: new.appendingPathComponent("settings.conf"), encoding: .utf8), "radius=200\n")
        let lockPath = base.appendingPathComponent("instance.lock")
        let first = try InstanceLock.acquire(lockPath)
        check(first != nil)
        checkEqual(try InstanceLock.acquire(lockPath) == nil, true)
        first?.release()
        let replacement = try InstanceLock.acquire(lockPath)
        check(replacement != nil)
        replacement?.release()
    }
    runTest("presentation_timers_fire_once_and_restart_rearms") {
        let timers: [UInt32?] = [1, nil, 2]
        var timer = PresentationTimer()
        check(timer.due(1000, timers: timers).isEmpty)
        timer.start(100)
        check(timer.due(159.9, timers: timers).isEmpty)
        checkEqual(timer.due(160, timers: timers), [0])
        check(timer.due(200, timers: timers).isEmpty)
        checkEqual(timer.due(400, timers: timers), [2])
        check(timer.due(10000, timers: timers).isEmpty)
        timer.start(500)
        checkEqual(timer.due(700, timers: timers), [0, 2])
        timer.stop()
        check(timer.due(10000, timers: timers).isEmpty)
        checkEqual(timer.elapsed(1), nil)
    }
}

private func updateRegressions() {
    runTest("update_semver_order_and_release_channel_selection") {
        func version(_ text: String) throws -> Version {
            guard let parsed = Version.parse(text) else { throw MessageError("invalid version \(text)") }
            return parsed
        }
        checkEqual(try version("v1.0").compare(to: version("1.0.0")), .equal)
        let ordered = ["0.2.0", "1.0-beta", "1.0-beta.2", "1.0-beta.10", "1.0-rc.1", "1.0", "1.0.1"]
        for (a, b) in zip(ordered, ordered.dropFirst()) {
            checkEqual(try version(a).compare(to: version(b)), .less)
        }
        checkEqual(try version("v1.0-beta.2+build.5").asString, "1.0-beta.2")
        for bad in ["", "v", "1..0", "1.x", "1.0-", "1.0-beta..2"] { checkEqual(Version.parse(bad), nil) }
        var releases = [Release(tag: "v1.0-beta", prerelease: true, url: "a"),
                        Release(tag: "v1.0-beta.3", prerelease: true, url: "b"),
                        Release(tag: "v0.9", prerelease: false, url: "c"),
                        Release(tag: "not-a-version", prerelease: false, url: "d")]
        let beta = try version("1.0.0-beta.2")
        checkEqual(newerRelease(current: beta, releases: releases)?.release.url, "b")
        checkEqual(newerRelease(current: try version("0.8"), releases: releases)?.release.url, "c")
        checkEqual(newerRelease(current: try version("1.0-beta.3"), releases: releases)?.release, nil)
        releases.append(Release(tag: "v1.0", prerelease: false, url: "e"))
        checkEqual(newerRelease(current: beta, releases: releases)?.release.url, "e")
        check(Version.parse(orangeBeamVersion) != nil)
    }
    runTest("update_check_interval_and_clock_rollback") {
        let week: UInt64 = 7 * 24 * 3600
        check(!UpdateCheck.off.isDue(lastCheck: nil, now: 1000))
        check(UpdateCheck.weekly.isDue(lastCheck: nil, now: 1000))
        check(!UpdateCheck.weekly.isDue(lastCheck: 1000, now: 1000 + week - 1))
        check(UpdateCheck.weekly.isDue(lastCheck: 1000, now: 1000 + week))
        check(UpdateCheck.daily.isDue(lastCheck: 1000, now: 1000 + 24 * 3600))
        check(UpdateCheck.monthly.isDue(lastCheck: 5000, now: 4000))
        for mode in UpdateCheck.all { checkEqual(UpdateCheck.fromKey(mode.key), mode) }
    }
}

private func countdownRegressions() {
    runTest("countdown_setup_boundaries_and_adjustments_reset_delay") {
        var countdown = Countdown()
        countdown.toggle(100, lastMinutes: 7)
        checkEqual(countdown, .setup(minutes: 7, startAt: 103))
        countdown.cancel()
        countdown.toggle(100, lastMinutes: 0)
        checkEqual(countdown, .setup(minutes: 1, startAt: 103))
        for step in 0..<3 { countdown.adjust(-1, now: 100 + Double(step)) }
        checkEqual(countdown, .setup(minutes: 1, startAt: 105))
        countdown.cancel()
        countdown.toggle(100, lastMinutes: 99)
        for step in 0..<3 { countdown.adjust(1, now: 100 + Double(step)) }
        checkEqual(countdown, .setup(minutes: 99, startAt: 105))
        checkEqual(clampMinutes(1000), 99)
        countdown.cancel()
        countdown.toggle(100, lastMinutes: 5)
        checkEqual(countdown.tick(102.9), nil)
        countdown.adjust(1, now: 102.9)
        checkEqual(countdown.tick(103), nil)
        checkEqual(countdown.tick(105.9), .started(6))
        checkEqual(countdown.remaining(105.9), 360)
    }
    runTest("countdown_deadline_close_remaining_and_page_key_scope") {
        var countdown = Countdown()
        check(!countdown.wantsPageKeys())
        checkEqual(countdown.remaining(100), nil)
        countdown.toggle(100, lastMinutes: 1)
        check(countdown.wantsPageKeys())
        checkEqual(countdown.remaining(100), nil)
        checkEqual(countdown.tick(103), .started(1))
        check(!countdown.wantsPageKeys())
        checkEqual(countdown.remaining(103), 60)
        checkEqual(countdown.remaining(162.8), 1)
        checkEqual(countdown.remaining(163), 0)
        checkEqual(countdown.remaining(164), 0)
        checkEqual(countdown.tick(162.9), nil)
        checkEqual(countdown.tick(163), .timeUp)
        check(!countdown.wantsPageKeys())
        checkEqual(countdown.tick(167.9), nil)
        checkEqual(countdown.tick(168), .closed)
        checkEqual(countdown, .idle)
    }
    runTest("countdown_toggle_and_adjust_outside_setup") {
        for state: Countdown in [.idle, .running(deadline: 100), .finished(until: 105)] {
            var countdown = state
            countdown.adjust(1, now: 100)
            checkEqual(countdown, state)
        }
        for state: Countdown in [.setup(minutes: 5, startAt: 103), .running(deadline: 200), .finished(until: 105)] {
            var countdown = state
            countdown.toggle(100, lastMinutes: 5)
            checkEqual(countdown, .idle)
            countdown = state
            countdown.cancel()
            checkEqual(countdown, .idle)
            check(!countdown.wantsPageKeys())
        }
    }
}
