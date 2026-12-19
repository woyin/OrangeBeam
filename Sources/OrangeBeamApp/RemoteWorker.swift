import Foundation
import IOKit.hid
import OrangeBeamCore

// MARK: - Public vocabulary

/// Gestures the firmware reports as held control IDs, decoded on their press edge.
enum RemoteGesture: Equatable {
    case doubleClick
    case nextHold
    case backHold
    /// Short press of a page key while the classroom countdown diverts them.
    case nextShort
    case backShort
}

/// What happened to the short page-turn keys, so the setup hint can wait for
/// the device's answer instead of guessing.
enum RemotePageKeysOutcome: Equatable {
    /// Diverted by this session; short presses adjust the minutes.
    case diverted
    /// The device or another client refused; setup runs without adjustment.
    case refused
    /// Released; the device sends arrow keys natively again.
    case released
}

/// Semantic state changes only; raw reports never cross the thread boundary.
enum RemoteEvent {
    /// Transport name, a warning when optional gestures are unavailable, and
    /// the complete crash-recovery record after this session leased controls.
    case connected(transport: String, warning: String?, unrestored: Unrestored)
    /// The worker ended (disconnect, sleep, error or an explicit stop).
    case disconnected
    /// Battery percentage and BATTERY_STATUS state byte (1-3 = charging).
    case battery(level: UInt8, status: UInt8)
    /// Speed the device confirmed after a write, plus the original to restore.
    case pointerSpeed(actualRaw: UInt16, originalRaw: UInt16)
    /// POINTER_SPEED is unsupported or failed; button features keep working.
    case pointerSpeedUnavailable(String)
    /// Top button held or released; drives the current effect.
    case topHeld(Bool)
    case gesture(RemoteGesture)
    /// A native page-turn key was pressed on the remote.
    case pageTurn
    /// The short page-turn keys were diverted, refused or released, with the
    /// record entries they still leave.
    case pageKeys(RemotePageKeysOutcome, Unrestored)
    /// The vibration carrying this reminder text could not be delivered.
    case vibrationFailed(String)
    case message(String)
}

/// Everything the main thread can ask the worker to do.
enum RemoteCommand {
    /// Reminder text travels with the request so a failure can show it.
    case vibrate(String)
    /// Take over (true) or release (false) the short page-turn keys.
    case setPageKeysDiverted(Bool)
    /// Change POINTER_SPEED through the live lease, relative to the baseline.
    /// customPercent resolves a .custom preset at execution time.
    case setPointerSpeed(preset: PointerSpeedPreset, customPercent: Int)
    case stop
}

/// Worker result plus controls whose restoration failed; returned through
/// join so it survives a user-initiated stop too.
struct RemoteOutcome {
    var error: String?
    var unrestored: Unrestored
}

// MARK: - Thread primitives

private final class RemoteFlag {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

private final class RemoteInbox {
    private let lock = NSLock()
    private var commands: [RemoteCommand] = []
    private var closed = false

    func push(_ command: RemoteCommand) {
        lock.lock()
        if !closed {
            commands.append(command)
        }
        lock.unlock()
    }

    func drain() -> [RemoteCommand] {
        lock.lock()
        defer { lock.unlock() }
        let drained = commands
        commands.removeAll(keepingCapacity: true)
        return drained
    }

    func close() {
        lock.lock()
        closed = true
        commands.removeAll()
        lock.unlock()
    }
}

// MARK: - Worker

/// Enumeration stays on AppKit's enduring main run loop; device I/O runs in a
/// worker. macOS handles cursor motion, so only semantic state reaches the UI.
final class RemoteWorker {
    /// Intensity and length confirmed perceptible on the tested unit.
    static let vibrationPayload: [UInt8] = [3, 0xe8, 200]

    private let stopFlag = RemoteFlag()
    private let inbox = RemoteInbox()
    private let notify: (RemoteEvent) -> Void
    private let pointerSpeed: PointerSpeedPreset
    private let finished = DispatchSemaphore(value: 0)
    private var thread: Thread?
    private var outcome = RemoteOutcome(error: nil, unrestored: [])
    private var joined = false

    private init(pointerSpeed: PointerSpeedPreset, notify: @escaping (RemoteEvent) -> Void) {
        self.pointerSpeed = pointerSpeed
        self.notify = notify
    }

    /// Enumerates on the calling (main) thread, then opens the vendor interface
    /// in the worker. Throws before a thread exists when no interface is found.
    static func start(
        unrestored: Unrestored,
        pointerSpeed: PointerSpeedPreset,
        notify: @escaping (RemoteEvent) -> Void
    ) throws -> RemoteWorker {
        try ensureInputAvailable()
        // IOHIDManager needs a run loop that outlives every reconnect; the main
        // one does. Enumerating in the worker would leave a dangling target.
        let interfaces = try enumerateSpotlightInterfaces()
        let candidates = interfaces.filter { $0.usagePage >= 0xff00 }
        let best = candidates.min { left, right in
            let leftRank = left.isBluetooth ? 0 : 1
            let rightRank = right.isBluetooth ? 0 : 1
            return leftRank < rightRank
        }
        guard let info = best else {
            throw MessageError(
                "未找到第一代 Spotlight；连接蓝牙或 USB 接收器后，点击连接遥控器。"
            )
        }

        let worker = RemoteWorker(pointerSpeed: pointerSpeed, notify: notify)
        let run = RemoteRun(
            info: info,
            preset: pointerSpeed,
            stop: worker.stopFlag,
            inbox: worker.inbox,
            notify: notify
        )
        let thread = Thread { [weak worker] in
            let result = run.execute()
            // Hide promptly, then announce the end; join() supplies the outcome.
            notify(.topHeld(false))
            notify(.disconnected)
            if let worker {
                worker.outcome = result
                worker.finished.signal()
            }
        }
        thread.name = "orange-beam Spotlight HID"
        worker.thread = thread
        thread.start()
        return worker
    }

    /// Queues one vibration; false when the worker has already exited.
    /// Asynchronous failures arrive as a vibrationFailed event.
    func vibrate(reminder: String) -> Bool {
        enqueue(.vibrate(reminder))
    }

    /// Queues the takeover (true) or release (false) of the short page keys.
    func setPageKeysDiverted(_ divert: Bool) -> Bool {
        enqueue(.setPageKeysDiverted(divert))
    }

    /// Queues a live POINTER_SPEED change; the readback arrives as a pointerSpeed event.
    func setPointerSpeed(preset: PointerSpeedPreset, customPercent: Int) -> Bool {
        enqueue(.setPointerSpeed(preset: preset, customPercent: customPercent))
    }

    var isRunning: Bool {
        !joined && !stopFlag.isSet
    }

    /// Stops the worker and blocks until it restored every lease it could.
    /// Safe to call twice; the second call returns the same outcome.
    func stop() -> RemoteOutcome {
        stopFlag.set()
        inbox.close()
        return join()
    }

    /// Synchronous join: waits for the worker thread to finish restoring the
    /// controls and pointer speed, then returns its outcome. Safe to call more
    /// than once; the worker signals before delivering its last events.
    @discardableResult
    func join() -> RemoteOutcome {
        if !joined {
            joined = true
            if let thread, !thread.isFinished {
                // Every read and transaction has a finite deadline; this bound
                // only protects a quit from a wedged device.
                if finished.wait(timeout: .now() + 15) == .timedOut {
                    logStandardError("REMOTE worker did not finish in time; forcing close")
                }
            }
            thread = nil
        }
        return outcome
    }

    private func enqueue(_ command: RemoteCommand) -> Bool {
        guard !joined, !stopFlag.isSet else { return false }
        inbox.push(command)
        return true
    }

    deinit {
        _ = stop()
    }
}

// MARK: - One worker session

/// Turns explicit held-control snapshots into events. Gestures fire on the
/// press edge: firmware reports the hold controls once its threshold is
/// reached, and the double click as a short pulse afterwards.
private final class ButtonReader {
    private let address: UInt8
    private let feature: UInt8
    private let notify: (RemoteEvent) -> Void
    private var held: [UInt16] = []

    init(address: UInt8, feature: UInt8, notify: @escaping (RemoteEvent) -> Void) {
        self.address = address
        self.feature = feature
        self.notify = notify
    }

    func clearHeld() {
        held.removeAll()
    }

    func handle(_ report: Report) {
        guard let now = activeControls(
            report,
            notificationIndex: address,
            feature: feature
        ) else { return }
        for cid in now where !held.contains(cid) {
            switch cid {
            case TOP_HOLD: notify(.topHeld(true))
            case SWITCH_HIGHLIGHT: notify(.gesture(.doubleClick))
            case NEXT_HOLD: notify(.gesture(.nextHold))
            case BACK_HOLD: notify(.gesture(.backHold))
            case NEXT_SHORT: notify(.gesture(.nextShort))
            case BACK_SHORT: notify(.gesture(.backShort))
            default: break
            }
        }
        if held.contains(TOP_HOLD) && !now.contains(TOP_HOLD) {
            notify(.topHeld(false))
        }
        held = now
    }
}

/// The mutable state of one connection attempt. Lives only on the worker
/// thread, so leases and the crash-recovery record need no locking.
private final class RemoteRun {
    private static let reprogControlsV4: UInt16 = 0x1b04
    private static let presenterControl: UInt16 = 0x1a00
    private static let batteryStatus: UInt16 = 0x1000

    private let info: HIDInterfaceInfo
    private let preset: PointerSpeedPreset
    private let stop: RemoteFlag
    private let inbox: RemoteInbox
    private let notify: (RemoteEvent) -> Void

    private var session: HIDDeviceSession?
    private var transport: Transport?
    private let index: UInt8 = 1
    private var feature: UInt8 = 0
    private var presenter: UInt8?
    private var batteryFeature: UInt8?
    private var speedFeature: UInt8?
    private var speedLease: TemporaryPointerSpeed?
    private var topLease: TemporaryTopButton?
    private var gestureLeases: [TemporaryTopButton] = []
    private var pageKeyLeases: [TemporaryTopButton] = []
    /// Controls this session leased, with their originals.
    private var leased: Unrestored = []
    /// Crash-recovery record: leftovers this session could not resolve plus
    /// every control it now diverts.
    private var observed: Unrestored
    private var buttons: ButtonReader?

    init(
        info: HIDInterfaceInfo,
        preset: PointerSpeedPreset,
        stop: RemoteFlag,
        inbox: RemoteInbox,
        notify: @escaping (RemoteEvent) -> Void
    ) {
        self.info = info
        self.preset = preset
        self.stop = stop
        self.inbox = inbox
        self.notify = notify
        self.observed = []
    }

    func execute() -> RemoteOutcome {
        var failure: String?
        do {
            try ensureInputAvailable()
            let session = try HIDDeviceSession(device: info.device)
            self.session = session
            try configure(session)
            failure = runLoop(session)
        } catch let error {
            failure = errorMessage(error)
        }
        return finish(failure: failure)
    }

    // MARK: Setup

    private func configure(_ session: HIDDeviceSession) throws {
        let transport: Transport = { request in
            try transact(session, request: request)
        }
        self.transport = transport

        guard let feature = try resolveFeature(
            session,
            index: index,
            code: Self.reprogControlsV4
        ) else {
            throw MessageError("遥控器未提供顶键控制功能。")
        }
        self.feature = feature
        // Vibration, battery and speed are optional; a failed lookup only hides them.
        presenter = try? resolveFeature(session, index: index, code: Self.presenterControl)
        batteryFeature = try? resolveFeature(session, index: index, code: Self.batteryStatus)
        speedFeature = try? resolveFeature(session, index: index, code: POINTER_SPEED_FEATURE)

        if stop.isSet {
            return
        }
        // The top hold is required. Gesture controls are optional: one already
        // owned by another client is left untouched and reported instead.
        let top = try TemporaryTopButton.startOrAdopt(
            transport: transport,
            index: index,
            feature: feature,
            cid: TOP_HOLD,
            unrestored: leftover(TOP_HOLD)
        )
        topLease = top
        leased = [UnrestoredEntry(cid: TOP_HOLD, reporting: top.original)]

        var unavailable: [String] = []
        let gestures: [(UInt16, String)] = [
            (SWITCH_HIGHLIGHT, "双击切换"),
            (NEXT_HOLD, "长按下一页"),
            (BACK_HOLD, "长按上一页"),
        ]
        for (cid, name) in gestures {
            if stop.isSet { break }
            do {
                let lease = try TemporaryTopButton.startOrAdopt(
                    transport: transport,
                    index: index,
                    feature: feature,
                    cid: cid,
                    unrestored: leftover(cid)
                )
                leased.append(UnrestoredEntry(cid: cid, reporting: lease.original))
                gestureLeases.append(lease)
            } catch let error {
                logStandardError("REMOTE gesture \(hex4(cid)) unavailable: \(errorMessage(error))")
                unavailable.append(name)
            }
        }

        // Leftover diversions of the short page keys must be restored now, not
        // when a countdown is next set up: otherwise the keys keep ignoring
        // presses after a restart.
        let restored = restoreLeftovers(
            transport: transport,
            index: index,
            feature: feature,
            cids: SHORT_PAGE_KEYS,
            leftover: { self.leftover($0) }
        )
        observed.removeAll { restored.contains($0.cid) }
        // Every leased control is now owned (and will be restored) by this session.
        let leasedCids = leased.map { $0.cid }
        observed.removeAll { leasedCids.contains($0.cid) }

        logStandardError(
            "REMOTE READY transport=\(info.isBluetooth ? "Bluetooth" : "USB") "
                + "query=\(String(format: "%02x", Int(index))) "
                + "notifications=\(String(format: "%02x", Int(address))) "
                + "feature=\(String(format: "%02x", Int(feature))) "
                + "gestures=\(gestureLeases.count) presenter=\(presenter.map { String(format: "%02x", Int($0)) } ?? "none")"
        )

        var warning: String? = unavailable.isEmpty
            ? nil
            : unavailable.joined(separator: "、") + "不可用（可能被其他软件占用）。"
        if presenter == nil {
            warning = (warning ?? "") + "设备未提供振动功能，计时器只在屏幕上提示。"
        }

        notify(
            .connected(
                transport: info.isBluetooth ? "蓝牙" : "USB",
                warning: warning,
                unrestored: startRecord(unresolved: observed, leased: leased)
            )
        )

        buttons = ButtonReader(address: address, feature: feature, notify: notify)
        startPointerSpeed(transport: transport)
    }

    /// Reads the hardware baseline, writes the configured preset and reports the
    /// readback. A missing or failing POINTER_SPEED never blocks the buttons.
    private func startPointerSpeed(transport: @escaping Transport) {
        guard let speedFeature else {
            notify(.pointerSpeedUnavailable("设备未提供指针速度调节（0x2205）"))
            return
        }
        guard let session else { return }
        do {
            let reply = try transactObserving(
                session,
                request: try getPointerSpeedRequest(device: index, feature: speedFeature)
            ) { [weak self] report in
                self?.buttons?.handle(report)
            }
            guard let baseline = parsePointerSpeed(reply: reply) else {
                throw MessageError("设备没有返回当前指针速度")
            }
            let target = preset.targetRaw(baseline: baseline)
            let lease = try TemporaryPointerSpeed.start(
                transact: transport,
                device: index,
                feature: speedFeature,
                targetRaw: target
            )
            speedLease = lease
            notify(.pointerSpeed(actualRaw: lease.actualRaw, originalRaw: lease.originalRaw))
            if lease.actualRaw != target {
                logStandardError(
                    "REMOTE pointer speed limited: asked \(hex4(target)), "
                        + "device reported \(hex4(lease.actualRaw))"
                )
            }
        } catch let error {
            logStandardError("REMOTE pointer speed unavailable: \(errorMessage(error))")
            notify(.pointerSpeedUnavailable(errorMessage(error)))
            notify(.message("指针速度调节不可用；按键功能不受影响。"))
        }
    }

    // MARK: Main loop

    private func runLoop(_ session: HIDDeviceSession) -> String? {
        var keysDown = false
        var paused = false
        // Read at once, then every five minutes; the device reports coarse steps.
        var batteryDue = Date()

        while !stop.isSet {
            for command in inbox.drain() {
                switch command {
                case .stop:
                    stop.set()
                case let .setPageKeysDiverted(divert):
                    takePageKeys(divert)
                case let .vibrate(reminder):
                    vibrate(reminder)
                case let .setPointerSpeed(preset, customPercent):
                    applyPointerSpeed(preset, customPercent: customPercent)
                }
            }
            if stop.isSet { break }

            if let batteryFeature, Date() >= batteryDue {
                batteryDue = Date().addingTimeInterval(300)
                readBattery(session, feature: batteryFeature)
            }

            // Secure Input (a focused password field) blocks HID reads. Pause
            // with the leases kept; restoring now would fail and strand them.
            if secureInputEnabled() {
                if !paused {
                    paused = true
                    notify(.topHeld(false))
                    buttons?.clearHeld()
                    notify(
                        .message(
                            "安全输入已开启（例如密码框获得焦点），遥控器暂停；离开密码框后自动恢复。"
                        )
                    )
                }
                Thread.sleep(forTimeInterval: 0.2)
                continue
            }
            if paused {
                paused = false
                notify(.message("安全输入已关闭，遥控器已恢复。"))
            }

            guard let bytes = session.readTimeout(100) else { continue }
            // Keyboard report 1: modifiers, reserved, keys. Page turns arrive
            // here natively; only the press edge counts.
            if bytes.first == 0x01, bytes.count >= 3 {
                let down = bytes[2...].contains { $0 != 0 }
                if down && !keysDown {
                    notify(.pageTurn)
                }
                keysDown = down
            }
            if let report = try? Report.parse(bytes) {
                buttons?.handle(report)
            }
        }
        return nil
    }

    private func readBattery(_ session: HIDDeviceSession, feature: UInt8) {
        do {
            let request = try Report.request(
                device: index,
                feature: feature,
                function: 0,
                softwareId: SOFTWARE_ID
            )
            let reply = try transactObserving(session, request: request) { [weak self] report in
                self?.buttons?.handle(report)
            }
            let payload = reply.payload
            guard payload.count >= 3 else { return }
            notify(.battery(level: min(payload[0], 100), status: payload[2]))
        } catch let error {
            logStandardError("REMOTE battery read failed: \(errorMessage(error))")
        }
    }

    private func vibrate(_ reminder: String) {
        guard let presenter, let session else {
            notify(.vibrationFailed(reminder))
            return
        }
        do {
            let request = try Report.request(
                device: index,
                feature: presenter,
                function: 1,
                softwareId: SOFTWARE_ID,
                payload: RemoteWorker.vibrationPayload
            )
            // Button notifications read while waiting are still handled.
            _ = try transactObserving(session, request: request) { [weak self] report in
                self?.buttons?.handle(report)
            }
        } catch let error {
            logStandardError("REMOTE vibration failed: \(errorMessage(error))")
            notify(.vibrationFailed(reminder))
        }
    }

    // MARK: Pointer speed

    private func applyPointerSpeed(_ preset: PointerSpeedPreset, customPercent: Int) {
        var effective = preset
        if case .custom = preset {
            effective = .custom(clampSpeedPercent(customPercent))
        }
        guard let transport else { return }
        guard speedFeature != nil else {
            notify(.pointerSpeedUnavailable("设备未提供指针速度调节（0x2205）"))
            return
        }
        guard let lease = speedLease else {
            // The initial read failed; retry from a fresh baseline.
            startPointerSpeed(transport: transport)
            return
        }
        do {
            try lease.update(transact: transport, preset: effective)
            notify(.pointerSpeed(actualRaw: lease.actualRaw, originalRaw: lease.originalRaw))
        } catch let error {
            logStandardError("REMOTE pointer speed update failed: \(errorMessage(error))")
            notify(.message("指针速度未改变：\(errorMessage(error))"))
            notify(.pointerSpeed(actualRaw: lease.actualRaw, originalRaw: lease.originalRaw))
        }
    }

    // MARK: Page-key takeover

    private func takePageKeys(_ divert: Bool) {
        if divert {
            guard pageKeyLeases.isEmpty else { return }
            guard let session, transport != nil else { return }
            // Observing, so a top-button notification arriving mid-takeover is
            // not lost.
            let observing: Transport = { request in
                try transactObserving(session, request: request) { [weak self] report in
                    self?.buttons?.handle(report)
                }
            }
            do {
                let leases = try leaseControls(
                    transport: observing,
                    index: index,
                    feature: feature,
                    cids: SHORT_PAGE_KEYS,
                    leftover: { self.leftover($0) }
                )
                let held = leases.map { UnrestoredEntry(cid: $0.control, reporting: $0.original) }
                // This session now owns these keys.
                observed.removeAll { entry in held.contains { $0.cid == entry.cid } }
                pageKeyLeases = leases
                notify(.pageKeys(.diverted, pageKeyRecord(held: held)))
            } catch let error {
                // Setup still works; only adjustment is lost.
                logStandardError("REMOTE page keys unavailable: \(errorMessage(error))")
                notify(.pageKeys(.refused, pageKeyRecord(held: [])))
            }
        } else {
            if !pageKeyLeases.isEmpty {
                restoreLeases(&pageKeyLeases)
            }
            notify(.pageKeys(.released, pageKeyRecord(held: [])))
        }
    }

    /// The crash-recovery entries that concern the short page keys right now:
    /// leftovers this session could not resolve, plus the keys it holds.
    private func pageKeyRecord(held: Unrestored) -> Unrestored {
        startRecord(unresolved: observed, leased: held).filter { SHORT_PAGE_KEYS.contains($0.cid) }
    }

    // MARK: Cleanup

    private func finish(failure: String?) -> RemoteOutcome {
        // Hide promptly on read/disconnection failure, before cleanup transactions.
        notify(.topHeld(false))
        if !pageKeyLeases.isEmpty {
            restoreLeases(&pageKeyLeases)
        }
        notify(.pageKeys(.released, pageKeyRecord(held: [])))

        var restoreErrors: [String] = []
        if let top = topLease {
            gestureLeases.insert(top, at: 0)
            topLease = nil
        }
        for lease in gestureLeases.reversed() {
            let cid = lease.control
            let original = lease.original
            do {
                try lease.finish()
            } catch let error {
                logStandardError("REMOTE control \(hex4(cid)) restore failed: \(errorMessage(error))")
                restoreErrors.append("\(hex4(cid)): \(errorMessage(error))")
                observed.append(UnrestoredEntry(cid: cid, reporting: original))
            }
        }
        gestureLeases.removeAll()

        if let lease = speedLease, let transport {
            do {
                try lease.finish(transact: transport)
                notify(.pointerSpeed(actualRaw: lease.actualRaw, originalRaw: lease.originalRaw))
            } catch let error {
                logStandardError("REMOTE pointer speed restore failed: \(errorMessage(error))")
                restoreErrors.append("指针速度: \(errorMessage(error))")
            }
        }
        speedLease = nil

        if restoreErrors.isEmpty {
            logStandardError("REMOTE RESTORED and verified every diverted control")
        }
        let restore = restoreErrors.joined(separator: "; ")
        let message: String?
        switch (failure, restoreErrors.isEmpty) {
        case (nil, true):
            message = nil
        case let (error?, true):
            message = "\(error)；按键原值已恢复并校验。请重新连接。"
        case (nil, false):
            message = "RESTORE FAILED: \(restore)"
        case let (error?, false):
            message = "\(error); RESTORE FAILED: \(restore)"
        }

        session?.close()
        session = nil
        transport = nil
        buttons = nil
        return RemoteOutcome(error: message, unrestored: observed)
    }

    /// Restores every lease and records the ones that failed, so a later
    /// session can recognise and finish its own leftover diversion.
    private func restoreLeases(_ leases: inout [TemporaryTopButton]) {
        for lease in leases {
            let cid = lease.control
            let original = lease.original
            do {
                try lease.finish()
                logStandardError("REMOTE RESTORED and verified \(hex4(cid))")
            } catch let error {
                logStandardError("REMOTE control \(hex4(cid)) restore failed: \(errorMessage(error))")
                observed.append(UnrestoredEntry(cid: cid, reporting: original))
            }
        }
        leases.removeAll()
    }

    // MARK: Helpers

    private var address: UInt8 {
        notificationAddress(bluetooth: info.isBluetooth, receiverSlot: index)
    }

    /// Original state recorded by an earlier session whose restore failed.
    private func leftover(_ cid: UInt16) -> Reporting? {
        observed.first { $0.cid == cid }?.reporting
    }
}
