import Foundation
import OrangeBeamCore

/// The part of RemoteWorker used by the app shell. Tests can supply a fake
/// session without touching IOKit or a real Spotlight.
protocol RemoteSession: AnyObject {
    func vibrate(reminder: String) -> Bool
    func setPageKeysDiverted(_ divert: Bool) -> Bool
    func setPointerSpeed(preset: PointerSpeedPreset, customPercent: Int) -> Bool
    func stop() -> RemoteOutcome
    func whenFinished(_ callback: @escaping (RemoteOutcome) -> Void)
}

extension RemoteWorker: RemoteSession {}

typealias RemoteSessionFactory = (
    _ unrestored: Unrestored,
    _ pointerSpeed: PointerSpeedPreset,
    _ notify: @escaping (RemoteEvent) -> Void
) throws -> RemoteSession

struct RemoteSessionDependencies {
    let factory: RemoteSessionFactory
    let mainDispatch: (@escaping () -> Void) -> Void
    let cleanupDispatch: (@escaping () -> Void) -> Void
    let now: () -> Date

    init(
        factory: @escaping RemoteSessionFactory = { unrestored, pointerSpeed, notify in
            try RemoteWorker.start(unrestored: unrestored, pointerSpeed: pointerSpeed, notify: notify)
        },
        mainDispatch: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) },
        cleanupDispatch: @escaping (@escaping () -> Void) -> Void = {
            DispatchQueue.global(qos: .userInitiated).async(execute: $0)
        },
        now: @escaping () -> Date = Date.init
    ) {
        self.factory = factory
        self.mainDispatch = mainDispatch
        self.cleanupDispatch = cleanupDispatch
        self.now = now
    }
}

/// AppKit-side effects and semantic events needed by the remote coordinator.
protocol RemoteSessionEnvironment: AnyObject {
    var remoteIsClosing: Bool { get }
    var remoteIsDemo: Bool { get }
    var remotePointerSpeedPreset: PointerSpeedPreset { get }
    func remoteSetMessage(_ text: String)
    func remoteRefreshMenu()
    func remoteRefreshPanel()
    func remoteAdvanceFrame()
    func remoteConnected(transport: String, warning: String?)
    func remotePageKeysChanged(_ outcome: RemotePageKeysOutcome)
    func remoteGesture(_ gesture: RemoteGesture)
    func remotePageTurn()
    func remoteVibrationFailed(_ reminder: String)
    func remoteTopHeld(_ down: Bool)
    func remoteDidBeginDisconnect()
    func remoteReplyToTermination()
}

/// Owns the live HID session, reconnect policy, crash-recovery record and
/// battery/speed state. Device I/O stays inside RemoteWorker; UI details stay
/// behind `RemoteSessionEnvironment`.
final class RemoteSessionCoordinator {
    weak var environment: RemoteSessionEnvironment?
    private let dependencies: RemoteSessionDependencies
    private var session: RemoteSession?
    private var epoch: UInt64 = 0
    private var retryAt: Date = .distantPast
    private var unrestored: Unrestored

    /// Wall-clock deadline of the next automatic reconnect attempt, or nil
    /// while connected, stopping, disabled, manually disconnected, in demo
    /// mode or while cleanup is still pending. The app scheduler can wait for
    /// exactly this deadline instead of probing at a fixed 0.25 s interval.
    private(set) var nextReconnectAt: Date?

    /// Called on the main thread whenever `nextReconnectAt` changes. Optional:
    /// callers that keep polling `maybeReconnect()` need not set it.
    var reconnectDeadlineChanged: ((Date?) -> Void)?

    private(set) var status: RemoteStatus = .connecting
    private(set) var battery: (level: UInt8, status: UInt8)?
    private(set) var pointerSpeedAvailable: Bool?
    private(set) var pointerSpeedOriginal: UInt16?
    private(set) var pointerSpeedActual: UInt16?
    private(set) var pointerSpeedNote: String?
    private(set) var autoReconnect = true
    private(set) var isStopping = false
    private(set) var cleanupTimedOut = false
    /// Master switch from the System page. Off stops retrying and releases
    /// every HID control instead of merely hiding the UI.
    private(set) var isEnabled = true

    init(unrestored: Unrestored = [], dependencies: RemoteSessionDependencies = .init()) {
        self.unrestored = unrestored
        self.dependencies = dependencies
    }

    var hasSession: Bool { session != nil }

    var isConnected: Bool {
        if case .connected = status { return true }
        return false
    }

    var shouldDelayTermination: Bool {
        !cleanupTimedOut && (isStopping || session != nil)
    }

    func start() {
        guard isEnabled,
              let environment,
              session == nil,
              !environment.remoteIsClosing,
              !isStopping else { return }
        epoch &+= 1
        let currentEpoch = epoch
        do {
            let worker = try dependencies.factory(
                unrestored,
                environment.remotePointerSpeedPreset
            ) { [weak self] event in
                guard let self else { return }
                self.dependencies.mainDispatch { [weak self] in
                    guard let self, self.epoch == currentEpoch else { return }
                    self.handleRemote(event)
                }
            }
            session = worker
            retryAt = .distantPast
            refreshNextReconnect()
            setStatus(.connecting)
        } catch let error {
            scheduleReconnect(3.0)
            if case .reconnecting = status {} else {
                setStatus(.waiting)
            }
            if let workerError = error as? RemoteWorkerError, workerError == .deviceNotFound {
                return
            }
            environment.remoteSetMessage(errorMessage(error))
        }
    }

    /// Connect at launch and after a disconnect, sleep or failed start.
    /// Pairing itself is left to macOS; quitting the app releases the remote.
    func maybeReconnect() {
        guard isEnabled,
              let environment,
              autoReconnect,
              !environment.remoteIsClosing,
              !environment.remoteIsDemo,
              session == nil,
              dependencies.now() >= retryAt else { return }
        start()
    }

    /// Turns the Spotlight feature on or off at the service level.
    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        autoReconnect = enabled
        if enabled {
            retryAt = .distantPast
            if !isStopping { start() }
            refreshNextReconnect()
            environment?.remoteRefreshMenu()
            environment?.remoteRefreshPanel()
        } else {
            epoch &+= 1
            retryAt = .distantPast
            if session != nil {
                stop()
            } else {
                environment?.remoteDidBeginDisconnect()
                setStatus(.waiting)
            }
            refreshNextReconnect()
        }
    }

    func toggleConnection() {
        guard isEnabled, let environment, !environment.remoteIsClosing, !isStopping else { return }
        if session != nil {
            // A manual disconnect must stick: without this the retry timer
            // would reconnect on the next frame.
            autoReconnect = false
            stop()
        } else {
            autoReconnect = true
            start()
            refreshNextReconnect()
        }
    }

    func stop() {
        guard let worker = session, !isStopping, let environment else { return }
        isStopping = true
        epoch &+= 1
        session = nil
        refreshNextReconnect()
        environment.remoteDidBeginDisconnect()
        setStatus(.waiting)
        if isEnabled {
            environment.remoteSetMessage("正在断开 Spotlight 并恢复设备设置…")
        }
        dependencies.cleanupDispatch { [weak self] in
            let outcome = worker.stop()
            guard let self else { return }
            self.dependencies.mainDispatch { [weak self] in
                guard let self, let environment = self.environment else { return }
                if outcome.timedOut {
                    self.cleanupTimedOut = true
                    self.refreshNextReconnect()
                    environment.remoteSetMessage("Spotlight 清理超时，暂缓重连。按键恢复记录已保留。")
                    if environment.remoteIsClosing {
                        environment.remoteReplyToTermination()
                    }
                    worker.whenFinished { [weak self] final in
                        self?.finishDisconnect(final)
                    }
                } else {
                    self.finishDisconnect(outcome)
                }
            }
        }
    }

    func setPointerSpeed(preset: PointerSpeedPreset, customPercent: Int) -> Bool {
        session?.setPointerSpeed(preset: preset, customPercent: customPercent) ?? false
    }

    func vibrate(reminder: String) -> Bool {
        session?.vibrate(reminder: reminder) ?? false
    }

    func setPageKeysDiverted(_ divert: Bool) -> Bool {
        session?.setPageKeysDiverted(divert) ?? false
    }

    private func scheduleReconnect(_ delay: Double) {
        retryAt = dependencies.now().addingTimeInterval(delay)
        refreshNextReconnect()
    }

    /// Recomputes the public reconnect deadline and notifies only on change.
    /// Reconnect timing itself is unchanged: `maybeReconnect` still gates on
    /// `retryAt`.
    private func refreshNextReconnect() {
        let deadline: Date?
        if isEnabled, autoReconnect, session == nil, !isStopping, !cleanupTimedOut,
           environment?.remoteIsClosing != true, environment?.remoteIsDemo != true,
           retryAt > .distantPast {
            deadline = retryAt
        } else {
            deadline = nil
        }
        guard nextReconnectAt != deadline else { return }
        nextReconnectAt = deadline
        reconnectDeadlineChanged?(deadline)
    }

    private func finishDisconnect(_ outcome: RemoteOutcome) {
        guard let environment else { return }
        isStopping = false
        unrestored = outcome.unrestored
        cleanupTimedOut = false
        if let error = outcome.error {
            logStandardError("REMOTE STOP ERROR: \(error)")
            environment.remoteSetMessage("Spotlight 断开，设备恢复情况请核对。\(error)")
        } else if !unrestored.isEmpty {
            environment.remoteSetMessage("部分按键尚未恢复，已保留恢复记录。")
        } else if !autoReconnect && isEnabled {
            environment.remoteSetMessage("Spotlight 已断开，设备清理完成。")
        }
        if environment.remoteIsClosing {
            environment.remoteReplyToTermination()
            return
        }
        if autoReconnect { scheduleReconnect(2.0) } else { refreshNextReconnect() }
        setStatus(autoReconnect ? .reconnecting : .waiting)
    }

    private func setStatus(_ newStatus: RemoteStatus) {
        status = newStatus
        if case .connected = newStatus {} else {
            battery = nil
            pointerSpeedAvailable = nil
            pointerSpeedOriginal = nil
            pointerSpeedActual = nil
            pointerSpeedNote = nil
        }
        environment?.remoteRefreshMenu()
        environment?.remoteRefreshPanel()
    }

    private func handleRemote(_ event: RemoteEvent) {
        guard let environment, !environment.remoteIsClosing else { return }
        switch event {
        case let .connected(transport, warning, record):
            // The worker sends the complete record, including leftovers it
            // could not resolve. Keep it in memory too: the page-key takeover
            // appends to this list.
            unrestored = record
            pointerSpeedAvailable = nil
            pointerSpeedOriginal = nil
            pointerSpeedActual = nil
            pointerSpeedNote = nil
            setStatus(.connected(transport))
            environment.remoteConnected(transport: transport, warning: warning)

        case let .pageKeys(outcome, pageRecord):
            // Replace only the short page-key entries, so a forced quit during
            // setup is recoverable and no other control's original is dropped.
            mergeRecord(record: &unrestored, cids: SHORT_PAGE_KEYS, entries: pageRecord)
            environment.remotePageKeysChanged(outcome)

        case let .gesture(gesture):
            environment.remoteGesture(gesture)

        case let .message(text):
            environment.remoteSetMessage(text)

        case let .battery(level, batteryStatus):
            battery = (level, batteryStatus)
            environment.remoteRefreshPanel()
            environment.remoteRefreshMenu()

        case .pageTurn:
            environment.remotePageTurn()

        case let .vibrationFailed(reminder):
            environment.remoteVibrationFailed(reminder)

        case let .topHeld(down):
            environment.remoteTopHeld(down)

        case let .pointerSpeed(actual, original):
            pointerSpeedAvailable = true
            pointerSpeedNote = nil
            pointerSpeedActual = actual
            pointerSpeedOriginal = original
            environment.remoteRefreshPanel()

        case let .pointerSpeedUnavailable(note):
            pointerSpeedAvailable = false
            pointerSpeedNote = note
            pointerSpeedActual = nil
            pointerSpeedOriginal = nil
            environment.remoteRefreshPanel()

        case .disconnected:
            stop()
            environment.remoteAdvanceFrame()
        }
    }
}
