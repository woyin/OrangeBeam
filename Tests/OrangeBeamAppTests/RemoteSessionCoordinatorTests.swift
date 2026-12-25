import Foundation
@testable import OrangeBeamAppKit
import OrangeBeamCore

private final class FakeRemoteSession: RemoteSession {
    let notify: (RemoteEvent) -> Void
    var vibrateResult = true
    var pageKeysResult = true
    var speedResult = true
    var stopOutcome = RemoteOutcome(error: nil, unrestored: [])
    private(set) var stopCount = 0
    private(set) var lastReminder: String?
    private(set) var lastDivert: Bool?
    private(set) var lastSpeed: (PointerSpeedPreset, Int)?
    private var finishedCallback: ((RemoteOutcome) -> Void)?

    init(notify: @escaping (RemoteEvent) -> Void) {
        self.notify = notify
    }

    func vibrate(reminder: String) -> Bool {
        lastReminder = reminder
        return vibrateResult
    }

    func setPageKeysDiverted(_ divert: Bool) -> Bool {
        lastDivert = divert
        return pageKeysResult
    }

    func setPointerSpeed(preset: PointerSpeedPreset, customPercent: Int) -> Bool {
        lastSpeed = (preset, customPercent)
        return speedResult
    }

    func stop() -> RemoteOutcome {
        stopCount += 1
        return stopOutcome
    }

    func whenFinished(_ callback: @escaping (RemoteOutcome) -> Void) {
        finishedCallback = callback
    }

    func emit(_ event: RemoteEvent) { notify(event) }
    func finish(_ outcome: RemoteOutcome) { finishedCallback?(outcome) }
}

private final class FakeRemoteFactory {
    var error: Error?
    private(set) var sessions: [FakeRemoteSession] = []
    private(set) var lastUnrestored: Unrestored?
    private(set) var lastPreset: PointerSpeedPreset?

    func make(
        unrestored: Unrestored,
        pointerSpeed: PointerSpeedPreset,
        notify: @escaping (RemoteEvent) -> Void
    ) throws -> RemoteSession {
        if let error { throw error }
        lastUnrestored = unrestored
        lastPreset = pointerSpeed
        let session = FakeRemoteSession(notify: notify)
        sessions.append(session)
        return session
    }
}

private final class FakeRemoteEnvironment: RemoteSessionEnvironment {
    var remoteIsClosing = false
    var remoteIsDemo = false
    var remotePointerSpeedPreset: PointerSpeedPreset = .half50
    var messages: [String] = []
    var refreshMenuCount = 0
    var refreshPanelCount = 0
    var advanceFrameCount = 0
    var connected: [(transport: String, warning: String?)] = []
    var pageKeyOutcomes: [RemotePageKeysOutcome] = []
    var gestures: [RemoteGesture] = []
    var pageTurnCount = 0
    var vibrationFailures: [String] = []
    var topHeld: [Bool] = []
    var beginDisconnectCount = 0
    var terminationReplies = 0

    func remoteSetMessage(_ text: String) { messages.append(text) }
    func remoteRefreshMenu() { refreshMenuCount += 1 }
    func remoteRefreshPanel() { refreshPanelCount += 1 }
    func remoteAdvanceFrame() { advanceFrameCount += 1 }
    func remoteConnected(transport: String, warning: String?) {
        connected.append((transport, warning))
    }
    func remotePageKeysChanged(_ outcome: RemotePageKeysOutcome) { pageKeyOutcomes.append(outcome) }
    func remoteGesture(_ gesture: RemoteGesture) { gestures.append(gesture) }
    func remotePageTurn() { pageTurnCount += 1 }
    func remoteVibrationFailed(_ reminder: String) { vibrationFailures.append(reminder) }
    func remoteTopHeld(_ down: Bool) { topHeld.append(down) }
    func remoteDidBeginDisconnect() { beginDisconnectCount += 1 }
    func remoteReplyToTermination() { terminationReplies += 1 }
}

private final class FakeRemoteClock {
    var now = Date(timeIntervalSince1970: 100)
}

private func makeRemoteCoordinator(
    unrestored: Unrestored = []
) -> (RemoteSessionCoordinator, FakeRemoteFactory, FakeRemoteEnvironment, FakeRemoteClock) {
    let factory = FakeRemoteFactory()
    let environment = FakeRemoteEnvironment()
    let clock = FakeRemoteClock()
    let dependencies = RemoteSessionDependencies(
        factory: { try factory.make(unrestored: $0, pointerSpeed: $1, notify: $2) },
        mainDispatch: { $0() },
        cleanupDispatch: { $0() },
        now: { clock.now }
    )
    let coordinator = RemoteSessionCoordinator(unrestored: unrestored, dependencies: dependencies)
    coordinator.environment = environment
    return (coordinator, factory, environment, clock)
}

func runRemoteSessionCoordinatorTests() {
    runTest("remote session start forwards state and semantic events") {
        let entry = UnrestoredEntry(cid: TOP_HOLD, reporting: Reporting(flags: 0, mappedTo: TOP_HOLD))
        let (coordinator, factory, environment, _) = makeRemoteCoordinator(unrestored: [entry])
        environment.remotePointerSpeedPreset = .custom(60)
        coordinator.start()
        checkEqual(factory.sessions.count, 1)
        checkEqual(factory.lastPreset, .custom(60))
        checkEqual(factory.lastUnrestored, [entry])
        checkEqual(coordinator.status, .connecting)
        let session = factory.sessions[0]

        session.emit(.connected(transport: "蓝牙", warning: "提示", unrestored: [entry]))
        checkEqual(coordinator.status, .connected("蓝牙"))
        checkEqual(environment.connected.last?.transport, "蓝牙")
        checkEqual(environment.connected.last?.warning, "提示")
        check(coordinator.hasSession)

        session.emit(.battery(level: 80, status: 2))
        checkEqual(coordinator.battery?.level, 80)
        checkEqual(coordinator.battery?.status, 2)

        session.emit(.pointerSpeed(actualRaw: 0x0a00, originalRaw: 0x1400))
        checkEqual(coordinator.pointerSpeedAvailable, true)
        checkEqual(coordinator.pointerSpeedActual, 0x0a00)
        checkEqual(coordinator.pointerSpeedOriginal, 0x1400)

        session.emit(.gesture(.doubleClick))
        session.emit(.pageKeys(.diverted, []))
        session.emit(.topHeld(true))
        session.emit(.message("hello"))
        checkEqual(environment.gestures, [.doubleClick])
        checkEqual(environment.pageKeyOutcomes, [.diverted])
        checkEqual(environment.topHeld, [true])
        checkEqual(environment.messages.last, "hello")

        session.emit(.disconnected)
        checkEqual(session.stopCount, 1)
        checkEqual(environment.advanceFrameCount, 1)
        checkEqual(coordinator.status, .reconnecting)
        checkEqual(environment.beginDisconnectCount, 1)
    }

    runTest("manual disconnect suppresses automatic reconnect") {
        let (coordinator, factory, environment, clock) = makeRemoteCoordinator()
        coordinator.start()
        let session = factory.sessions[0]
        coordinator.toggleConnection()
        check(!coordinator.autoReconnect)
        check(!coordinator.hasSession)
        check(!coordinator.isStopping)
        checkEqual(session.stopCount, 1)
        checkEqual(coordinator.status, .waiting)
        check(environment.messages.contains("Spotlight 已断开，设备清理完成。"))
        clock.now = clock.now.addingTimeInterval(100)
        coordinator.maybeReconnect()
        checkEqual(factory.sessions.count, 1)
    }

    runTest("automatic reconnect waits for the retry deadline") {
        let (coordinator, factory, environment, clock) = makeRemoteCoordinator()
        _ = environment
        coordinator.start()
        let first = factory.sessions[0]
        first.emit(.disconnected)
        checkEqual(coordinator.status, .reconnecting)
        clock.now = clock.now.addingTimeInterval(1.9)
        coordinator.maybeReconnect()
        checkEqual(factory.sessions.count, 1)
        clock.now = clock.now.addingTimeInterval(0.1)
        coordinator.maybeReconnect()
        checkEqual(factory.sessions.count, 2)
        checkEqual(coordinator.status, .connecting)
    }

    runTest("failed start reports the error and retries after three seconds") {
        let (coordinator, factory, environment, clock) = makeRemoteCoordinator()
        factory.error = MessageError("no device")
        coordinator.start()
        checkEqual(coordinator.status, .waiting)
        checkEqual(environment.messages.last, "no device")
        clock.now = clock.now.addingTimeInterval(2.9)
        coordinator.maybeReconnect()
        checkEqual(factory.sessions.count, 0)
        factory.error = nil
        clock.now = clock.now.addingTimeInterval(0.1)
        coordinator.maybeReconnect()
        checkEqual(factory.sessions.count, 1)
    }

    runTest("spotlight master switch stops retry and reconnects on enable") {
        let (coordinator, factory, environment, clock) = makeRemoteCoordinator()
        coordinator.start()
        let session = factory.sessions[0]
        coordinator.setEnabled(false)
        check(!coordinator.isEnabled)
        check(!coordinator.autoReconnect)
        checkEqual(session.stopCount, 1)
        checkEqual(coordinator.status, .waiting)
        check(environment.messages.isEmpty)
        clock.now = clock.now.addingTimeInterval(100)
        coordinator.maybeReconnect()
        checkEqual(factory.sessions.count, 1)
        coordinator.setEnabled(true)
        check(coordinator.isEnabled)
        check(coordinator.autoReconnect)
        checkEqual(factory.sessions.count, 2)
        checkEqual(coordinator.status, .connecting)
    }

    runTest("missing Spotlight retries silently without a message") {
        let (coordinator, factory, environment, clock) = makeRemoteCoordinator()
        factory.error = RemoteWorkerError.deviceNotFound
        coordinator.start()
        checkEqual(coordinator.status, .waiting)
        check(environment.messages.isEmpty)
        clock.now = clock.now.addingTimeInterval(2.9)
        coordinator.maybeReconnect()
        checkEqual(factory.sessions.count, 0)
        factory.error = nil
        clock.now = clock.now.addingTimeInterval(0.1)
        coordinator.maybeReconnect()
        checkEqual(factory.sessions.count, 1)
    }

    runTest("cleanup timeout defers reconnect until the worker finishes") {
        let entry = UnrestoredEntry(cid: TOP_HOLD, reporting: Reporting(flags: 0, mappedTo: TOP_HOLD))
        let (coordinator, factory, environment, clock) = makeRemoteCoordinator()
        coordinator.start()
        let session = factory.sessions[0]
        session.stopOutcome = RemoteOutcome(error: "still pending", unrestored: [entry], timedOut: true)
        coordinator.stop()
        check(coordinator.cleanupTimedOut)
        check(!coordinator.shouldDelayTermination)
        checkEqual(environment.messages.last, "Spotlight 清理超时，暂缓重连。按键恢复记录已保留。")
        clock.now = clock.now.addingTimeInterval(100)
        coordinator.maybeReconnect()
        checkEqual(factory.sessions.count, 1)
        session.finish(RemoteOutcome(error: nil, unrestored: []))
        check(!coordinator.cleanupTimedOut)
        check(!coordinator.isStopping)
        checkEqual(coordinator.status, .reconnecting)
    }

    runTest("late events from an old session cannot overwrite the new one") {
        let (coordinator, factory, environment, clock) = makeRemoteCoordinator()
        _ = environment
        coordinator.start()
        let first = factory.sessions[0]
        first.emit(.disconnected)
        clock.now = clock.now.addingTimeInterval(2)
        coordinator.maybeReconnect()
        checkEqual(factory.sessions.count, 2)
        first.emit(.battery(level: 5, status: 0))
        check(coordinator.battery == nil)
    }

    runTest("session commands only reach a live worker") {
        let (coordinator, factory, environment, _) = makeRemoteCoordinator()
        _ = environment
        check(!coordinator.vibrate(reminder: "before"))
        check(!coordinator.setPageKeysDiverted(true))
        check(!coordinator.setPointerSpeed(preset: .half50, customPercent: 50))
        coordinator.start()
        let session = factory.sessions[0]
        session.vibrateResult = false
        check(!coordinator.vibrate(reminder: "during"))
        checkEqual(session.lastReminder, "during")
        check(coordinator.setPageKeysDiverted(true))
        checkEqual(session.lastDivert, true)
        check(coordinator.setPointerSpeed(preset: .custom(75), customPercent: 75))
        checkEqual(session.lastSpeed?.0, .custom(75))
        checkEqual(session.lastSpeed?.1, 75)
    }
}
