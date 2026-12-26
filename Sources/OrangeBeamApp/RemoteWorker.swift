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
}

/// Worker result plus controls whose restoration failed; returned through
/// join so it survives a user-initiated stop too.
struct RemoteOutcome {
    var error: String?
    var unrestored: Unrestored
    var timedOut = false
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
    private var onWake: (() -> Void)?

    /// Interrupts the worker's idle HID read so a queued command, stop or
    /// close is handled without waiting for the idle timeout.
    func setOnWake(_ wake: @escaping () -> Void) {
        lock.lock()
        onWake = wake
        lock.unlock()
    }

    func push(_ command: RemoteCommand) -> Bool {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return false
        }
        commands.append(command)
        let wake = onWake
        lock.unlock()
        wake?()
        return true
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
        let wake = onWake
        lock.unlock()
        wake?()
    }
}

/// The thread owns completion independently of the public worker handle, so
/// releasing the handle can request cleanup without blocking the caller.
private final class RemoteCompletion {
    private let condition = NSCondition()
    private var outcome: RemoteOutcome?
    private var recovery: Unrestored

    private let finished = DispatchGroup()

    init(unrestored: Unrestored) {
        recovery = unrestored
        finished.enter()
    }

    func whenFinished(_ callback: @escaping (RemoteOutcome) -> Void) {
        finished.notify(queue: .main) { [self] in
            callback(join(timeout: 0, onWorker: false))
        }
    }

    var isFinished: Bool {
        condition.lock()
        defer { condition.unlock() }
        return outcome != nil
    }

    func remember(_ record: Unrestored) {
        condition.lock()
        recovery = record
        condition.unlock()
    }

    func complete(_ result: RemoteOutcome) {
        condition.lock()
        outcome = result
        finished.leave()
        condition.broadcast()
        condition.unlock()
    }

    func join(timeout: TimeInterval, onWorker: Bool) -> RemoteOutcome {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while outcome == nil && !onWorker {
            if !condition.wait(until: deadline) { break }
        }
        return outcome ?? RemoteOutcome(
            error: "Spotlight 清理尚未完成；已保留恢复记录。", unrestored: recovery, timedOut: true
        )
    }
}

// MARK: - Worker

enum RemoteWorkerError: Error, Equatable {
    /// No paired Spotlight HID interface is present; the app retries silently.
    case deviceNotFound
}

/// Enumeration stays on AppKit's enduring main run loop; device I/O runs in a
/// worker. macOS handles cursor motion, so only semantic state reaches the UI.
final class RemoteWorker {
    /// Intensity and length confirmed perceptible on the tested unit.
    static let vibrationPayload: [UInt8] = [3, 0xe8, 200]

    private let stopFlag = RemoteFlag()
    private let inbox = RemoteInbox()
    private let completion: RemoteCompletion
    private var thread: Thread?

    private init(unrestored: Unrestored) {
        completion = RemoteCompletion(unrestored: unrestored)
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
            throw RemoteWorkerError.deviceNotFound
        }

        return start(unrestored: unrestored, pointerSpeed: pointerSpeed, isBluetooth: info.isBluetooth,
                     open: {
                         try ensureInputAvailable()
                         return try HIDDeviceSession(device: info.device)
                     }, secureInput: secureInputEnabled, persist: AppStorage.saveUnrestored, notify: notify)
    }

    static func start(
        unrestored: Unrestored,
        pointerSpeed: PointerSpeedPreset,
        isBluetooth: Bool,
        open: @escaping () throws -> RemoteDeviceSession,
        secureInput: @escaping () -> Bool = { false },
        persist: @escaping (Unrestored) throws -> Void = { _ in },
        notify: @escaping (RemoteEvent) -> Void
    ) -> RemoteWorker {
        let worker = RemoteWorker(unrestored: unrestored)
        let completion = worker.completion
        let inbox = worker.inbox
        let run = RemoteRun(
            isBluetooth: isBluetooth, open: open, secureInput: secureInput,
            preset: pointerSpeed, observed: unrestored,
            stop: worker.stopFlag, inbox: worker.inbox,
            remember: { record in
                try persist(record)
                completion.remember(record)
            }, notify: notify
        )
        let thread = Thread {
            let result = run.execute()
            inbox.close()
            completion.complete(result)
            notify(.disconnected)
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

    func whenFinished(_ callback: @escaping (RemoteOutcome) -> Void) { completion.whenFinished(callback) }

    var isRunning: Bool {
        !completion.isFinished && !stopFlag.isSet
    }

    /// Requests cleanup and waits up to the join deadline. Callers can join
    /// again after a timeout to collect the verified result.
    func stop() -> RemoteOutcome {
        stopFlag.set()
        inbox.close()
        return join()
    }

    @discardableResult
    func join(timeout: TimeInterval = 15) -> RemoteOutcome {
        completion.join(timeout: timeout, onWorker: Thread.current === thread)
    }

    private func enqueue(_ command: RemoteCommand) -> Bool {
        guard !stopFlag.isSet else { return false }
        return inbox.push(command)
    }

    deinit {
        // The thread owns its session and completion. Never join again on AppKit.
        stopFlag.set()
        inbox.close()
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

    private let isBluetooth: Bool
    private let open: () throws -> RemoteDeviceSession
    private let secureInput: () -> Bool
    private let preset: PointerSpeedPreset
    private let stop: RemoteFlag
    private let inbox: RemoteInbox
    private let notify: (RemoteEvent) -> Void

    private let remember: (Unrestored) throws -> Void
    private var session: RemoteDeviceSession?
    private var transport: Transport?
    private let index: UInt8 = 1
    private var feature: UInt8 = 0
    private var presenter: UInt8?
    private var batteryFeature: UInt8?
    private var speedFeature: UInt8?
    private var speedLease: TemporaryPointerSpeed?
    private var gestureLeases: [TemporaryTopButton] = []
    private var pageKeyLeases: [TemporaryTopButton] = []
    /// Crash-recovery record: leftovers this session could not resolve plus
    /// every control it now diverts.
    private var observed: Unrestored
    private var buttons: ButtonReader?
    private var keysDown = false

    init(
        isBluetooth: Bool,
        open: @escaping () throws -> RemoteDeviceSession,
        secureInput: @escaping () -> Bool,
        preset: PointerSpeedPreset,
        observed: Unrestored,
        stop: RemoteFlag,
        inbox: RemoteInbox,
        remember: @escaping (Unrestored) throws -> Void,
        notify: @escaping (RemoteEvent) -> Void
    ) {
        self.isBluetooth = isBluetooth
        self.open = open
        self.secureInput = secureInput
        self.remember = remember
        self.preset = preset
        self.stop = stop
        self.inbox = inbox
        self.notify = notify
        self.observed = observed
    }

    func execute() -> RemoteOutcome {
        var failure: String?
        do {
            guard !stop.isSet else { return finish(failure: nil) }
            let session = try open()
            self.session = session
            inbox.setOnWake { [weak self] in self?.session?.wakeRead() }
            try configure(session)
            try runLoop(session)
        } catch let error {
            failure = errorMessage(error)
        }
        return finish(failure: failure)
    }

    // MARK: Setup

    private func configure(_ session: RemoteDeviceSession) throws {
        let transport: Transport = { [weak self] request in
            try transactObserving(session, request: request, raw: { self?.handleKeyboard($0) }) {
                self?.buttons?.handle($0)
            }
        }
        self.transport = transport

        guard let feature = try resolveFeature(
            session,
            index: index,
            code: Self.reprogControlsV4
        ) else {
            throw MessageError("Spotlight 未提供顶键控制功能。")
        }
        self.feature = feature
        buttons = ButtonReader(address: address, feature: feature, notify: notify)
        func resolve(_ code: UInt16) throws -> UInt8? {
            let request = featureRequest(device: index, code: code)
            return try featureIndex(reply: transport(request), request: request)
        }
        // Vibration, battery and speed are optional; a failed lookup only hides them.
        presenter = try? resolve(Self.presenterControl)
        batteryFeature = try? resolve(Self.batteryStatus)
        speedFeature = try? resolve(POINTER_SPEED_FEATURE)

        if stop.isSet {
            return
        }
        // The top hold is required. Gesture controls are optional: one already
        // owned by another client is left untouched and reported instead.
        gestureLeases.append(try acquire(TOP_HOLD, transport: transport))

        var unavailable: [String] = []
        let gestures: [(UInt16, String)] = [
            (SWITCH_HIGHLIGHT, "双击切换"),
            (NEXT_HOLD, "长按下一页"),
            (BACK_HOLD, "长按上一页"),
        ]
        for (cid, name) in gestures {
            if stop.isSet { break }
            do {
                gestureLeases.append(try acquire(cid, transport: transport))
            } catch let error {
                logStandardError("REMOTE gesture \(hex4(cid)) unavailable: \(errorMessage(error))")
                unavailable.append(name)
            }
        }

        // Leftover diversions of the short page keys must be restored now, not
        // when a countdown is next set up: otherwise the keys keep ignoring
        // presses after a restart.
        for cid in SHORT_PAGE_KEYS where leftover(cid) != nil && !stop.isSet {
            do {
                let lease = try acquire(cid, transport: transport)
                _ = restoreLeases([lease])
            } catch {
                logStandardError("REMOTE leftover \(hex4(cid)) recovery failed: \(errorMessage(error))")
            }
        }
        guard !stop.isSet else { return }

        logStandardError(
            "REMOTE READY transport=\(isBluetooth ? "Bluetooth" : "USB") "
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
                transport: isBluetooth ? "蓝牙" : "USB",
                warning: warning,
                unrestored: observed
            )
        )

        if !stop.isSet { startPointerSpeed(preset, transport: transport) }
    }

    /// Reads the hardware baseline, writes the configured preset and reports the
    /// readback. A missing or failing POINTER_SPEED never blocks the buttons.
    private func startPointerSpeed(_ preset: PointerSpeedPreset, transport: @escaping Transport) {
        guard let speedFeature else {
            notify(.pointerSpeedUnavailable("设备未提供指针速度调节（0x2205）"))
            return
        }
        do {
            let lease = try TemporaryPointerSpeed.readOriginal(transact: transport, device: index, feature: speedFeature)
            speedLease = lease
            let target = preset.targetRaw(baseline: lease.originalRaw)
            try lease.update(transact: transport, targetRaw: target)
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

    /// Connected-idle poll interval. Button reports still arrive immediately
    /// through the input callback; commands, stop and Secure Input wake the
    /// read through `wakeRead()`, so only the periodic re-check slows down.
    private static let idleReadMilliseconds = 750

    private func runLoop(_ session: RemoteDeviceSession) throws {
        var paused = false
        // Read at once, then every five minutes; the device reports coarse steps.
        var batteryDue = Date()

        while !stop.isSet {
            for command in inbox.drain() {
                if stop.isSet { break }
                switch command {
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
                readBattery(feature: batteryFeature)
            }

            // Secure Input (a focused password field) blocks HID reads. Pause
            // with the leases kept; restoring now would fail and strand them.
            if secureInput() {
                if !paused {
                    paused = true
                    notify(.topHeld(false))
                    buttons?.clearHeld()
                    notify(
                        .message(
                            "安全输入已开启（例如密码框获得焦点），Spotlight 暂停；离开密码框后自动恢复。"
                        )
                    )
                }
                _ = try session.readReport(100)
                continue
            }
            if paused {
                paused = false
                notify(.message("安全输入已关闭，Spotlight 已恢复。"))
            }

            guard let bytes = try session.readReport(Self.idleReadMilliseconds) else { continue }
            handleKeyboard(bytes)
            if let report = try? Report.parse(bytes) {
                buttons?.handle(report)
            }
        }
    }

    private func handleKeyboard(_ bytes: [UInt8]) {
        guard buttons != nil, bytes.first == 0x01, bytes.count >= 3 else { return }
        let down = bytes[2...].contains { $0 != 0 }
        if down && !keysDown { notify(.pageTurn) }
        keysDown = down
    }

    private func readBattery(feature: UInt8) {
        guard let transport else { return }
        do {
            let request = try Report.request(
                device: index,
                feature: feature,
                function: 0,
                softwareId: SOFTWARE_ID
            )
            let reply = try transport(request)
            let payload = reply.payload
            guard payload.count >= 3 else { return }
            notify(.battery(level: min(payload[0], 100), status: payload[2]))
        } catch let error {
            logStandardError("REMOTE battery read failed: \(errorMessage(error))")
        }
    }

    private func vibrate(_ reminder: String) {
        guard let presenter, let transport else {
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
            _ = try transport(request)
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
            startPointerSpeed(effective, transport: transport)
            return
        }
        do {
            try lease.update(transact: transport, preset: effective)
            notify(.pointerSpeed(actualRaw: lease.actualRaw, originalRaw: lease.originalRaw))
        } catch let error {
            logStandardError("REMOTE pointer speed update failed: \(errorMessage(error))")
            notify(.message("指针速度调整失败：\(errorMessage(error))"))
            if lease.readbackConfirmed {
                notify(.pointerSpeed(actualRaw: lease.actualRaw, originalRaw: lease.originalRaw))
            } else {
                notify(.pointerSpeedUnavailable("未能确认当前速度，请重试"))
            }
        }
    }

    // MARK: Page-key takeover

    private func takePageKeys(_ divert: Bool) {
        if divert {
            guard pageKeyLeases.isEmpty, let transport else { return }
            do {
                for cid in SHORT_PAGE_KEYS {
                    pageKeyLeases.append(try acquire(cid, transport: transport))
                }
                notify(.pageKeys(.diverted, pageKeyRecord))
            } catch {
                _ = restoreLeases(pageKeyLeases.reversed())
                pageKeyLeases.removeAll()
                logStandardError("REMOTE page keys unavailable: \(errorMessage(error))")
                notify(.pageKeys(.refused, pageKeyRecord))
            }
        } else {
            let errors = restoreLeases(pageKeyLeases.reversed())
            pageKeyLeases.removeAll()
            notify(.pageKeys(errors.isEmpty && pageKeyRecord.isEmpty ? .released : .refused, pageKeyRecord))
        }
    }

    private var pageKeyRecord: Unrestored {
        observed.filter { SHORT_PAGE_KEYS.contains($0.cid) }
    }

    /// The core lease can throw after a write with failed rollback. Capture the
    /// original before that write, so even an unsuccessful acquisition is recoverable.
    private func acquire(_ cid: UInt16, transport: @escaping Transport) throws -> TemporaryTopButton {
        try TemporaryTopButton.startOrAdopt(
            transport: transport, index: index, feature: feature, cid: cid, unrestored: leftover(cid),
            beforeWrite: { original in
                guard !self.stop.isSet else { throw MessageError("Spotlight 正在停止") }
                try self.record(cid, original)
            },
            afterRollback: { self.forget(cid) }
        )
    }

    private func record(_ cid: UInt16, _ original: Reporting) throws {
        let entry = UnrestoredEntry(cid: cid, reporting: original)
        var next = observed
        mergeRecord(record: &next, cids: [cid], entries: [entry])
        guard next != observed else { return }
        try remember(next)
        observed = next
    }

    private func forget(_ cid: UInt16) {
        observed.removeAll { $0.cid == cid }
        do { try remember(observed) }
        catch { logStandardError("REMOTE recovery record cleanup: \(errorMessage(error))") }
    }

    // MARK: Cleanup

    private func finish(failure: String?) -> RemoteOutcome {
        notify(.topHeld(false))
        buttons = nil
        var restoreErrors = restoreLeases(pageKeyLeases.reversed())
        pageKeyLeases.removeAll()
        notify(.pageKeys(pageKeyRecord.isEmpty ? .released : .refused, pageKeyRecord))
        restoreErrors += restoreLeases(gestureLeases.reversed())
        gestureLeases.removeAll()

        if let lease = speedLease, let transport {
            do {
                try lease.finish(transact: transport)
                notify(.pointerSpeed(actualRaw: lease.actualRaw, originalRaw: lease.originalRaw))
            } catch {
                restoreErrors.append("指针速度: \(errorMessage(error))")
            }
        }
        speedLease = nil
        if !observed.isEmpty {
            restoreErrors.append("仍有 \(observed.count) 项按键恢复记录待核实")
        }
        var problems = [failure].compactMap { $0 }
        if !restoreErrors.isEmpty { problems.append("RESTORE FAILED: " + restoreErrors.joined(separator: "; ")) }
        session?.close()
        session = nil
        transport = nil
        return RemoteOutcome(error: problems.isEmpty ? nil : problems.joined(separator: "; "), unrestored: observed)
    }

    private func restoreLeases(_ leases: some Sequence<TemporaryTopButton>) -> [String] {
        var errors: [String] = []
        for lease in leases {
            do {
                try lease.finish()
                forget(lease.control)
            } catch {
                errors.append("\(hex4(lease.control)): \(errorMessage(error))")
            }
        }
        return errors
    }

    // MARK: Helpers

    private var address: UInt8 {
        notificationAddress(bluetooth: isBluetooth, receiverSlot: index)
    }

    /// Original state recorded by an earlier session whose restore failed.
    private func leftover(_ cid: UInt16) -> Reporting? {
        observed.first { $0.cid == cid }?.reporting
    }
}
