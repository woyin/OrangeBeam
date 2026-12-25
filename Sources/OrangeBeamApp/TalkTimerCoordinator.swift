import Foundation
import OrangeBeamCore

/// Side effects the presentation timer needs from the application shell.
protocol TalkTimerEnvironment: AnyObject {
    var talkTimerNow: Double { get }
    var talkTimerRemoteConnected: Bool { get }
    var talkTimerReminderMode: ScreenReminder { get }
    func panelTalkTimers() throws -> [UInt32?]?
    func saveTalkTimers(_ timers: [UInt32?])
    func setTalkTimerMessage(_ text: String)
    func showTalkTimerControls()
    func vibrateTalkTimer(_ reminder: String) -> Bool
    func showTalkTimerToast(_ text: String)
    func refreshTalkTimerPanel()
    func updateTalkTimerDisplay(seconds: UInt64?)
}

/// Owns presentation timer state and deadline processing. Panel parsing,
/// device vibration and menu rendering stay behind `TalkTimerEnvironment`.
final class TalkTimerCoordinator {
    weak var environment: TalkTimerEnvironment?
    private var timer = PresentationTimer()
    private var timers: [UInt32?] = []

    func load(timers: [UInt32?]) {
        self.timers = timers
    }

    func elapsed(_ now: Double) -> Double? {
        timer.elapsed(now)
    }

    func toggle() {
        guard let environment else { return }
        if timer.elapsed(environment.talkTimerNow) != nil {
            timer.stop()
            environment.setTalkTimerMessage("计时已停止。")
        } else {
            do {
                if let panelTimers = try environment.panelTalkTimers() {
                    timers = panelTimers
                }
                environment.saveTalkTimers(timers)
            } catch let error {
                environment.setTalkTimerMessage(errorMessage(error))
                return
            }
            if timers.allSatisfy({ $0 == nil }) {
                environment.setTalkTimerMessage("请至少设定一个定时（分钟）。")
                environment.showTalkTimerControls()
                return
            }
            timer.start(environment.talkTimerNow)
            let list = timers.compactMap { $0.map { "\($0) 分钟" } }
            environment.setTalkTimerMessage("计时开始：\(list.joined(separator: "、")) 时振动提醒。")
            if !environment.talkTimerRemoteConnected {
                environment.setTalkTimerMessage("计时开始，但 Spotlight 未连接：到点只能在屏幕上提示。")
            }
        }
        updateDisplay()
        environment.refreshTalkTimerPanel()
    }

    /// Runs once per application frame: fire due reminders, then refresh the
    /// whole-second menu/status display.
    func update() {
        checkDue()
        updateDisplay()
    }

    private func checkDue() {
        guard let environment else { return }
        let due = timer.due(environment.talkTimerNow, timers: timers)
        for slot in due {
            let minutes = timers[slot] ?? 0
            let reminder = "⏱ 第 \(slot + 1) 个定时：\(minutes) 分钟"
            let vibrated = environment.vibrateTalkTimer(reminder)
            logStandardError("TIMER \(slot + 1) (\(minutes) min) due vibrated=\(vibrated)")
            if environment.talkTimerReminderMode.shows(vibrated: vibrated) {
                environment.showTalkTimerToast(reminder)
            }
            environment.setTalkTimerMessage(
                "第 \(slot + 1) 个定时到：\(minutes) 分钟"
                    + (vibrated ? "，已振动。" : "（Spotlight 未连接，未振动）。")
            )
        }
    }

    private func updateDisplay() {
        guard let environment else { return }
        environment.updateTalkTimerDisplay(seconds: timer.elapsed(environment.talkTimerNow).map { UInt64($0) })
    }
}
