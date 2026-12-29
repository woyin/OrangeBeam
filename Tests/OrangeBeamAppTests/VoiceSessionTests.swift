import Foundation
import OrangeBeamCore
@testable import OrangeBeamAppKit

func runVoiceSessionTests() {
    runTest("audio beginSession failure prevents key injection and mic open") {
        let rig = VoiceRig()
        rig.output.beginResult = false
        let voice = rig.voice
        voice.delegate = rig
        voice.handleVoiceKey(pressed: true)
        check(rig.keys.isEmpty)
        checkEqual(rig.source, "previous")
        checkEqual(rig.statuses.last, "虚拟音频设备未就绪")
    }

    runTest("not-ready bridge requests recovery and never injects voice key") {
        let rig = VoiceRig()
        rig.isReady = false
        rig.state = .scanning
        let voice = rig.voice
        voice.delegate = rig
        voice.handleVoiceKey(pressed: true)
        check(rig.keys.isEmpty, "not-ready bridge must never inject the voice key")
        check(rig.pcm.isEmpty)
        checkEqual(rig.recoveries, 1)
        checkEqual(rig.statuses.last, "蓝牙未就绪")
        voice.handleHIDConnected()
        check(rig.recoveries == 2, "HID online with a not-ready bridge must request recovery")
        rig.isReady = true
        rig.state = .ready(name: "mock")
        voice.handleHIDConnected()
        check(rig.recoveries == 2, "ready bridge must not request recovery")
    }

    runTest("configured but unready audio never injects voice key") {
        let rig = VoiceRig()
        rig.output.configured = true
        rig.output.isReady = false
        rig.output.beginResult = false
        let voice = rig.voice
        voice.delegate = rig
        voice.handleVoiceKey(pressed: true)
        check(rig.keys.isEmpty)
        check(rig.output.configures == 0, "configured audio must go straight to beginSession")
        checkEqual(rig.statuses.last, "虚拟音频设备未就绪")
    }

    runTest("disabled voice preserves explicit offline UID without configuring audio") {
        let uid = "offline-third-party-voice-test"
        let voice = VoiceInputCoordinator(settings: VoiceInputSettings(enabled: false, deviceUID: uid, driverMode: .existing))
        var writes = 0
        voice.onSettingsChanged = { _ in writes += 1 }
        voice.refreshAudioDevices()
        checkEqual(voice.settings.deviceUID, uid)
        checkEqual(writes, 0)
        voice.selectAudioDevice(uid: uid)
        check(!voice.statusText.contains("错误"))
        checkEqual(voice.statusText, "已停用")
    }

    runTest("voice BLE before HID buffers only a bounded tail and keeps recording status") {
        let rig = VoiceRig()
        let voice = rig.voice
        rig.startBLE(7)
        rig.decode([1] + Array(repeating: 2, count: 4_799))
        rig.startBLE(7)
        rig.decode([3])
        check(rig.pcm.isEmpty && rig.keys.isEmpty)
        check(!voice.statusText.contains("正在收音"))
        voice.handleVoiceKey(pressed: true)
        voice.handleVoiceKey(pressed: true)
        checkEqual(rig.pcm.count, 4_800)
        checkEqual(rig.pcm.first, 2)
        checkEqual(rig.pcm.last, 3)
        checkEqual(rig.keys, [true])
        voice.refreshAudioDevices()
        voice.xiaomiBLE(rig.sender, didChange: .ready(name: "mock"))
        checkEqual(voice.statusText, "正在收音")
        rig.startBLE(8) // Explicit start supersedes an inferred stream ID.
        rig.stopBLE(7)
        check(rig.tails.isEmpty)
        rig.stopBLE(6)
        check(rig.tails.isEmpty)
        rig.stopBLE(8)
        rig.stopBLE(8)
        voice.handleVoiceKey(pressed: false)
        rig.decode([4])
        checkEqual(rig.pcm.count, 4_800)
        checkEqual(rig.tails.count, 1)
        rig.tails.first?()
        rig.tails.first?()
        checkEqual(rig.keys, [true, false])
        checkEqual(rig.restored, ["previous"])
    }

    runTest("rapid repress isolates stale BLE stop and tail completion") {
        let rig = VoiceRig()
        let voice = rig.voice
        voice.handleVoiceKey(pressed: true)
        rig.startBLE(1)
        voice.handleVoiceKey(pressed: false)
        rig.startBLE(2)
        rig.decode([42])
        voice.handleVoiceKey(pressed: false) // Duplicate up from the preceding press.
        voice.handleVoiceKey(pressed: true)
        rig.tails.first?()
        rig.stopBLE(1)
        checkEqual(rig.pcm, [42])
        checkEqual(rig.keys, [true, false, true])
        checkEqual(rig.tails.count, 1)
        checkEqual(voice.statusText, "正在收音")
        voice.xiaomiBLE(rig.sender, didStopVoice: .remoteTimeout)
        checkEqual(rig.tails.count, 2)
        voice.handleHIDDisconnect()
        rig.tails.last?()
        checkEqual(rig.keys, [true, false, true, false])
        checkEqual(rig.restored.count, 2)
    }

    runTest("expired and stopped pre-roll never crosses into next press") {
        let rig = VoiceRig()
        let voice = rig.voice
        rig.startBLE(1)
        rig.decode([1])
        rig.stopBLE(1)
        rig.startBLE(2)
        rig.decode([2])
        rig.time = 0.31
        voice.checkAudioWatchdog()
        checkEqual(rig.closed, 1)
        voice.handleVoiceKey(pressed: true)
        rig.stopBLE(2) // Late tagged stop for the expired pre-roll is ignored.
        check(rig.tails.isEmpty)
        voice.xiaomiBLE(rig.sender, didStopVoice: .remoteRelease) // Untagged stop still ends an ownerless press.
        checkEqual(rig.tails.count, 1)
        check(rig.pcm.isEmpty)
        rig.tails.last?()
        rig.time = 1.81
        voice.checkAudioWatchdog()
        checkEqual(rig.keys, [true, false])
        checkEqual(rig.closed, 1)
    }

    runTest("ownerless recording ends on untagged remote stop without stuck key") {
        let rig = VoiceRig()
        let voice = rig.voice
        voice.handleVoiceKey(pressed: true) // HID down before any BLE start: owner is nil.
        voice.xiaomiBLE(rig.sender, didStopVoice: .remoteRelease)
        checkEqual(rig.tails.count, 1)
        rig.tails.first?()
        checkEqual(rig.keys, [true, false])
        rig.time = 1.6
        voice.checkAudioWatchdog()
        checkEqual(rig.tails.count, 1)
    }

    runTest("watchdog tracks PCM activity and preserves manual input source changes") {
        let rig = VoiceRig()
        let voice = rig.voice
        voice.handleVoiceKey(pressed: true)
        rig.startBLE(3)
        rig.time = 1
        rig.decode([10])
        rig.time = 2
        voice.checkAudioWatchdog()
        checkEqual(rig.keys, [true])
        rig.source = "manual"
        rig.time = 2.6
        voice.checkAudioWatchdog()
        voice.handleHIDDisconnect()
        checkEqual(rig.closed, 1)
        checkEqual(rig.keys, [true, false])
        check(rig.restored.isEmpty)
        checkEqual(rig.source, "manual")
    }

    runTest("voice audio monitors device changes and reconfigures after driver install") {
        let rig = VoiceRig()
        rig.devices = []
        let voice = rig.voice
        voice.start()
        checkEqual(rig.output.configures, 0)
        check(rig.output.monitor != nil, "enabled voice must listen for audio device changes")
        rig.devices = [AudioOutputDevice(id: 1, uid: "OrangeBeam2ch_UID", name: "OrangeBeam 2ch")]
        rig.output.monitor?()
        checkEqual(rig.output.configures, 1)
        check(rig.output.isReady)
        check(voice.statusText.contains("音频已就绪"))
        rig.devices = []
        rig.output.monitor?()
        checkEqual(rig.output.configures, 1)
        check(!rig.output.isReady)
        voice.setFeatureEnabled(false)
        check(rig.output.monitor == nil, "disabling voice must remove the audio subscription")
    }

    runTest("BLE loss, HID loss and disabling release exactly once") {
        for action in 0..<4 {
            let rig = VoiceRig()
            let voice = rig.voice
            voice.refreshAudioDevices()
            voice.handleVoiceKey(pressed: true)
            rig.startBLE(4)
            switch action {
            case 0: voice.xiaomiBLE(rig.sender, didChange: .reconnecting)
            case 1: voice.handleHIDDisconnect()
            case 2: voice.setFeatureEnabled(false)
            default:
                var settings = voice.settings
                settings.enabled = false
                voice.update(settings: settings)
            }
            rig.stopBLE(4)
            voice.handleVoiceKey(pressed: false)
            checkEqual(rig.keys, [true, false])
            checkEqual(rig.restored, ["previous"])
            check(rig.tails.isEmpty)
            if action >= 2 {
                check(!rig.output.isReady)
                voice.refreshAudioDevices()
                voice.selectAudioDevice(uid: "BlackHole2ch_UID")
                voice.playTestTone()
                voice.handleVoiceKey(pressed: true)
                checkEqual(rig.output.configures, 1)
                checkEqual(rig.output.tones, 0)
                checkEqual(voice.statusText, "已停用")
            }
        }
    }
}

private final class VoiceRig: VoiceSessionBridge, VoiceSessionKeys {
    weak var delegate: XiaomiBluetoothBridgeDelegate?
    let sender = XiaomiBluetoothBridge(delegate: nil)
    let output = MockVoiceAudio()
    var state = XiaomiBLEState.ready(name: "mock")
    var isReady = true
    var recoveries = 0
    var time: TimeInterval = 0
    var devices = [AudioOutputDevice(id: 1, uid: "OrangeBeam2ch_UID", name: "OrangeBeam 2ch")]
    var keys: [Bool] = []
    var source = "previous"
    var restored: [String] = []
    var statuses: [String] = []
    var closed = 0
    var pcm: [Int16] { output.pcm }
    var tails: [() -> Void] { output.tails }

    var voice: VoiceInputCoordinator {
        let settings = VoiceInputSettings(voiceKeyMode: .leftOption, autoSwitchInputSource: true,
                                          targetInputSourceID: "target")
        let environment = VoiceSessionEnvironment(
            now: { self.time },
            devices: { self.devices },
            permitted: { true }, current: { self.source },
            select: { self.source = $0; return true },
            restore: { self.source = $0; self.restored.append($0); return true }
        )
        return VoiceInputCoordinator(settings: settings, bridge: self, audio: output, injector: self,
                                     environment: environment)
    }

    func start() {}
    func stop() { isReady = false }
    func openMicrophone() {}
    func closeMicrophone() { closed += 1 }
    func recoverConnection() { recoveries += 1 }
    func performKeyShortcut(_ shortcut: RemoteKeyShortcut) { check(false, "unexpected shortcut") }
    func postVoiceKey(_ key: ResolvedVoiceKey, down: Bool) { keys.append(down) }
    func startBLE(_ id: UInt8) { delegate?.xiaomiBLE(sender, didStartVoice: id) }
    func stopBLE(_ id: UInt8) {
        delegate?.xiaomiBLE(sender, didStopVoice: .remoteRelease, sessionID: id)
    }
    func decode(_ samples: [Int16]) { delegate?.xiaomiBLE(sender, didDecode: samples) }
}

extension VoiceRig: VoiceInputCoordinatorDelegate {
    func voiceCoordinator(_ coordinator: VoiceInputCoordinator, didChangeStatus status: String) {
        statuses.append(status)
    }
    func voiceCoordinator(_ coordinator: VoiceInputCoordinator, didChangeDevices devices: [AudioOutputDevice], selectedUID: String?) {}
    func voiceCoordinator(_ coordinator: VoiceInputCoordinator, didChangeInputSources sources: [VoiceInputSource], selectedID: String?) {}
    func voiceCoordinator(_ coordinator: VoiceInputCoordinator, didChangeBLE state: XiaomiBLEState) {}
    func voiceCoordinator(_ coordinator: VoiceInputCoordinator, didIdentifyModel model: String?) {}
}

private final class MockVoiceAudio: VoiceSessionAudio {
    var isReady = false
    var configured = false
    var isConfigured: Bool { configured || isReady }
    var levelPercent = 100
    var configures = 0
    var tones = 0
    var pcm: [Int16] = []
    var tails: [() -> Void] = []
    var beginResult = true
    var monitor: (() -> Void)?
    var releases = 0
    func configure(deviceID: UInt32) throws { configures += 1; isReady = true }
    @discardableResult func beginSession() -> Bool { pcm = []; return beginResult }
    func enqueue(samples: [Int16]) { pcm += samples }
    func endSession(completion: @escaping () -> Void) { tails.append(completion) }
    func playTestTone(duration: Double) { tones += 1 }
    func startMonitoring(_ onChange: @escaping () -> Void) { monitor = onChange }
    func releaseDevice() { isReady = false; releases += 1 }
    func stop() { isReady = false; monitor = nil }
}
