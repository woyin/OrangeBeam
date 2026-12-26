import AppKit
@testable import OrangeBeamAppKit
import Foundation
import OrangeBeamCore

private final class QACountdownEnvironment: CountdownEnvironment {
    var now: Double = 0
    var savedCountdownMinutes: UInt32 = 5
    var savedCountdownSeconds: UInt32?
    var recorded: [UInt32] = []
    var messages: [String] = []
    var refreshes = 0
    var frames = 0
    var vibrations: [String] = []
    var pageKeyRequests: [Bool] = []
    var acceptsPageKeys = true
    var vibrates = true

    func recordCountdownDuration(seconds: UInt32) {
        recorded.append(seconds)
        if seconds % 60 == 0 {
            savedCountdownMinutes = seconds / 60
            savedCountdownSeconds = nil
        } else {
            savedCountdownSeconds = seconds
        }
    }

    func setCountdownMessage(_ text: String) { messages.append(text) }
    func refreshCountdownPanel() { refreshes += 1 }
    func advanceCountdownFrame() { frames += 1 }
    func vibrateCountdown(_ reminder: String) -> Bool {
        vibrations.append(reminder)
        return vibrates
    }

    func setPageKeysDiverted(_ divert: Bool) -> Bool {
        pageKeyRequests.append(divert)
        return acceptsPageKeys
    }
}

/// Characterizes the AppKit shell's classroom-clock coordination without a
/// physical remote or persistent preferences.
func qaCountdownCoordinator() throws {
    func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw MessageError("CountdownCoordinator QA: " + message) }
    }

    let environment = QACountdownEnvironment()
    let coordinator = CountdownCoordinator(overlay: CountdownOverlay(rememberFrame: false))
    defer { coordinator.retire() }
    coordinator.environment = environment

    coordinator.toggle()
    try require(coordinator.currentState == .setup(minutes: 5, startAt: 3),
                "long press did not enter minute setup")
    try require(environment.pageKeyRequests == [true] && coordinator.pageKeys == .requesting,
                "setup did not request page-key diversion")
    coordinator.pageKeysChanged(.diverted)
    try require(coordinator.pageKeys == .diverted && environment.frames == 2,
                "device takeover was not reflected in the coordinator")
    environment.now = 3
    coordinator.update(now: environment.now)
    try require(environment.recorded == [300], "automatic start did not persist the minute duration")
    try require(environment.pageKeyRequests == [true, false], "running countdown did not release page keys")

    environment.now = 303
    coordinator.update(now: environment.now)
    try require(environment.vibrations.count == 1, "time-up did not request one vibration")
    try require(environment.messages.last == "课堂倒计时：时间到（已振动）。", "missing time-up message")

    coordinator.start(seconds: 150)
    try require(environment.recorded.last == 150, "manual seconds were not recorded")
    environment.now += 20
    let framesBeforePause = environment.frames
    coordinator.overlay.onTogglePause?()
    guard case let .paused(seconds) = coordinator.currentState else {
        throw MessageError("CountdownCoordinator QA: pause did not reach paused state")
    }
    try require(abs(seconds - 130) < 0.001, "pause lost elapsed time")
    try require(environment.frames > framesBeforePause, "pause did not re-arm the shell scheduler")
    environment.now += 100
    coordinator.update(now: environment.now)
    try require(coordinator.currentState == .paused(seconds: 130), "paused clock kept running")
    let framesBeforeRestart = environment.frames
    coordinator.overlay.onRestart?()
    guard case let .running(deadline) = coordinator.currentState else {
        throw MessageError("CountdownCoordinator QA: restart did not resume running")
    }
    try require(abs(deadline - (environment.now + 150)) < 0.001, "restart did not reuse the started duration")
    try require(environment.frames > framesBeforeRestart, "restart did not re-arm the shell scheduler")

    let framesBeforeAdjust = environment.frames
    coordinator.overlay.onAdjustMinutes?(-1)
    guard case let .running(adjusted) = coordinator.currentState else {
        throw MessageError("CountdownCoordinator QA: minute adjustment lost running state")
    }
    try require(abs(adjusted - (environment.now + 90)) < 0.001, "minute adjustment did not change the deadline")
    try require(environment.frames > framesBeforeAdjust, "minute adjustment did not re-arm the shell scheduler")

    environment.pageKeyRequests = []
    coordinator.toggle()
    coordinator.pageKeysChanged(.diverted)
    let framesBeforeCancel = environment.frames
    coordinator.cancel()
    try require(coordinator.currentState == .idle && coordinator.pageKeys == .native,
                "cancel did not return to idle and release page keys")
    try require(environment.pageKeyRequests == [false], "cancel did not release the active diversion")
    try require(environment.frames > framesBeforeCancel, "cancel did not re-arm the shell scheduler")

    environment.pageKeyRequests = []
    environment.acceptsPageKeys = false
    coordinator.toggle()
    try require(coordinator.pageKeys == .refused, "refused takeover was not recorded")
    let framesBeforeReconnect = environment.frames
    coordinator.remoteConnected()
    try require(coordinator.pageKeys == .native, "reconnect did not allow a takeover retry")
    try require(environment.frames > framesBeforeReconnect, "reconnect did not re-arm the shell scheduler")
    environment.acceptsPageKeys = true
    coordinator.update(now: environment.now)
    try require(environment.pageKeyRequests.last == true && coordinator.pageKeys == .requesting,
                "next frame did not retry the takeover")
    coordinator.resetPageKeys()
    try require(coordinator.pageKeys == .native, "disconnect retained temporary page-key ownership")
    coordinator.cancel()

    print("PASS countdown coordinator: setup, page-key takeover, persistence, pause, restart and time-up")
}
