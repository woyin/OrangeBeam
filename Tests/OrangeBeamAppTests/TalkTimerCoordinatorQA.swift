import Foundation
@testable import OrangeBeamAppKit
import OrangeBeamCore

private final class QATalkTimerEnvironment: TalkTimerEnvironment {
    var talkTimerNow: Double = 0
    var talkTimerRemoteConnected = true
    var talkTimerReminderMode: ScreenReminder = .always
    var panelTimers: [UInt32?]?
    var panelError: Error?
    var saved: [[UInt32?]] = []
    var messages: [String] = []
    var showControlsCount = 0
    var vibrations: [String] = []
    var vibrated = true
    var toasts: [String] = []
    var refreshCount = 0
    var displays: [UInt64?] = []

    func panelTalkTimers() throws -> [UInt32?]? {
        if let panelError { throw panelError }
        return panelTimers
    }

    func saveTalkTimers(_ timers: [UInt32?]) { saved.append(timers) }
    func setTalkTimerMessage(_ text: String) { messages.append(text) }
    func showTalkTimerControls() { showControlsCount += 1 }
    func vibrateTalkTimer(_ reminder: String) -> Bool {
        vibrations.append(reminder)
        return vibrated
    }
    func showTalkTimerToast(_ text: String) { toasts.append(text) }
    func refreshTalkTimerPanel() { refreshCount += 1 }
    func updateTalkTimerDisplay(seconds: UInt64?) { displays.append(seconds) }
}

/// Characterizes presentation timer start/stop, panel authority, deadlines and
/// reminder policy without a panel, menu bar or remote.
func qaTalkTimerCoordinator() throws {
    func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw MessageError("TalkTimerCoordinator QA: " + message) }
    }

    let environment = QATalkTimerEnvironment()
    let coordinator = TalkTimerCoordinator()
    coordinator.environment = environment
    coordinator.load(timers: [1, nil, 3])

    environment.talkTimerNow = 10
    coordinator.toggle()
    try require(environment.saved.last == [1, nil, 3], "loaded timers were not saved on start")
    try require(environment.messages.last == "计时开始：1 分钟、3 分钟 时振动提醒。", "start message mismatch")
    try require(environment.refreshCount == 1 && environment.displays.last == 0,
                "start did not refresh panel and menu display")

    environment.talkTimerNow = 70
    coordinator.update()
    try require(environment.vibrations.count == 1 && environment.toasts.count == 1,
                "first due reminder did not vibrate and toast")
    try require(environment.messages.last == "第 1 个定时到：1 分钟，已振动。", "due message mismatch")
    try require(environment.displays.last == 60, "elapsed display mismatch")

    coordinator.toggle()
    try require(environment.messages.last == "计时已停止。" && environment.displays.last == .some(nil),
                "stop did not clear the timer display")
    try require(coordinator.elapsed(70) == nil, "stopped timer still reports elapsed time")

    environment.panelTimers = nil
    environment.panelTimers = [nil, nil, nil]
    environment.talkTimerNow = 100
    let refreshesBeforeEmpty = environment.refreshCount
    coordinator.toggle()
    try require(environment.saved.last == [nil, nil, nil], "panel timers were not authoritative")
    try require(environment.messages.last == "请至少设定一个定时（分钟）。" && environment.showControlsCount == 1,
                "empty timers did not guide the user to the panel")
    try require(environment.refreshCount == refreshesBeforeEmpty, "empty timers still refreshed the panel")

    environment.panelError = MessageError("bad timer field")
    coordinator.toggle()
    try require(environment.messages.last == "bad timer field", "parse error was not shown")
    try require(environment.saved.count == 2, "parse error saved timers")

    environment.panelError = nil
    environment.panelTimers = [2, nil, nil]
    environment.talkTimerRemoteConnected = false
    environment.talkTimerNow = 200
    coordinator.toggle()
    try require(environment.saved.last == [2, nil, nil], "new panel timers were not saved")
    try require(environment.messages.contains("计时开始：2 分钟 时振动提醒。") &&
                environment.messages.last == "计时开始，但 Spotlight 未连接：到点只能在屏幕上提示。",
                "disconnected start warning mismatch")

    environment.talkTimerReminderMode = .onVibrationFailure
    environment.vibrated = false
    environment.talkTimerNow = 320
    coordinator.update()
    try require(environment.vibrations.count == 2 && environment.toasts.count == 2,
                "failed vibration did not trigger the configured toast")
    try require(environment.messages.last == "第 1 个定时到：2 分钟（Spotlight 未连接，未振动）。",
                "failed vibration message mismatch")

    print("PASS talk timer coordinator: panel authority, start/stop, deadlines, reminders and display")
}
