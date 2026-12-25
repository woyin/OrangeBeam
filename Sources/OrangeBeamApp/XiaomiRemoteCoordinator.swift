import Foundation
import OrangeBeamCore

protocol XiaomiRemoteCoordinatorDelegate: AnyObject {
    func xiaomiCoordinator(_ coordinator: XiaomiRemoteCoordinator, didChangeStatus status: String)
    func xiaomiCoordinator(_ coordinator: XiaomiRemoteCoordinator, didChangeConnection connected: Bool)
}

final class XiaomiRemoteCoordinator: NSObject, XiaomiHIDMonitorDelegate {
    weak var delegate: XiaomiRemoteCoordinatorDelegate?
    var onVoiceKey: ((Bool) -> Void)?
    private(set) var settings: XiaomiRemoteSettings

    private let monitor = XiaomiHIDMonitor()
    private let injector = KeyboardInjector()
    private let mappingManager: XiaomiHIDMappingManager
    private var engine = ButtonGestureEngine()
    private var heldKeys: [XiaomiButton: RemoteHoldableKey] = [:]

    private var voiceKeyMode: VoiceKeyMode = .function
    private var voiceEnabled = false
    private var functionTapEnabled = false

    private var connectionState: XiaomiHIDConnectionState = .stopped
    private var mappingApplied = false
    private var started = false
    /// Master switch from the System page. Off stops both HID and mapping;
    /// VoiceInputCoordinator stops the BLE bridge separately.
    private(set) var featureEnabled = true
    private var tickToken = 0
    private var lastInputMonitoringGranted = false
    private var lastAccessibilityGranted = false
    private let debugInput = ProcessInfo.processInfo.environment["ORANGE_BEAM_DEBUG_INPUT"] == "1"

    init(settings: XiaomiRemoteSettings, recoveryURL: URL?) {
        var normalized = settings
        normalized.profile = settings.profile.normalized()
        self.settings = normalized
        self.mappingManager = XiaomiHIDMappingManager(recoveryURL: recoveryURL)
        super.init()
        monitor.delegate = self
    }

    /// Turns the Xiaomi feature on or off at the service level. Turning it
    /// off restores the native HID table and releases every held key.
    func setFeatureEnabled(_ enabled: Bool) {
        guard featureEnabled != enabled else { return }
        featureEnabled = enabled
        if enabled {
            if !started { start() } else { notifyStatus() }
        } else {
            if started {
                stop()
            } else {
                mappingManager.recoverLeftovers()
                notifyStatus()
            }
        }
    }

    func start() {
        guard featureEnabled, !started else { return }
        started = true
        monitor.delegate = self
        mappingManager.recoverLeftovers()
        lastInputMonitoringGranted = inputMonitoringGranted()
        lastAccessibilityGranted = KeyboardInjector.hasAccessibilityPermission()
        applyMapping()
        monitor.seizeEnabled = settings.enabled
        monitor.start()
        notifyStatus()
    }

    func stop() {
        guard started else { return }
        started = false
        monitor.stop()
        process(engine.reset())
        releaseAllHolds()
        mappingManager.restore()
        mappingApplied = false
        notifyStatus()
    }

    func update(settings: XiaomiRemoteSettings) {
        let oldEnabled = self.settings.enabled
        var normalized = settings
        normalized.profile = settings.profile.normalized()
        self.settings = normalized
        guard featureEnabled, started else {
            notifyStatus()
            return
        }
        monitor.setSeizeEnabled(self.settings.enabled)
        if oldEnabled != self.settings.enabled {
            applyMapping()
        }
        if !self.settings.enabled {
            process(engine.reset())
            releaseAllHolds()
        }
        notifyStatus()
    }

    func updateVoiceMapping(voiceKeyMode: VoiceKeyMode, voiceEnabled: Bool, functionTapEnabled: Bool) {
        let changed = self.voiceKeyMode != voiceKeyMode ||
            self.voiceEnabled != voiceEnabled ||
            self.functionTapEnabled != functionTapEnabled
        self.voiceKeyMode = voiceKeyMode
        self.voiceEnabled = voiceEnabled
        self.functionTapEnabled = functionTapEnabled
        if changed {
            applyMapping()
        }
        notifyStatus()
    }

    var isConnected: Bool {
        monitor.isConnected
    }

    /// Re-evaluate permissions after the user returns from System Settings.
    /// Without this, a monitor that failed its first permission check stays
    /// stopped until the whole app is restarted.
    func refreshPermissionState() {
        guard started else { return }
        let inputGranted = inputMonitoringGranted()
        let accessibilityGranted = KeyboardInjector.hasAccessibilityPermission()
        let permissionsChanged = inputGranted != lastInputMonitoringGranted ||
            accessibilityGranted != lastAccessibilityGranted
        lastInputMonitoringGranted = inputGranted
        lastAccessibilityGranted = accessibilityGranted
        if inputGranted && !monitor.isRunning && (settings.enabled || voiceEnabled) {
            monitor.start()
        }
        // The merged HID table can be partially rejected while Accessibility
        // is still missing. Re-apply once the user grants it.
        if permissionsChanged && accessibilityGranted && monitor.isConnected && settings.enabled {
            applyMapping()
        }
        notifyStatus()
    }

    var statusText: String {
        if !featureEnabled { return "已停用" }
        switch connectionState {
        case .connected:
            if settings.enabled && !KeyboardInjector.hasAccessibilityPermission() {
                return "已连接 · 需在「系统」页授予\(accessibilityPermissionDisplayName)"
            }
            if settings.enabled && !mappingApplied {
                return "已连接 · 按键映射写入失败"
            }
            if !settings.enabled && voiceEnabled && !mappingApplied {
                return "已连接 · 语音键映射写入失败"
            }
            return settings.enabled ? "已连接 · 按键映射已启用" : "已连接 · 按键映射已停用"
        case .waiting:
            return "等待小米遥控器"
        case .stopped:
            return "已停止"
        case .failed(let message):
            return message
        }
    }

    /// Short label for the header card; statusText stays the tooltip.
    var shortStatusText: String {
        if !featureEnabled { return "已停用" }
        switch connectionState {
        case .connected:
            if settings.enabled && !KeyboardInjector.hasAccessibilityPermission() {
                return "需授权"
            }
            if (settings.enabled || voiceEnabled) && !mappingApplied {
                return "映射失败"
            }
            if settings.enabled { return "已连接 · 映射启用" }
            return voiceEnabled ? "已连接 · 语音就绪" : "已连接"
        case .waiting:
            return "等待连接"
        case .stopped:
            return "已停止"
        case .failed:
            return "连接失败"
        }
    }

    // MARK: - Mapping

    private func applyMapping() {
        guard featureEnabled, started else {
            mappingApplied = false
            return
        }
        // Writing the merged table without Input Monitoring is silently dropped
        // by macOS 15+ and can leave the remote with neither native nor app
        // mappings. Wait until the permission is actually granted.
        if settings.enabled && (!inputMonitoringGranted() || !KeyboardInjector.hasAccessibilityPermission()) {
            mappingApplied = false
            return
        }
        mappingApplied = mappingManager.apply(
            customMappingEnabled: settings.enabled,
            voiceMappingEnabled: voiceEnabled,
            voiceKeyMode: voiceKeyMode,
            functionTapEnabled: functionTapEnabled
        )
    }

    private var timing: GestureTiming {
        let profile = settings.profile
        return GestureTiming(
            doubleClick: Double(profile.doubleClickMilliseconds) / 1000.0,
            longPress: Double(profile.longPressMilliseconds) / 1000.0,
            repeatInterval: Double(profile.repeatIntervalMilliseconds) / 1000.0,
            repeatStart: 0.35
        )
    }

    private var now: Double {
        ProcessInfo.processInfo.systemUptime
    }

    // MARK: - XiaomiHIDMonitorDelegate

    func xiaomiMonitor(_ monitor: XiaomiHIDMonitor, didChange state: XiaomiHIDConnectionState) {
        connectionState = state
        switch state {
        case .connected:
            mappingManager.recoverLeftovers()
            applyMapping()
            delegate?.xiaomiCoordinator(self, didChangeConnection: true)
        case .stopped, .waiting, .failed:
            process(engine.reset())
            releaseAllHolds()
            delegate?.xiaomiCoordinator(self, didChangeConnection: false)
        }
        notifyStatus()
    }

    func xiaomiMonitor(_ monitor: XiaomiHIDMonitor, didPress button: XiaomiButton) {
        guard featureEnabled, settings.enabled else { return }
        if debugInput { logStandardError("XIAOMI INPUT press \(button.rawValue)") }
        let events = engine.press(
            button,
            at: now,
            binding: settings.profile.binding(for: button),
            timing: timing
        )
        process(events)
        scheduleTick()
    }

    func xiaomiMonitor(_ monitor: XiaomiHIDMonitor, didRelease button: XiaomiButton) {
        guard featureEnabled, settings.enabled else { return }
        if debugInput { logStandardError("XIAOMI INPUT release \(button.rawValue)") }
        let events = engine.release(
            button,
            at: now,
            binding: settings.profile.binding(for: button),
            timing: timing
        )
        process(events)
        scheduleTick()
    }

    func xiaomiMonitorVoiceKey(_ monitor: XiaomiHIDMonitor, pressed: Bool) {
        guard featureEnabled else { return }
        onVoiceKey?(pressed)
    }

    // MARK: - Events

    private func process(_ events: [GestureEvent]) {
        for event in events {
            switch event {
            case .fire(let button, let trigger):
                let action = settings.profile.binding(for: button).action(for: trigger)
                if debugInput { logStandardError("XIAOMI INPUT fire \(button.rawValue) \(trigger.rawValue) action=\(action.kind.rawValue)") }
                injector.perform(action)
            case .holdStart(let button, let trigger):
                let action = settings.profile.binding(for: button).action(for: trigger)
                if let key = injector.beginHold(action) {
                    heldKeys[button] = key
                }
            case .holdEnd(let button):
                if let key = heldKeys.removeValue(forKey: button) {
                    injector.endHold(key)
                }
            }
        }
    }

    private func releaseAllHolds() {
        for (_, key) in heldKeys {
            injector.endHold(key)
        }
        heldKeys.removeAll()
    }

    private func scheduleTick() {
        tickToken += 1
        let token = tickToken
        guard let deadline = engine.nextDeadline else { return }
        let delay = max(0, deadline - now)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.tickToken == token else { return }
            self.tick()
        }
    }

    private func tick() {
        let events = engine.tick(at: now)
        process(events)
        scheduleTick()
    }

    private func notifyStatus() {
        delegate?.xiaomiCoordinator(self, didChangeStatus: statusText)
    }
}
