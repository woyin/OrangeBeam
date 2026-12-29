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
    private let bridge: VoiceSessionBridge
    private let audio: VoiceSessionAudio
    private let injector: VoiceSessionKeys
    private let environment: VoiceSessionEnvironment
    private var session = VoiceSession()
    private var audioWatchdogTimer: Timer?
    private var lastErrorText: String?
    private var stopped = false
    private(set) var featureEnabled = true
    private var enabled: Bool { featureEnabled && settings.enabled && !stopped }

    init(settings: VoiceInputSettings,
         bridge: VoiceSessionBridge = XiaomiBluetoothBridge(delegate: nil),
         audio: VoiceSessionAudio = VirtualAudioOutput(),
         injector: VoiceSessionKeys = KeyboardInjector(),
         environment: VoiceSessionEnvironment = VoiceSessionEnvironment()) {
        var initial = settings
        initial.outputLevelPercent = min(max(initial.outputLevelPercent, 0), 1000)
        self.settings = initial
        self.audioDevices = []
        self.inputSources = []
        self.bridge = bridge
        self.audio = audio
        self.injector = injector
        self.environment = environment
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
        stopped = false
        if settings.enabled {
            bridge.start()
            startAudioMonitoring()
        }
        refreshAudioDevices()
        refreshInputSources()
        notifyStatus()
    }

    private func startAudioMonitoring() {
        audio.startMonitoring { [weak self] in
            guard let self, self.enabled else { return }
            self.refreshAudioDevices()
        }
    }

    func stop() {
        stopped = true
        shutDown()
        notifyStatus()
    }

    private func shutDown() {
        handleHIDDisconnect()
        bridge.stop()
        audio.stop()
        lastErrorText = nil
    }

    func update(settings newSettings: VoiceInputSettings) {
        let old = settings
        var updated = newSettings
        updated.outputLevelPercent = min(max(updated.outputLevelPercent, 0), 1000)
        settings = updated
        audio.levelPercent = updated.outputLevelPercent
        if enabled {
            if !old.enabled {
                bridge.start()
                startAudioMonitoring()
            }
            if !old.enabled || old.driverMode != updated.driverMode || old.deviceUID != updated.deviceUID || audioDevices.isEmpty || !audio.isConfigured {
                refreshAudioDevices()
            }
        } else if old.enabled && !updated.enabled {
            shutDown()
        }
        onMappingNeedsUpdate?()
        notifyStatus()
    }

    func handleVoiceKey(pressed: Bool) {
        guard enabled else { return }
        if !pressed {
            finishSession(remote: false)
            return
        }
        guard !session.isRecording else { return }
        completeSession()
        defer { if !session.isRecording { discardPending() } }
        guard bridge.isReady else {
            requestBridgeRecovery()
            return updateStatus("蓝牙未就绪")
        }
        guard audio.isConfigured || configureAudio() else { return updateStatus("虚拟音频设备未就绪") }
        let plan = settings.triggerPlan
        guard let key = settings.resolvedVoiceKey else { return updateStatus("请先录制语音触发快捷键") }
        if (settings.voiceKeyMode.requiresAccessibility || plan.requiresFunctionTap) && !environment.permitted() {
            return updateStatus("需要辅助功能权限")
        }
        guard audio.beginSession() else { return updateStatus("虚拟音频设备未就绪") }
        var switched: (String, String)?
        let target = settings.targetInputSourceID
        if settings.autoSwitchInputSource, !target.isEmpty, let current = environment.current(),
           !current.isEmpty, current != target, environment.select(target) {
            switched = (current, target)
        }
        let now = environment.now()
        expirePending(at: now)
        let (snapshot, buffered) = session.begin(plan: plan, key: key, switched: switched, at: now)
        if plan.requiresFunctionTap {
            injector.performKeyShortcut(plan.startShortcut ?? VoiceShortcuts.fnTap)
        } else if key.mode != .function {
            injector.postVoiceKey(key, down: true)
        }
        timing.notice("trigger down session=\(snapshot.id)")
        if !buffered.isEmpty { audio.enqueue(samples: buffered) }
        bridge.openMicrophone()
        updateWatchdog()
        notifyStatus()
    }

    func refreshAudioDevices() {
        audioDevices = environment.devices()
        if settings.driverMode == .existing, settings.deviceUID.isEmpty,
           let preferred = VirtualAudioOutput.preferredDevice(from: audioDevices) {
            settings.deviceUID = preferred.uid
            onSettingsChanged?(settings)
        }
        if enabled { _ = configureAudio() }
        delegate?.voiceCoordinator(self, didChangeDevices: audioDevices, selectedUID: selectedUIDForUI)
        notifyStatus()
    }

    func selectAudioDevice(uid: String) {
        guard settings.driverMode == .existing else { return }
        settings.deviceUID = uid
        if enabled { _ = configureAudio() }
        delegate?.voiceCoordinator(self, didChangeDevices: audioDevices, selectedUID: settings.deviceUID.isEmpty ? nil : settings.deviceUID)
        onSettingsChanged?(settings)
        notifyStatus()
    }

    func playTestTone() {
        guard enabled else { return }
        if audioDevices.isEmpty {
            audioDevices = environment.devices()
        }
        if !audio.isConfigured && !configureAudio() {
            notifyStatus()
            return
        }
        audio.playTestTone(duration: 1)
    }

    func refreshInputSources() {
        inputSources = InputSourceSwitcher.enabledInputSources()
        let selected = settings.targetInputSourceID.isEmpty ? nil : settings.targetInputSourceID
        delegate?.voiceCoordinator(self, didChangeInputSources: inputSources, selectedID: selected)
    }

    var statusText: String {
        guard enabled else { return "已停用" }
        switch session.phase {
        case .recording: return "正在收音"
        case .draining: return "正在结束收音"
        case .idle: break
        }
        let bluetoothPart = "蓝牙：\(bridge.state.displayName)"
        let driverPart = "驱动：\(settings.driverMode.shortName)"
        let audioPart = audio.isConfigured ? "音频已就绪" : "音频未就绪"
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

    private func updateWatchdog() {
        guard session.isRecording || session.hasPending else {
            audioWatchdogTimer?.invalidate()
            audioWatchdogTimer = nil
            return
        }
        guard audioWatchdogTimer == nil else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            self.checkAudioWatchdog()
        }
        RunLoop.main.add(timer, forMode: .common)
        audioWatchdogTimer = timer
    }

    func checkAudioWatchdog() {
        let now = environment.now()
        expirePending(at: now)
        guard case let .recording(snapshot, _, last) = session.phase, now - last >= 1.5 else { return }
        timing.notice("audio watchdog ended session=\(snapshot.id)")
        handleHIDDisconnect()
    }

    private func expirePending(at now: TimeInterval) {
        if session.expirePending(at: now) {
            bridge.closeMicrophone()
            updateWatchdog()
        }
    }

    private func discardPending() {
        guard session.hasPending else { return }
        session.clearPending()
        bridge.closeMicrophone()
        updateWatchdog()
    }

    /// Called when the remote HID channel comes online. If BLE is not ready,
    /// ask the bridge to recover instead of waiting for the next key press.
    func handleHIDConnected() {
        guard enabled else { return }
        requestBridgeRecovery()
        notifyStatus()
    }

    private func requestBridgeRecovery() {
        guard enabled, !bridge.isReady else { return }
        bridge.recoverConnection()
    }

    func handleHIDDisconnect() {
        let close = session.isRecording || session.hasPending
        session.clearPending()
        completeSession()
        if close { bridge.closeMicrophone() }
        updateWatchdog()
    }

    private func finishSession(remote: Bool, id: UInt8? = nil) {
        let tail = session.drain(remote: remote, id: id)
        updateWatchdog()
        guard let tail else { return }
        if !remote { bridge.closeMicrophone() }
        timing.notice("audio tail session=\(tail)")
        notifyStatus()
        audio.endSession { [weak self] in self?.completeSession(tailID: tail) }
    }

    private func completeSession(tailID: Int? = nil) {
        guard let snapshot = session.complete(tailID: tailID) else { return }
        if snapshot.plan.requiresFunctionTap {
            injector.performKeyShortcut(VoiceShortcuts.fnTap)
        } else if snapshot.key.mode != .function {
            injector.postVoiceKey(snapshot.key, down: false)
        }
        timing.notice("trigger up session=\(snapshot.id)")
        if let switched = snapshot.switched, environment.current() == switched.target {
            _ = environment.restore(switched.previous)
        }
        updateStatus(enabled ? "已停止" : statusText)
    }

    // MARK: - Audio Configuration

    @discardableResult
    private func configureAudio() -> Bool {
        guard enabled else { return false }
        if audioDevices.isEmpty {
            audioDevices = environment.devices()
        }
        let device = VirtualAudioOutput.targetDevice(
            from: audioDevices,
            mode: settings.driverMode,
            deviceUID: settings.deviceUID
        )
        guard let target = device else {
            // Keep device monitoring alive so a driver install or reconnect is noticed.
            audio.releaseDevice()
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
        switch state {
        case .ready: break
        default: handleHIDDisconnect()
        }
        notifyStatus()
    }

    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didStartVoice sessionID: UInt8) {
        guard enabled, self.bridge.isReady else { return }
        session.startBLE(sessionID, at: environment.now())
        updateWatchdog()
    }

    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didStopVoice reason: BluetoothVoiceStopReason) {
        finishSession(remote: true, id: nil)
    }

    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didStopVoice reason: BluetoothVoiceStopReason, sessionID: UInt8) {
        finishSession(remote: true, id: sessionID)
    }

    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didDecode samples: [Int16]) {
        guard enabled else { return }
        let now = environment.now()
        expirePending(at: now)
        if session.receive(samples, at: now) { audio.enqueue(samples: samples) }
    }

    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didUpdateBattery level: Int?) {
    }

    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didIdentifyModel model: String?) {
        identifiedModel = model
        delegate?.voiceCoordinator(self, didIdentifyModel: model)
    }
}
