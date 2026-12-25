import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import OrangeBeamCore

struct AudioOutputDevice: Identifiable, Equatable {
    let id: AudioDeviceID
    let uid: String
    let name: String
}

enum VirtualAudioOutputError: Error, CustomStringConvertible {
    case noDevice
    case configureFailed(String)
    case engineStartFailed(String)

    var description: String {
        switch self {
        case .noDevice:
            return "未找到虚拟音频输出设备"
        case .configureFailed(let message):
            return "配置虚拟音频输出失败：\(message)"
        case .engineStartFailed(let message):
            return "启动音频引擎失败：\(message)"
        }
    }
}

final class VirtualAudioOutput {
    static let preferredUIDs = ["MiRemoteV2ch_UID", "BlackHole2ch_UID"]
    static let preferredNames = ["MiRemoteV 2ch", "BlackHole 2ch"]
    static let bundledUID = "OrangeBeam2ch_UID"
    static let bundledName = "OrangeBeam 2ch"
    static let existingUIDs = ["MiRemoteV2ch_UID", "BlackHole2ch_UID"]
    static let existingNames = ["MiRemoteV 2ch", "BlackHole 2ch"]

    private let stateLock = NSLock()
    private var pendingEndSessionCompletions: [UUID: () -> Void] = [:]

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var format: AVAudioFormat?
    private var configurationObserver: NSObjectProtocol?
    private var defaultOutputListener: AudioObjectPropertyListenerBlock?
    private var configuredDeviceID: AudioDeviceID?
    private var restartWorkItem: DispatchWorkItem?
    private var restartAttempts = 0
    private var outputWatchdog: Timer?
    private(set) var isReady = false

    var levelPercent: Int = 100 {
        didSet {
            let clamped = min(max(levelPercent, 0), 1000)
            if levelPercent != clamped {
                levelPercent = clamped
            }
        }
    }

    static func outputDevices() -> [AudioOutputDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceIDs
        ) == noErr else {
            return []
        }

        var devices: [AudioOutputDevice] = []
        for deviceID in deviceIDs {
            guard deviceHasOutputStreams(deviceID) else { continue }
            let uid = stringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID) ?? ""
            let name = stringProperty(deviceID, selector: kAudioObjectPropertyName) ?? ""
            devices.append(AudioOutputDevice(id: deviceID, uid: uid, name: name))
        }
        return devices.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func isBundledDevice(_ device: AudioOutputDevice) -> Bool {
        device.uid == bundledUID || device.name == bundledName
    }

    static func isExistingVirtualDevice(_ device: AudioOutputDevice) -> Bool {
        existingUIDs.contains(device.uid) || existingNames.contains(device.name)
    }

    static func bundledDevice(from devices: [AudioOutputDevice]) -> AudioOutputDevice? {
        devices.first(where: isBundledDevice)
    }

    static func existingDevices(from devices: [AudioOutputDevice]) -> [AudioOutputDevice] {
        let matches = devices.filter(isExistingVirtualDevice)
        return matches.sorted { lhs, rhs in
            let lhsPriority = existingPriority(lhs)
            let rhsPriority = existingPriority(rhs)
            if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    static func devices(for mode: VoiceDriverMode, from devices: [AudioOutputDevice]) -> [AudioOutputDevice] {
        switch mode {
        case .existing:
            return existingDevices(from: devices)
        case .bundled:
            return bundledDevice(from: devices).map { [$0] } ?? []
        }
    }

    static func preferredDevice(from devices: [AudioOutputDevice], mode: VoiceDriverMode) -> AudioOutputDevice? {
        switch mode {
        case .existing:
            return preferredDevice(from: devices)
        case .bundled:
            return bundledDevice(from: devices)
        }
    }

    static func targetDevice(from devices: [AudioOutputDevice], mode: VoiceDriverMode, deviceUID: String) -> AudioOutputDevice? {
        switch mode {
        case .existing:
            if !deviceUID.isEmpty {
                return existingDevices(from: devices).first(where: { $0.uid == deviceUID })
            }
            return preferredDevice(from: devices)
        case .bundled:
            return bundledDevice(from: devices)
        }
    }

    static func preferredDevice(from devices: [AudioOutputDevice]) -> AudioOutputDevice? {
        if let match = devices.first(where: { $0.uid == "MiRemoteV2ch_UID" || $0.name == "MiRemoteV 2ch" }) {
            return match
        }
        if let match = devices.first(where: { $0.uid == "BlackHole2ch_UID" || $0.name == "BlackHole 2ch" }) {
            return match
        }
        return nil
    }

    private static func existingPriority(_ device: AudioOutputDevice) -> Int {
        if device.uid == "MiRemoteV2ch_UID" || device.name == "MiRemoteV 2ch" { return 0 }
        if device.uid == "BlackHole2ch_UID" || device.name == "BlackHole 2ch" { return 1 }
        return 2
    }

    private static func deviceHasOutputStreams(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
        return status == noErr && dataSize > 0
    }

    private static func stringProperty(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: CFString?
        var dataSize = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer -> OSStatus in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, pointer)
        }
        guard status == noErr, let value else { return nil }
        return value as String
    }

    func configure(deviceID: AudioDeviceID) throws {
        stop()

        let newEngine = AVAudioEngine()
        let newPlayer = AVAudioPlayerNode()
        guard let newFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16000,
            channels: 1,
            interleaved: false
        ) else {
            throw VirtualAudioOutputError.configureFailed("无法创建 16 kHz 单声道音频格式")
        }

        newEngine.attach(newPlayer)
        newEngine.connect(newPlayer, to: newEngine.mainMixerNode, format: newFormat)

        guard let audioUnit = newEngine.outputNode.audioUnit else {
            throw VirtualAudioOutputError.configureFailed("无法获取输出节点 AudioUnit")
        }
        var mutableDeviceID = deviceID
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &mutableDeviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else {
            throw VirtualAudioOutputError.configureFailed("设置输出设备失败（OSStatus \(status)）")
        }

        newEngine.prepare()
        do {
            try newEngine.start()
        } catch {
            newEngine.stop()
            throw VirtualAudioOutputError.engineStartFailed(error.localizedDescription)
        }
        newPlayer.play()
        restartAttempts = 0

        engine = newEngine
        player = newPlayer
        format = newFormat
        configuredDeviceID = deviceID
        isReady = true
        // AVAudioEngine stops itself when CoreAudio reports a configuration
        // change (for example when Bluetooth audio routing settles). Rebuild
        // the output engine so decoded remote speech keeps reaching the
        // virtual device instead of silently going to a stopped player.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: newEngine,
            queue: .main
        ) { [weak self] _ in
            self?.restartAfterConfigurationChange()
        }
        installDefaultOutputListener()
        startOutputWatchdog()
    }

    private func startOutputWatchdog() {
        outputWatchdog?.invalidate()
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.checkOutputHealth()
        }
        RunLoop.main.add(timer, forMode: .common)
        outputWatchdog = timer
    }

    private func checkOutputHealth() {
        guard isReady, let engine, let targetDeviceID = configuredDeviceID else { return }
        if engine.isRunning, currentOutputDeviceID(for: engine) == targetDeviceID {
            if let player, !player.isPlaying {
                player.play()
            }
            return
        }
        if restartAttempts >= 5 {
            restartAttempts = 0
        }
        restartAfterConfigurationChange()
    }

    private func installDefaultOutputListener() {
        guard defaultOutputListener == nil else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.restartAfterConfigurationChange()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
        if status == noErr {
            defaultOutputListener = block
        }
    }

    private func removeDefaultOutputListener() {
        guard let block = defaultOutputListener else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
        defaultOutputListener = nil
    }

    private func currentOutputDeviceID(for engine: AVAudioEngine) -> AudioDeviceID? {
        guard let audioUnit = engine.outputNode.audioUnit else { return nil }
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioUnitGetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            &dataSize
        )
        return status == noErr ? deviceID : nil
    }

    private func restartAfterConfigurationChange() {
        guard let engine, let targetDeviceID = configuredDeviceID else { return }
        if engine.isRunning, currentOutputDeviceID(for: engine) == targetDeviceID {
            restartAttempts = 0
            player?.play()
            return
        }
        restartWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, let engine = self.engine, let targetDeviceID = self.configuredDeviceID else { return }
            if engine.isRunning, self.currentOutputDeviceID(for: engine) == targetDeviceID {
                self.restartAttempts = 0
                self.player?.play()
                return
            }
            guard self.restartAttempts < 5 else {
                logStandardError("AUDIO voice output is still not bound to device \(targetDeviceID) after configuration changes")
                return
            }
            self.restartAttempts += 1
            logStandardError("AUDIO voice output configuration changed; rebinding engine to device \(targetDeviceID)")

            if engine.isRunning {
                engine.stop()
            }
            guard let audioUnit = engine.outputNode.audioUnit else {
                logStandardError("AUDIO voice output has no AudioUnit after configuration change")
                return
            }
            var deviceID = targetDeviceID
            let status = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &deviceID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            guard status == noErr else {
                logStandardError("AUDIO voice output rebind failed (OSStatus \(status))")
                return
            }
            do {
                engine.prepare()
                try engine.start()
                self.player?.play()
                logStandardError("AUDIO voice output rebound to device \(targetDeviceID)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    guard let self,
                          self.engine === engine,
                          engine.isRunning,
                          self.currentOutputDeviceID(for: engine) == targetDeviceID else { return }
                    self.restartAttempts = 0
                }
            } catch {
                logStandardError("AUDIO voice output restart failed: \(error)")
            }
        }
        restartWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: item)
    }

    // Discard stale queued audio even if the engine still reports running.
    func beginSession() {
        guard let player else { return }
        player.stop()
        if let engine, engine.isRunning, currentOutputDeviceID(for: engine) == configuredDeviceID {
            player.play()
        } else {
            restartAfterConfigurationChange()
        }
    }

    func enqueue(samples: [Int16]) {
        guard isReady, let player, let format, !samples.isEmpty else {
            return
        }
        if !player.isPlaying {
            player.play()
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else {
            return
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        guard let channel = buffer.floatChannelData?[0] else { return }

        let scale = Float(levelPercent) / 100.0
        for (index, sample) in samples.enumerated() {
            let value = Float(sample) / 32768.0 * scale
            channel[index] = min(max(value, -1.0), 1.0)
        }

        player.scheduleBuffer(buffer, at: nil, options: [])
    }

    func playTestTone(duration: Double = 1.0) {
        guard duration > 0 else { return }
        let sampleRate = 16000.0
        let frameCount = Int(duration * sampleRate)
        var samples = [Int16]()
        samples.reserveCapacity(frameCount)
        let amplitude = 0.25
        for index in 0..<frameCount {
            let phase = 2.0 * Double.pi * 440.0 * Double(index) / sampleRate
            let value = sin(phase) * amplitude * 32767.0
            samples.append(Int16(value.rounded()))
        }
        enqueue(samples: samples)
    }

    func endSession(completion: @escaping () -> Void) {
        guard isReady, let player, let format else {
            DispatchQueue.main.async {
                completion()
            }
            return
        }
        guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1) else {
            DispatchQueue.main.async {
                completion()
            }
            return
        }
        silence.frameLength = 1
        if let channel = silence.floatChannelData?[0] {
            channel[0] = 0
        }

        let id = UUID()
        stateLock.lock()
        pendingEndSessionCompletions[id] = completion
        stateLock.unlock()

        player.scheduleBuffer(silence, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async {
                self?.finishEndSession(id)
            }
        }
        // Bound key-up latency even if CoreAudio never reports playback.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
            self?.finishEndSession(id)
        }
    }

    private func finishEndSession(_ id: UUID) {
        stateLock.lock()
        let completion = pendingEndSessionCompletions.removeValue(forKey: id)
        stateLock.unlock()
        completion?()
    }

    func stop() {
        outputWatchdog?.invalidate()
        outputWatchdog = nil
        restartWorkItem?.cancel()
        restartWorkItem = nil
        restartAttempts = 0
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        removeDefaultOutputListener()
        configuredDeviceID = nil
        isReady = false
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        format = nil

        stateLock.lock()
        let completions = Array(pendingEndSessionCompletions.values)
        pendingEndSessionCompletions.removeAll()
        stateLock.unlock()

        for completion in completions {
            completion()
        }
    }
}
