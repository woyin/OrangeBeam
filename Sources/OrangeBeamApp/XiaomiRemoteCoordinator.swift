import Foundation
import OrangeBeamCore

protocol XiaomiRemoteCoordinatorDelegate: AnyObject {
    func xiaomiCoordinator(_ coordinator: XiaomiRemoteCoordinator, didChangeStatus status: String)
    func xiaomiCoordinator(_ coordinator: XiaomiRemoteCoordinator, didChangeConnection connected: Bool)
}

protocol XiaomiInjecting {
    func perform(_ action: RemoteAction)
    func beginHold(_ action: RemoteAction) -> RemoteHoldableKey?
    func endHold(_ key: RemoteHoldableKey)
}

extension KeyboardInjector: XiaomiInjecting {}

protocol XiaomiMapping {
    func apply(customMappingEnabled: Bool, voiceMappingEnabled: Bool, voiceKeyMode: VoiceKeyMode, functionTapEnabled: Bool) -> Bool
    func restore()
    func recoverLeftovers()
}

extension XiaomiHIDMappingManager: XiaomiMapping {}

final class XiaomiRemoteCoordinator: NSObject, XiaomiHIDMonitorDelegate {
    weak var delegate: XiaomiRemoteCoordinatorDelegate?
    var onVoiceKey: ((Bool) -> Void)?
    private(set) var settings: XiaomiRemoteSettings

    private let monitor: XiaomiMonitoring
    private let permissions: () -> (input: Bool, accessibility: Bool)
    private let uptime: () -> Double
    private var nextRefresh = 0.0
    private var pendingRefresh: DispatchWorkItem?
    private var voicePressed = false
    private let injector: XiaomiInjecting
    private let mappingManager: XiaomiMapping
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

    convenience init(settings: XiaomiRemoteSettings, recoveryURL: URL?) {
        self.init(settings: settings, monitor: XiaomiHIDMonitor(), mappingManager: XiaomiHIDMappingManager(recoveryURL: recoveryURL)) {
            (inputMonitoringGranted(), KeyboardInjector.hasAccessibilityPermission())
        }
    }

    init(settings: XiaomiRemoteSettings, monitor: XiaomiMonitoring, mappingManager: XiaomiMapping,
         injector: XiaomiInjecting = KeyboardInjector(),
         uptime: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         permissions: @escaping () -> (input: Bool, accessibility: Bool)) {
        var normalized = settings
        normalized.profile = settings.profile.normalized()
        self.settings = normalized
        self.injector = injector
        self.monitor = monitor
        self.mappingManager = mappingManager
        self.permissions = permissions
        self.uptime = uptime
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
        mappingManager.recoverLeftovers()
        reconcilePermissions(forceMapping: false)
        notifyStatus()
    }

    func stop() {
        guard started else { return }
        started = false
        pendingRefresh?.cancel()
        pendingRefresh = nil
        nextRefresh = 0
        monitor.stop()
        releaseMapping()
        notifyStatus()
    }

    func update(settings: XiaomiRemoteSettings) {
        let oldEnabled = self.settings.enabled
        var normalized = settings
        normalized.profile = settings.profile.normalized()
        self.settings = normalized
        if started && oldEnabled != settings.enabled {
            reconcilePermissions(forceMapping: true)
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
        if changed && started {
            reconcilePermissions(forceMapping: true)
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
        // Activation and panel refresh can request the same TCC checks in
        // one turn. Keep a trailing check so a real revocation is never lost.
        let time = now
        if time < nextRefresh {
            guard pendingRefresh == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                self?.pendingRefresh = nil
                self?.refreshPermissionState()
            }
            pendingRefresh = work
            DispatchQueue.main.asyncAfter(deadline: .now() + (nextRefresh - time), execute: work)
            return
        }
        pendingRefresh?.cancel()
        pendingRefresh = nil
        nextRefresh = time + 0.25
        if reconcilePermissions(forceMapping: false) { notifyStatus() }
    }

    @discardableResult
    private func reconcilePermissions(forceMapping: Bool) -> Bool {
        let current = permissions()
        let changed = current != (lastInputMonitoringGranted, lastAccessibilityGranted)
        lastInputMonitoringGranted = current.input
        lastAccessibilityGranted = current.accessibility
        guard current.input else {
            if !changed, case .failed = connectionState { return false }
            if monitor.isRunning { monitor.stop() }
            releaseMapping()
            connectionState = .failed("输入监控未授权 · 请在「系统」页授权")
            return changed
        }
        if !monitor.isRunning {
            monitor.start()
        } else if monitor.isConnected && (changed || forceMapping) {
            applyMapping()
        }
        return changed || forceMapping
    }

    var statusText: String {
        if !featureEnabled { return "已停用" }
        switch connectionState {
        case .connected:
            if needsAccessibility && !lastAccessibilityGranted {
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
            if needsAccessibility && !lastAccessibilityGranted {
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

    private var needsAccessibility: Bool {
        settings.enabled || (voiceEnabled && (voiceKeyMode.requiresAccessibility || functionTapEnabled))
    }

    private var acceptsButtons: Bool {
        started && monitor.isConnected && settings.enabled && mappingApplied
    }

    private func applyMapping() {
        let custom = settings.enabled && lastAccessibilityGranted
        let voice = voiceEnabled && (lastAccessibilityGranted || (voiceKeyMode == .function && !functionTapEnabled))
        // Restore the previous table before replacing it. A failed write may
        // otherwise roll back to our old mapping and clear its recovery file.
        releaseMapping()
        guard started, monitor.isConnected, lastInputMonitoringGranted, custom || voice else { return }
        mappingApplied = mappingManager.apply(
            customMappingEnabled: custom,
            voiceMappingEnabled: voice,
            voiceKeyMode: voiceKeyMode,
            functionTapEnabled: functionTapEnabled
        )
        guard mappingApplied else {
            mappingManager.restore()
            return
        }
        // Seize may be refused (kIOReturnNotPrivileged) on macOS and fall back
        // to a normal open; the UserKeyMapping still intercepts native keys.
        monitor.setSeizeEnabled(custom)
    }

    private func releaseMapping() {
        let restore = mappingApplied
        mappingApplied = false
        tickToken += 1
        process(engine.reset())
        releaseAllHolds()
        if voicePressed {
            voicePressed = false
            onVoiceKey?(false)
        }
        monitor.setSeizeEnabled(false)
        if restore { mappingManager.restore() }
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

    private var now: Double { uptime() }

    // MARK: - XiaomiHIDMonitorDelegate

    func xiaomiMonitor(_: XiaomiHIDMonitor, didChange state: XiaomiHIDConnectionState) {
        guard started || state == .stopped else { return }
        connectionState = state
        switch state {
        case .connected:
            (lastInputMonitoringGranted, lastAccessibilityGranted) = permissions()
            guard lastInputMonitoringGranted else {
                monitor.stop()
                connectionState = .failed("输入监控未授权 · 请在「系统」页授权")
                notifyStatus()
                return
            }
            mappingManager.recoverLeftovers()
            applyMapping()
            if monitor.isConnected { delegate?.xiaomiCoordinator(self, didChangeConnection: true) }
        case .stopped, .waiting, .failed:
            releaseMapping()
            delegate?.xiaomiCoordinator(self, didChangeConnection: false)
        }
        notifyStatus()
    }

    func xiaomiMonitor(_: XiaomiHIDMonitor, didPress button: XiaomiButton) {
        guard acceptsButtons else { return }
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

    func xiaomiMonitor(_: XiaomiHIDMonitor, didRelease button: XiaomiButton) {
        guard acceptsButtons else { return }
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

    func xiaomiMonitorVoiceKey(_: XiaomiHIDMonitor, pressed: Bool) {
        guard started, monitor.isConnected, voiceEnabled, mappingApplied, voicePressed != pressed else { return }
        voicePressed = pressed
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
            guard let self, self.tickToken == token, self.acceptsButtons else { return }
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
