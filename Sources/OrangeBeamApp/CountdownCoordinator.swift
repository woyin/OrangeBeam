import AppKit
import Foundation
import OrangeBeamCore

/// How far the takeover of the short page keys has got; decides the setup hint.
enum PageKeysState {
    case native
    case requesting
    case diverted
    case refused
}

/// Side effects the classroom clock needs from the application shell.
protocol CountdownEnvironment: AnyObject {
    var now: Double { get }
    var savedCountdownMinutes: UInt32 { get }
    var savedCountdownSeconds: UInt32? { get }
    func recordCountdownDuration(seconds: UInt32)
    func setCountdownMessage(_ text: String)
    func refreshCountdownPanel()
    func advanceCountdownFrame()
    func vibrateCountdown(_ reminder: String) -> Bool
    func setPageKeysDiverted(_ divert: Bool) -> Bool
}

/// Owns the classroom clock state machine, its independent window and the
/// temporary short-page-key takeover. Device and panel details stay behind
/// `CountdownEnvironment`.
final class CountdownCoordinator {
    weak var environment: CountdownEnvironment?
    let overlay: CountdownOverlay
    private var state = Countdown()
    private var initialSeconds = DEFAULT_MINUTES * 60
    private(set) var pageKeys: PageKeysState = .native

    var currentState: Countdown { state }

    init(overlay: CountdownOverlay = CountdownOverlay()) {
        self.overlay = overlay
        overlay.onStart = { [weak self] in self?.start(seconds: $0) }
        overlay.onCancel = { [weak self] in self?.cancel() }
        overlay.onTogglePause = { [weak self] in self?.togglePause() }
        overlay.onAdjustMinutes = { [weak self] delta in self?.adjustRemaining(minutes: delta) }
        overlay.onRestart = { [weak self] in self?.restart() }
    }

    func openOverlay() {
        guard let environment else { return }
        overlay.open(minutes: environment.savedCountdownMinutes, seconds: environment.savedCountdownSeconds)
    }

    func retire() {
        overlay.retire()
    }

    /// Long press configured as the classroom countdown and the menu item share
    /// this entry: idle starts setup, anything else returns to idle.
    func toggle() {
        guard let environment else { return }
        let before = state.wantsPageKeys()
        state.toggle(environment.now, lastMinutes: environment.savedCountdownMinutes)
        let after = state.wantsPageKeys()
        if !before && after && pageKeys == .refused {
            // A new setup retries a takeover the device refused last time.
            pageKeys = .native
        }
        syncPageKeys()
        environment.refreshCountdownPanel()
        environment.advanceCountdownFrame()
    }

    /// Short page-key press during setup. Every other state ignores it, so the
    /// same keys keep turning slides once the countdown runs.
    func adjust(_ delta: Int32) {
        guard let environment else { return }
        state.adjust(delta, now: environment.now)
        environment.refreshCountdownPanel()
        environment.advanceCountdownFrame()
    }

    /// The emergency hide also ends setup or a running countdown, so the page
    /// keys stop being diverted at the same moment.
    func cancel() {
        state.cancel()
        overlay.hide()
        syncPageKeys()
        environment?.refreshCountdownPanel()
        environment?.advanceCountdownFrame()
    }

    func start(seconds: UInt32) {
        guard let environment else { return }
        initialSeconds = seconds
        state.restart(seconds: seconds, now: environment.now)
        if seconds % 60 == 0 {
            countdownChanged(.started(seconds / 60))
        } else {
            environment.recordCountdownDuration(seconds: seconds)
        }
        syncPageKeys()
        environment.refreshCountdownPanel()
        environment.advanceCountdownFrame()
    }

    /// Advances the countdown, keeps the takeover in step and repaints the clock.
    func update(now: Double) {
        if let change = state.tick(now, countsOvertime: overlay.countsOvertime) {
            countdownChanged(change)
        }
        syncPageKeys()
        overlay.update(state: state, now: now, adjust: adjustHint)
    }

    /// The device thread diverts the short page keys exactly while setup asks
    /// for them, so one change means one command.
    private func syncPageKeys() {
        guard let environment else { return }
        let want = state.wantsPageKeys()
        switch (want, pageKeys) {
        case (true, .native):
            let queued = environment.setPageKeysDiverted(true)
            // Without a remote the setup still runs; only adjustment is lost.
            pageKeys = queued ? .requesting : .refused
        case (false, .requesting), (false, .diverted):
            _ = environment.setPageKeysDiverted(false)
            pageKeys = .native
        case (false, .refused):
            pageKeys = .native
        default:
            break
        }
    }

    private var adjustHint: AdjustHint {
        switch pageKeys {
        case .diverted: return .available
        case .refused: return .unavailable
        case .native, .requesting: return .pending
        }
    }

    private func countdownChanged(_ change: Change) {
        switch change {
        case let .started(minutes):
            logStandardError("COUNTDOWN started minutes=\(minutes)")
            initialSeconds = minutes * 60
            environment?.recordCountdownDuration(seconds: minutes * 60)
        case .timeUp:
            overlay.playEndSound()
            let vibrated = environment?.vibrateCountdown("⏰ 课堂倒计时：时间到") ?? false
            logStandardError("COUNTDOWN time up vibrated=\(vibrated)")
            environment?.setCountdownMessage(
                vibrated
                    ? "课堂倒计时：时间到（已振动）。"
                    : "课堂倒计时：时间到（Spotlight 未连接，未振动）。"
            )
        case .closed:
            break
        }
    }

    /// While the countdown is being set, the other hold key must do nothing: a
    /// stray black screen or a closed show would surprise the presenter.
    func holdsAllowed(_ action: HoldAction) -> Bool {
        action == .countdown || !state.wantsPageKeys()
    }

    /// A setup that began without a remote may take the keys over after reconnect.
    func remoteConnected() {
        if pageKeys == .refused && state.wantsPageKeys() {
            pageKeys = .native
            // Retry the page-key takeover on the next frame instead of
            // waiting for the setup deadline.
            environment?.advanceCountdownFrame()
        }
    }

    func pageKeysChanged(_ outcome: RemotePageKeysOutcome) {
        switch outcome {
        case .diverted: pageKeys = .diverted
        case .refused: pageKeys = .refused
        case .released: pageKeys = .native
        }
        environment?.advanceCountdownFrame()
    }

    /// A stopped worker no longer owns any temporary key diversion.
    func resetPageKeys() {
        pageKeys = .native
    }

    private func togglePause() {
        guard let environment else { return }
        state.togglePause(now: environment.now)
        refresh()
    }

    private func adjustRemaining(minutes: Int32) {
        guard let environment else { return }
        state.adjustRemaining(minutes: minutes, now: environment.now)
        refresh()
    }

    private func restart() {
        guard let environment else { return }
        state.restart(seconds: initialSeconds, now: environment.now)
        refresh()
    }

    private func refresh() {
        guard let environment else { return }
        update(now: environment.now)
        environment.refreshCountdownPanel()
        // Pause/resume/restart change the countdown deadline; re-arm the shell.
        environment.advanceCountdownFrame()
    }
}
