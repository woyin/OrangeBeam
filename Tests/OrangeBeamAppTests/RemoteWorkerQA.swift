import Foundation
@testable import OrangeBeamAppKit
import OrangeBeamCore

/// Offline regression entry point. Uses the real worker/transport and never
/// enumerates, opens or writes an IOKit device.
func qaRemoteWorker() throws {
    func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw MessageError("RemoteWorker QA: " + message) }
    }

    let queue = HIDReportQueue()
    queue.receive([1]); queue.receive([0])
    let pressed = try queue.read(1)
    let released = try queue.read(1)
    try require(pressed == [1] && released == [0], "FIFO lost a release")
    for _ in 0...HIDReportQueue.capacity { queue.receive([1]) }
    var overflowDetected = false
    do { _ = try queue.read(1) } catch { overflowDetected = true }
    try require(overflowDetected, "overflow must terminate the input stream")

    let unknown = UnrestoredEntry(cid: 0x1234, reporting: Reporting(flags: 0, mappedTo: 0x1234))
    let original = UnrestoredEntry(cid: TOP_HOLD, reporting: Reporting(flags: 0, mappedTo: TOP_HOLD))
    let pageOriginal = UnrestoredEntry(cid: NEXT_SHORT, reporting: Reporting(flags: 0, mappedTo: NEXT_SHORT))
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let file = folder.appendingPathComponent("diverted-controls.txt")
    defer { try? FileManager.default.removeItem(at: folder) }
    let device = QARemoteDevice(savedPageKey: true)
    let events = QARemoteEvents()
    let worker = RemoteWorker.start(unrestored: [unknown, original, pageOriginal], pointerSpeed: .slow25,
                                    isBluetooth: true, open: { device },
                                    persist: { try AppStorage.writeUnrestored($0, to: file) }, notify: events.append)
    defer { _ = worker.stop() }
    try require(events.speedUnavailable.wait(timeout: .now() + 3) == .success, "initial speed failure not reported")
    try require(events.connectedRecord.contains(unknown) && events.connectedRecord.contains(original), "saved record dropped on adoption")
    try require(!events.connectedRecord.contains(pageOriginal), "verified short-key restoration retained stale record")
    try require(worker.setPointerSpeed(preset: .custom(25), customPercent: 75), "speed retry rejected")
    try require(events.speedChanged.wait(timeout: .now() + 3) == .success, "speed retry missing")
    try require(events.actualSpeed == 0x0f00, "retry ignored the latest preset")
    try require(events.buttonEdges.suffix(2).elementsEqual([true, false]), "speed transaction lost button edges")
    try require(worker.setPointerSpeed(preset: .half50, customPercent: 0), "live speed update rejected")
    try require(events.speedChanged.wait(timeout: .now() + 3) == .success && events.actualSpeed == 0x0a00, "live speed update failed")
    try require(events.buttonEdges.suffix(2).elementsEqual([true, false]), "live update lost release")
    let saved = parseUnrestored(try String(contentsOf: file, encoding: .utf8))
    try require(saved.contains(original) && !saved.contains(pageOriginal), "missing on-disk control record")
    let timeout = worker.join(timeout: 0.01)
    try require(timeout.error != nil && timeout.unrestored.contains(original), "timed-out join reported success or lost recovery record")
    try require(worker.isRunning, "timed-out join marked live worker completed")
    let result = worker.stop()
    try require(result.unrestored == [unknown], "successful restoration removed unrelated record or kept restored record")
    try require(device.speed == 0x1400 && device.flags[TOP_HOLD] == 0, "cleanup did not restore originals")
    try require(worker.stop().unrestored == result.unrestored, "second stop changed outcome")
    try require(!worker.vibrate(reminder: "late"), "finished worker accepted command")

    let leftover = parseUnrestored(try String(contentsOf: file, encoding: .utf8))
    try require(leftover == [unknown], "disk record diverged after cleanup")
    try AppStorage.writeUnrestored([], to: file)
    try require(!FileManager.default.fileExists(atPath: file.path), "empty recovery file retained")
    let failed = QARemoteDevice(failPagePair: true)
    let failureEvents = QARemoteEvents()
    let third = RemoteWorker.start(unrestored: [original], pointerSpeed: .default, isBluetooth: true,
                                   open: { failed }, notify: failureEvents.append)
    defer { _ = third.stop() }
    try require(failureEvents.speedUnavailable.wait(timeout: .now() + 3) == .success, "page-pair setup")
    try require(third.setPageKeysDiverted(true), "page takeover rejected")
    try require(failureEvents.pageRefused.wait(timeout: .now() + 3) == .success, "partial page takeover not refused")
    try require(third.stop().unrestored.contains(pageOriginal), "failed partial rollback dropped page key original")

    let unplugged = QARemoteDevice()
    let unplugEvents = QARemoteEvents()
    let second = RemoteWorker.start(unrestored: [original], pointerSpeed: .default,
                                    isBluetooth: true, open: { unplugged }, notify: unplugEvents.append)
    defer { _ = second.stop() }
    try require(unplugEvents.speedUnavailable.wait(timeout: .now() + 3) == .success, "second session setup")
    unplugged.reports.end("offline disconnect")
    let unplugResult = second.join(timeout: 3)
    try require(unplugResult.error != nil && unplugResult.unrestored.contains(original), "disconnect did not preserve unresolved lease")
    try require(unplugEvents.disconnected.wait(timeout: .now() + 3) == .success, "disconnect did not end worker")
    try require(!second.isRunning && unplugEvents.buttonEdges.last == false, "disconnect failed to hide held state")
    let blocked = QARemoteDevice()
    blocked.clearTop()
    let denied = RemoteWorker.start(unrestored: [], pointerSpeed: .default, isBluetooth: true,
        open: { blocked }, persist: { _ in throw MessageError("offline read-only volume") }, notify: { _ in })
    let deniedResult = denied.join(timeout: 3)
    try require(deniedResult.error != nil && !denied.isRunning && blocked.writes == 0, "control changed without a durable record")
    // Connected-idle worker: the first button report, a queued command and
    // stop must not wait for the longer idle read timeout.
    let idleDevice = QARemoteDevice()
    idleDevice.clearTop()
    let idleEvents = QARemoteEvents()
    let idle = RemoteWorker.start(unrestored: [], pointerSpeed: .default, isBluetooth: true,
                                  open: { idleDevice }, notify: idleEvents.append)
    defer { _ = idle.stop() }
    try require(idleEvents.connected.wait(timeout: .now() + 3) == .success, "idle setup: not connected")
    try require(idleEvents.speedUnavailable.wait(timeout: .now() + 3) == .success, "idle setup: no speed failure")
    Thread.sleep(forTimeInterval: 0.15)
    let firstKeyStart = Date()
    var notification = [UInt8](repeating: 0, count: 20)
    notification[0...3] = [0x11, 0xff, 5, 0]
    notification[4...5] = [UInt8(TOP_HOLD >> 8), UInt8(TOP_HOLD & 0xff)]
    idleDevice.reports.receive(notification)
    try require(idleEvents.topHeldEdge.wait(timeout: .now() + 1) == .success, "first button report dropped while idle")
    try require(Date().timeIntervalSince(firstKeyStart) < 0.4, "first button report waited for the idle timeout")
    Thread.sleep(forTimeInterval: 0.15)
    let commandStart = Date()
    try require(idle.setPointerSpeed(preset: .half50, customPercent: 50), "idle command rejected")
    try require(idleEvents.speedChanged.wait(timeout: .now() + 1) == .success, "idle command not handled")
    let commandElapsed = Date().timeIntervalSince(commandStart)
    try require(commandElapsed < 0.4, "idle command waited for the idle timeout: \(commandElapsed)")
    Thread.sleep(forTimeInterval: 0.15)
    let stopStart = Date()
    let idleResult = idle.stop()
    try require(idleResult.error == nil, "idle stop reported an error")
    try require(Date().timeIntervalSince(stopStart) < 0.4, "stop waited for the idle timeout")
    print("PASS worker recovery, failed persistence, input edges, queue overflow, idle wake and disconnect")
}

private final class QARemoteEvents {
    let speedUnavailable = DispatchSemaphore(value: 0)
    let speedChanged = DispatchSemaphore(value: 0)
    let disconnected = DispatchSemaphore(value: 0)
    let pageRefused = DispatchSemaphore(value: 0)
    let topHeldEdge = DispatchSemaphore(value: 0)
    let connected = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var record: Unrestored = []
    private var edges: [Bool] = []
    private var speed: UInt16 = 0

    var connectedRecord: Unrestored { lock.lock(); defer { lock.unlock() }; return record }
    var buttonEdges: [Bool] { lock.lock(); defer { lock.unlock() }; return edges }
    var actualSpeed: UInt16 { lock.lock(); defer { lock.unlock() }; return speed }

    func append(_ event: RemoteEvent) {
        lock.lock()
        defer { lock.unlock() }
        switch event {
        case let .connected(_, _, entries): record = entries; connected.signal()
        case let .topHeld(held):
            edges.append(held)
            if held { topHeldEdge.signal() }
        case .pointerSpeedUnavailable: speedUnavailable.signal()
        case let .pointerSpeed(actual, _): speed = actual; speedChanged.signal()
        case .disconnected: disconnected.signal()
        case .pageKeys(.refused, _): pageRefused.signal()
        default: break
        }
    }
}

private final class QARemoteDevice: RemoteDeviceSession {
    let reports = HIDReportQueue()
    private let controls = [TOP_HOLD, SWITCH_HIGHLIGHT, NEXT_HOLD, BACK_HOLD, NEXT_SHORT, BACK_SHORT]
    private(set) var flags: [UInt16: UInt8] = [TOP_HOLD: 1]
    private(set) var speed: UInt16 = 0x1400
    func clearTop() { flags[TOP_HOLD] = 0 }
    private(set) var writes = 0
    private var rejectInitialSpeed = true
    private let failPagePair: Bool

    init(savedPageKey: Bool = false, failPagePair: Bool = false) {
        self.failPagePair = failPagePair
        if savedPageKey { flags[NEXT_SHORT] = 1 }
    }

    func checkTransaction() throws { try reports.check() }
    func readReport(_ milliseconds: Int) throws -> [UInt8]? { try reports.read(milliseconds) }
    func wakeRead() { reports.wake() }
    func close() { reports.end("closed") }

    private func bytes(_ value: UInt16) -> [UInt8] { [UInt8(value >> 8), UInt8(value & 0xff)] }

    func write(_ bytes: [UInt8]) throws {
        try reports.check()
        let request = try Report.parse(bytes)
        let p = request.payload
        let cid = UInt16(p[0]) << 8 | UInt16(p[1])
        var payload: [UInt8] = []
        switch (request.feature, request.function) {
        case (0, 0):
            payload = [cid == 0x1b04 ? 5 : cid == POINTER_SPEED_FEATURE ? 6 : 0]
        case (5, 0): payload = [UInt8(controls.count)]
        case (5, 1):
            payload = self.bytes(controls[Int(p[0])]) + [0, 0, 0x20, 0, 0, 0, 0]
        case (5, 2):
            payload = self.bytes(cid) + [flags[cid, default: 0]] + self.bytes(cid) + [0]
        case (5, 3):
            writes += 1
            if failPagePair && ((cid == BACK_SHORT && p[2] & 1 != 0) || (cid == NEXT_SHORT && p[2] & 1 == 0)) {
                throw MessageError("simulated page control write failure")
            }
            flags[cid] = p[2] & 1
        case (6, 0):
            if rejectInitialSpeed {
                rejectInitialSpeed = false
                throw MessageError("simulated initial speed read failure")
            }
            payload = self.bytes(speed)
        case (6, 1):
            speed = cid
            var notification = [UInt8](repeating: 0, count: 20)
            notification[0...3] = [0x11, 0xff, 5, 0]
            notification[4...5] = self.bytes(TOP_HOLD)[0...1]
            reports.receive(notification)
            notification[4...5] = [0, 0]
            reports.receive(notification)
        default: throw MessageError("unexpected offline HID request")
        }
        let reply = try Report.request(device: request.device, feature: request.feature,
                                       function: request.function, softwareId: request.softwareId, payload: payload)
        reports.receive(reply.bytes)
    }
}
