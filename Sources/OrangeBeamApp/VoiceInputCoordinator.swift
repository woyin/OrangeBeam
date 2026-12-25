import AppKit
import Foundation
import OSLog
import OrangeBeamCore

protocol VoiceInputCoordinatorDelegate: AnyObject {
    func voiceCoordinator(_ coordinator: VoiceInputCoordinator, didChangeStatus status: String)
    func voiceCoordinator(_ coordinator: VoiceInputCoordinator, didChangeDevices devices: [AudioOutputDevice], selectedUID: String?)
    func voiceCoordinator(_ coordinator: VoiceInputCoordinator, didChangeInputSources sources: [VoiceInputSource], selectedID: String?)
    func voiceCoordinator(_ coordinator: VoiceInputCoordinator, didChangeBLE state: XiaomiBLEState)
    func voiceCoordinator(_ coordinator: VoiceInputCoordinator, didIdentifyModel model: String?)
}

final class VoiceInputCoordinator: NSObject, XiaomiBluetoothBridgeDelegate {
    weak var delegate: VoiceInputCoordinatorDelegate?
    var onMappingNeedsUpdate: (() -> Void)?
    var onSettingsChanged: ((VoiceInputSettings) -> Void)?
    private(set) var settings: VoiceInputSettings
    private(set) var audioDevices: [AudioOutputDevice]
    private(set) var inputSources: [VoiceInputSource]
    private(set) var identifiedModel: String?

    private let timing = Logger(subsystem: "io.github.woyin.orangebeam", category: "voice")
    private let bridge: XiaomiBluetoothBridge
    private let audio: VirtualAudioOutput
    private let injector: KeyboardInjector

    private struct SessionSnapshot {
        let id: Int
        let startedAt = Date()
        let plan: VoiceTriggerPlan
        let resolvedVoiceKey: ResolvedVoiceKey?
        let previousInputSourceID: String?
    }

    private var draining = false
    private var sessionCounter = 0
    private var activeSession: SessionSnapshot?
    private var audioWatchdogTimer: Timer?
    private var lastDecodedAt: Date?
    private var lastErrorText: String?
    /// Master switch from the System page; off stops BLE and audio.
    private(set) var featureEnabled = true

    init(settings: VoiceInputSettings) {
        var initial = settings
        initial.outputLevelPercent = min(max(initial.outputLevelPercent, 0), 1000)
        self.settings = initial
        self.audioDevices = []
        self.inputSources = []
        self.bridge = XiaomiBluetoothBridge(delegate: nil)
        self.audio = VirtualAudioOutput()
        self.injector = KeyboardInjector()
        super.init()
        self.bridge.delegate = self
        self.audio.levelPercent = initial.outputLevelPercent
    }

    /// Turns the voice feature on or off at the service level. Off releases
    /// active voice keys and stops the BLE bridge and audio output.
    func setFeatureEnabled(_ enabled: Bool) {
        guard featureEnabled != enabled else { return }
        featureEnabled = enabled
        if enabled {
            start()
        } else {
            stop()
        }
    }

    func start() {
        guard featureEnabled else { return }
        if settings.enabled {
            bridge.start()
        }
        refreshAudioDevices()
        refreshInputSources()
        notifyStatus()
    }

    func stop() {
        completeSession()
        bridge.stop()
        audio.stop()
        notifyStatus()
    }

    func update(settings newSettings: VoiceInputSettings) {
        let old = settings
        var updated = newSettings
        updated.outputLevelPercent = min(max(updated.outputLevelPercent, 0), 1000)
        settings = updated
        audio.levelPercent = updated.outputLevelPercent
        guard featureEnabled else {
            onMappingNeedsUpdate?()
            notifyStatus()
            return
        }
        if old.enabled != updated.enabled {
            if updated.enabled {
                bridge.start()
            } else {
                bridge.stop()
            }
        }
        if updated.enabled {
            if old.driverMode != updated.driverMode || old.deviceUID != updated.deviceUID || audioDevices.isEmpty || !audio.isReady {
                refreshAudioDevices()
            }
        } else if old.driverMode != updated.driverMode || old.deviceUID != updated.deviceUID {
            _ = configureAudio()
        }
        onMappingNeedsUpdate?()
        if !updated.enabled {
            completeSession()
        }
        notifyStatus()
    }

    func handleVoiceKey(pressed: Bool) {
        guard featureEnabled, settings.enabled else {
            return
        }
        timing.notice("HID pressed=\(pressed) active=\(self.activeSession != nil) draining=\(self.draining)")
        if pressed {
            // A new press supersedes any pending release.
            completeSession()
            guard bridge.isReady else {
                updateStatus("蓝牙未就绪")
                return
            }
            if !audio.isReady && !configureAudio() {
                updateStatus("虚拟音频设备未就绪")
                return
            }
            let plan = settings.triggerPlan
            guard let resolvedVoiceKey = settings.resolvedVoiceKey else {
                updateStatus("请先录制语音触发快捷键")
                return
            }
            let needsInjection = settings.voiceKeyMode.requiresAccessibility || plan.requiresFunctionTap
            if needsInjection && !KeyboardInjector.hasAccessibilityPermission() {
                updateStatus("需要辅助功能权限")
                return
            }
            var previousInputSourceID: String?
            if settings.autoSwitchInputSource {
                let current = InputSourceSwitcher.currentInputSourceID()
                previousInputSourceID = current
                let target = settings.targetInputSourceID
                if !target.isEmpty && target != current {
                    _ = InputSourceSwitcher.selectInputSource(id: target)
                }
            }
            sessionCounter += 1
            let snapshot = SessionSnapshot(
                id: sessionCounter,
                plan: plan,
                resolvedVoiceKey: resolvedVoiceKey,
                previousInputSourceID: previousInputSourceID
            )
            activeSession = snapshot
            if plan.requiresFunctionTap {
                if let start = plan.startShortcut {
                    injector.performKeyShortcut(start)
                } else {
                    injector.performKeyShortcut(VoiceShortcuts.fnTap)
                }
            } else if let key = snapshot.resolvedVoiceKey, key.mode != .function {
                injector.postVoiceKey(key, down: true)
            }
            timing.notice("trigger down session=\(snapshot.id)")
            audio.beginSession()
            bridge.openMicrophone()
            startAudioWatchdog()
            updateStatus("正在收音")
        } else {
            guard activeSession != nil, !draining else { return }
            bridge.closeMicrophone()
            finishSession()
        }
    }

    func refreshAudioDevices() {
        let devices = VirtualAudioOutput.outputDevices()
        audioDevices = devices
        if settings.driverMode == .existing {
            let existing = VirtualAudioOutput.existingDevices(from: devices)
            if settings.deviceUID.isEmpty || !existing.contains(where: { $0.uid == settings.deviceUID }) {
                if let preferred = VirtualAudioOutput.preferredDevice(from: devices) {
                    settings.deviceUID = preferred.uid
                    onSettingsChanged?(settings)
                } else if !settings.deviceUID.isEmpty {
                    settings.deviceUID = ""
                    onSettingsChanged?(settings)
                }
            }
        }
        if settings.enabled && featureEnabled {
            _ = configureAudio()
        }
        delegate?.voiceCoordinator(self, didChangeDevices: audioDevices, selectedUID: selectedUIDForUI)
        notifyStatus()
    }

    func selectAudioDevice(uid: String) {
        guard settings.driverMode == .existing else { return }
        settings.deviceUID = uid
        _ = configureAudio()
        delegate?.voiceCoordinator(self, didChangeDevices: audioDevices, selectedUID: settings.deviceUID.isEmpty ? nil : settings.deviceUID)
        onSettingsChanged?(settings)
        notifyStatus()
    }

    func playTestTone() {
        if audioDevices.isEmpty {
            audioDevices = VirtualAudioOutput.outputDevices()
        }
        if !audio.isReady && !configureAudio() {
            notifyStatus()
            return
        }
        audio.playTestTone()
    }

    func refreshInputSources() {
        inputSources = InputSourceSwitcher.enabledInputSources()
        let selected = settings.targetInputSourceID.isEmpty ? nil : settings.targetInputSourceID
        delegate?.voiceCoordinator(self, didChangeInputSources: inputSources, selectedID: selected)
    }

    var statusText: String {
        if !featureEnabled { return "已停用" }
        let bluetoothPart = "蓝牙：\(bridge.state.displayName)"
        let driverPart = "驱动：\(settings.driverMode.shortName)"
        let audioPart = audio.isReady ? "音频已就绪" : "音频未就绪"
        let keyPart = "语音键：\(settings.voiceKeyDisplayName)"
        var text = "\(bluetoothPart) · \(driverPart) · \(audioPart) · \(keyPart)"
        if let error = lastErrorText, !error.isEmpty {
            text += " · 错误：\(error)"
        }
        return text
    }

    var bleState: XiaomiBLEState {
        bridge.state
    }

    // MARK: - Session

    /// Remote release events are rare but not guaranteed (Bluetooth glitches,
    /// sleep/wake, or a dropped HID report). Without this guard the injected
    /// voice key stays down and the next press is ignored. Audio packets keep
    /// arriving while the remote microphone is open, so a sustained gap means
    /// the session is over even if no stop event arrived.
    private func startAudioWatchdog() {
        stopAudioWatchdog()
        lastDecodedAt = nil
        let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.checkAudioWatchdog()
        }
        RunLoop.main.add(timer, forMode: .common)
        audioWatchdogTimer = timer
    }

    private func stopAudioWatchdog() {
        audioWatchdogTimer?.invalidate()
        audioWatchdogTimer = nil
    }

    private func checkAudioWatchdog() {
        guard let snapshot = activeSession, !draining else {
            stopAudioWatchdog()
            return
        }
        let idle = Date().timeIntervalSince(lastDecodedAt ?? snapshot.startedAt)
        guard idle > 1.5 else { return }
        logStandardError("VOICE INPUT audio watchdog ended session=\(snapshot.id) idle_ms=\(Int(idle * 1000))")
        bridge.closeMicrophone()
        completeSession()
    }

    private func finishSession() {
        guard let snapshot = activeSession, !draining else { return }
        stopAudioWatchdog()
        timing.notice("audio tail session=\(snapshot.id)")
        draining = true
        audio.endSession { [weak self] in
            guard let self, self.activeSession?.id == snapshot.id else { return }
            self.completeSession()
        }
    }

    private func completeSession() {
        guard let snapshot = activeSession else { return }
        stopAudioWatchdog()
        activeSession = nil
        draining = false
        releaseVoiceKeys(snapshot)
        timing.notice("trigger up session=\(snapshot.id)")
        restoreInputSource(previous: snapshot.previousInputSourceID)
        updateStatus("已停止")
    }

    private func releaseVoiceKeys(_ snapshot: SessionSnapshot) {
        if snapshot.plan.requiresFunctionTap {
            injector.performKeyShortcut(VoiceShortcuts.fnTap)
        } else if let key = snapshot.resolvedVoiceKey, key.mode != .function {
            injector.postVoiceKey(key, down: false)
        }
    }

    private func restoreInputSource(previous: String?) {
        guard let previous, !previous.isEmpty else { return }
        let current = InputSourceSwitcher.currentInputSourceID()
        if previous != current {
            _ = InputSourceSwitcher.restoreInputSource(id: previous)
        }
    }

    // MARK: - Audio Configuration

    @discardableResult
    private func configureAudio() -> Bool {
        if audioDevices.isEmpty {
            audioDevices = VirtualAudioOutput.outputDevices()
        }
        let device = VirtualAudioOutput.targetDevice(
            from: audioDevices,
            mode: settings.driverMode,
            deviceUID: settings.deviceUID
        )
        guard let target = device else {
            audio.stop()
            switch settings.driverMode {
            case .existing:
                lastErrorText = "未找到现有虚拟音频设备（BlackHole 2ch / MiRemoteV 2ch）"
            case .bundled:
                lastErrorText = "橙现音频驱动未安装或尚未加载"
            }
            return false
        }
        do {
            try audio.configure(deviceID: target.id)
            lastErrorText = nil
            return true
        } catch {
            lastErrorText = String(describing: error)
            logStandardError("VoiceInputCoordinator: \(error)")
            return false
        }
    }

    private var selectedUIDForUI: String? {
        switch settings.driverMode {
        case .existing:
            return settings.deviceUID.isEmpty ? nil : settings.deviceUID
        case .bundled:
            return VirtualAudioOutput.bundledDevice(from: audioDevices)?.uid
        }
    }

    // MARK: - Status

    private func updateStatus(_ text: String) {
        delegate?.voiceCoordinator(self, didChangeStatus: text)
    }

    private func notifyStatus() {
        updateStatus(statusText)
    }

    // MARK: - XiaomiBluetoothBridgeDelegate

    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didChange state: XiaomiBLEState) {
        delegate?.voiceCoordinator(self, didChangeBLE: state)
        if activeSession != nil {
            switch state {
            case .ready:
                break
            default:
                finishSession()
            }
        }
        notifyStatus()
    }

    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didStartVoice sessionID: UInt8) {
        updateStatus("正在收音")
    }

    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didStopVoice reason: BluetoothVoiceStopReason) {
        finishSession()
    }

    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didDecode samples: [Int16]) {
        guard activeSession != nil, !draining else { return }
        if lastDecodedAt == nil { timing.notice("first PCM session=\(self.sessionCounter)") }
        lastDecodedAt = Date()
        audio.enqueue(samples: samples)
    }

    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didUpdateBattery level: Int?) {
    }

    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didIdentifyModel model: String?) {
        identifiedModel = model
        delegate?.voiceCoordinator(self, didIdentifyModel: model)
    }
}
