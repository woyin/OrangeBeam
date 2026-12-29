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

protocol VirtualAudioPlayback: AnyObject {
    var playing: Bool { get }
    func matches(_ device: AudioOutputDevice) -> Bool
    func bind(_ device: AudioOutputDevice) throws
    func play()
    func flush()
    func stop()
    func schedule(_ buffer: AVAudioPCMBuffer, completion: @escaping () -> Void)
}

private final class EnginePlayback: VirtualAudioPlayback {
    let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    var playing: Bool { player.isPlaying }

    init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: VirtualAudioOutput.format)
    }

    func matches(_ device: AudioOutputDevice) -> Bool {
        engine.isRunning && currentOutputDeviceID(for: engine) == device.id &&
            VirtualAudioOutput.stringProperty(device.id, selector: kAudioDevicePropertyDeviceUID) == device.uid
    }

    func play() {
        // A device switch can stop the engine asynchronously; restart it on the same route.
        if !engine.isRunning {
            engine.prepare()
            try? engine.start()
        }
        player.play()
        if !player.isPlaying && engine.isRunning { player.play() }
    }
    func flush() { player.stop() }
    func stop() { flush(); engine.stop() }

    func schedule(_ buffer: AVAudioPCMBuffer, completion: @escaping () -> Void) {
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in completion() }
    }

    func bind(_ device: AudioOutputDevice) throws {
        guard VirtualAudioOutput.stringProperty(device.id, selector: kAudioDevicePropertyDeviceUID) == device.uid else {
            throw VirtualAudioOutputError.noDevice
        }
        guard let audioUnit = engine.outputNode.audioUnit else {
            throw VirtualAudioOutputError.configureFailed("无法获取输出节点 AudioUnit")
        }
        var mutableDeviceID = device.id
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

        try startBound(to: device)
    }

    private func startBound(to device: AudioOutputDevice) throws {
        var lastError: Error = VirtualAudioOutputError.noDevice
        for _ in 0..<8 {
            guard let audioUnit = engine.outputNode.audioUnit else {
                throw VirtualAudioOutputError.configureFailed("无法获取输出节点 AudioUnit")
            }
            var mutableDeviceID = device.id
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
            engine.prepare()
            do {
                try engine.start()
            } catch {
                engine.stop()
                lastError = VirtualAudioOutputError.engineStartFailed(error.localizedDescription)
                settleAfterStart()
                continue
            }
            // Binding a non-default device can stop/reconfigure the engine asynchronously.
            settleAfterStart()
            if matches(device) { return }
            engine.stop()
            lastError = VirtualAudioOutputError.noDevice
        }
        throw lastError
    }

    private func settleAfterStart() {
        let deadline = Date().addingTimeInterval(0.02)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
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

}

final class VirtualAudioOutput {
    static let preferredUIDs = ["MiRemoteV2ch_UID", "BlackHole2ch_UID"]
    static let preferredNames = ["MiRemoteV 2ch", "BlackHole 2ch"]
    static let bundledUID = "OrangeBeam2ch_UID"
    static let bundledName = "OrangeBeam 2ch"
    fileprivate static let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
    static let queueLimit = 24
    private static let blockSize = 512
    private let makePlayback: () -> VirtualAudioPlayback
    private var playback: VirtualAudioPlayback?
    private var target: AudioOutputDevice?
    private var configurationObserver: NSObjectProtocol?
    private var defaultOutputListener: AudioObjectPropertyListenerBlock?
    private var restartWorkItem: DispatchWorkItem?
    private var restartAttempts = 0
    private var recoveryExhausted = false
    private var deviceListListener: AudioObjectPropertyListenerBlock?
    private var onDevicesChanged: (() -> Void)?

    // BLE, route events and all queue mutations run on the main thread.
    private var generation = 0
    private var accepting = false
    private var pending: [AVAudioPCMBuffer] = []
    private var pool: [AVAudioPCMBuffer] = []
    private var scheduled = 0
    private var releases: [UUID: () -> Void] = [:]

    private let deviceExists: (AudioOutputDevice) -> Bool
    private let installSystemListeners: Bool

    init(makePlayback: @escaping () -> VirtualAudioPlayback = { EnginePlayback() },
         deviceExists: @escaping (AudioOutputDevice) -> Bool = VirtualAudioOutput.devicePresent,
         installSystemListeners: Bool = true) {
        self.makePlayback = makePlayback
        self.deviceExists = deviceExists
        self.installSystemListeners = installSystemListeners
    }

    /// Engine is currently running on the bound device.
    var isReady: Bool {
        guard let playback, let target else { return false }
        return playback.playing && playback.matches(target)
    }

    /// A device is bound and still present, whether or not the engine is running.
    var isConfigured: Bool {
        guard let target, playback != nil else { return false }
        return deviceExists(target) && restartWorkItem == nil && !recoveryExhausted
    }

    static func devicePresent(_ device: AudioOutputDevice) -> Bool {
        stringProperty(device.id, selector: kAudioDevicePropertyDeviceUID) == device.uid
    }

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
        device.uid == bundledUID
    }

    static func isExistingVirtualDevice(_ device: AudioOutputDevice) -> Bool {
        !device.uid.isEmpty && !isBundledDevice(device) && (preferredUIDs.contains(device.uid) || preferredNames.contains(device.name))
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
        existingDevices(from: devices).first
    }

    private static func existingPriority(_ device: AudioOutputDevice) -> Int {
        if let index = preferredUIDs.firstIndex(of: device.uid) { return index }
        return preferredUIDs.count + (preferredNames.firstIndex(of: device.name) ?? preferredNames.count)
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

    fileprivate static func stringProperty(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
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
        guard let device = Self.outputDevices().first(where: { $0.id == deviceID }) else {
            releaseDevice()
            throw VirtualAudioOutputError.noDevice
        }
        try configure(device: device)
    }

    func configure(device: AudioOutputDevice) throws {
        let reuse = target?.uid == device.uid && target?.id == device.id
        if reuse, playback != nil, deviceExists(device),
           restartWorkItem == nil, !recoveryExhausted {
            // Already bound to a present device; keep the engine idle until a
            // session or test tone needs it.
            return
        }
        releaseDevice()
        guard Self.isBundledDevice(device) || Self.isExistingVirtualDevice(device) else {
            throw VirtualAudioOutputError.noDevice
        }
        let output = makePlayback()
        playback = output
        target = device
        do {
            try output.bind(device)
            guard resumeIfBound() else { throw VirtualAudioOutputError.noDevice }
            restartAttempts = 0
        } catch {
            releaseDevice()
            throw error
        }
        // The route is verified; do not keep AVAudioEngine running while idle.
        deactivateIfIdle()
    }

    private var hasActiveWork: Bool {
        accepting || scheduled > 0 || !pending.isEmpty || restartWorkItem != nil || !releases.isEmpty
    }

    @discardableResult
    private func activate() -> Bool {
        guard let playback, let target else { return false }
        installObserversIfNeeded()
        if isReady { return true }
        playback.play()
        if resumeIfBound() {
            restartAttempts = 0
            recoveryExhausted = false
            return true
        }
        do {
            try playback.bind(target)
        } catch {
            logStandardError("AUDIO voice output activate failed: \(error)")
        }
        if resumeIfBound() {
            restartAttempts = 0
            recoveryExhausted = false
            return true
        }
        recover()
        return isReady
    }

    private func deactivateIfIdle() {
        guard !hasActiveWork else { return }
        guard playback != nil else { return }
        playback?.stop()
        removeObservers()
    }

    private func resumeIfBound() -> Bool {
        guard let playback, let target, playback.matches(target) else { return false }
        if !playback.playing { playback.play() }
        return isReady
    }

    private func checkOutputHealth() {
        guard restartWorkItem == nil, playback != nil else { return }
        if !resumeIfBound() { recover() }
    }

    private func installObserversIfNeeded() {
        guard let backend = playback as? EnginePlayback else { return }
        if configurationObserver == nil {
            configurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: backend.engine, queue: .main
            ) { [weak self] _ in self?.checkOutputHealth() }
        }
        installDefaultOutputListener()
    }

    private func removeObservers() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        removeDefaultOutputListener()
    }

    func startMonitoring(_ onChange: @escaping () -> Void) {
        onDevicesChanged = onChange
        guard installSystemListeners, deviceListListener == nil else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleDeviceListChange()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
        if status == noErr {
            deviceListListener = block
        }
    }

    private func removeDeviceListListener() {
        guard let block = deviceListListener else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
        deviceListListener = nil
    }

    func handleDeviceListChange() {
        if let target, !deviceExists(target) {
            releaseDevice()
        }
        onDevicesChanged?()
    }

    private func recover() {
        guard let playback, restartWorkItem == nil, !recoveryExhausted else { return }
        // Silence immediately, before the debounce interval. Never replay submitted blocks.
        generation += 1
        scheduled = 0
        playback.stop()
        guard restartAttempts < 5 else {
            accepting = false
            recoveryExhausted = true
            pending.removeAll(keepingCapacity: true)
            return
        }
        let item = DispatchWorkItem { [weak self] in
            guard let self, let output = self.playback, let target = self.target else { return }
            self.restartAttempts += 1
            do { try output.bind(target) } catch {
                logStandardError("AUDIO voice output restart failed: \(error)")
                self.restartWorkItem = nil
                self.recover()
                return
            }
            self.restartWorkItem = nil
            guard self.resumeIfBound() else { self.recover(); return }
            self.restartAttempts = 0
            self.recoveryExhausted = false
            while !self.pending.isEmpty && self.isReady {
                self.schedule(self.pending.removeFirst())
            }
            if !self.pending.isEmpty {
                self.recover()
            } else {
                // A recovery triggered by endSession must not leave the engine running.
                self.deactivateIfIdle()
            }
        }
        restartWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120), execute: item)
    }

    private func installDefaultOutputListener() {
        guard defaultOutputListener == nil else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.checkOutputHealth()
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

    @discardableResult
    func beginSession() -> Bool {
        guard playback != nil else { return false }
        resetQueue()
        playback?.flush()
        finishReleases()
        restartAttempts = 0
        recoveryExhausted = false
        _ = activate()
        checkOutputHealth()
        // Only a verified, running route may accept audio; buffered recovery
        // must never pretend the session started and then silently drop audio.
        accepting = isReady
        return accepting
    }

    private func resetQueue() {
        generation += 1
        scheduled = 0
        pending.removeAll(keepingCapacity: true)
        accepting = false
    }

    func enqueue(samples: [Int16]) {
        guard accepting, !samples.isEmpty else { return }
        if scheduled == Self.queueLimit && !isReady { recover() }
        if restartAttempts >= 5 && restartWorkItem == nil { return }
        var rest = samples[...]
        while !rest.isEmpty && scheduled + pending.count < Self.queueLimit {
            let chunk = rest.prefix(Self.blockSize)
            submit(chunk, tone: false)
            rest = rest.dropFirst(chunk.count)
        }
    }

    private func submit(_ samples: ArraySlice<Int16>, tone: Bool) {
        guard !samples.isEmpty, scheduled + pending.count < Self.queueLimit else { return }
        let capacity = AVAudioFrameCount(tone ? samples.count : Self.blockSize)
        guard let buffer = (tone ? nil : pool.popLast()) ?? AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: capacity),
              let channel = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let scale = Float(levelPercent) / 100 / 32768
        for (index, sample) in samples.enumerated() {
            channel[index] = min(max(Float(sample) * scale, -1), 1)
        }
        if isReady {
            schedule(buffer)
        } else {
            recover()
            if !tone && restartWorkItem != nil { pending.append(buffer) }
        }
    }

    private func schedule(_ buffer: AVAudioPCMBuffer) {
        let token = generation
        scheduled += 1
        playback?.schedule(buffer) { [weak self] in
            DispatchQueue.main.async {
                guard let self, token == self.generation else { return }
                self.scheduled -= 1
                if buffer.frameCapacity == Self.blockSize && self.pool.count < Self.queueLimit {
                    self.pool.append(buffer)
                }
                if self.scheduled == 0 {
                    self.finishReleases()
                    self.deactivateIfIdle()
                }
            }
        }
    }

    func playTestTone(duration: Double = 1.0) {
        guard duration > 0, duration <= 10 else { return }
        if !isReady { _ = activate() }
        guard isReady else { return }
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
        submit(samples[...], tone: true)
    }

    func endSession(completion: @escaping () -> Void) {
        accepting = false
        pending.removeAll(keepingCapacity: true)
        guard scheduled > 0, isReady else {
            if scheduled > 0 { recover() }
            DispatchQueue.main.async { [weak self] in
                completion()
                self?.deactivateIfIdle()
            }
            return
        }
        let id = UUID()
        let token = generation
        releases[id] = completion
        // Bound key-up latency even if CoreAudio never reports playback.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
            guard let self, let release = self.releases.removeValue(forKey: id) else { return }
            release()
            if token == self.generation && self.scheduled > 0 {
                self.resetQueue()
                self.playback?.flush()
                self.checkOutputHealth()
            }
            self.deactivateIfIdle()
        }
    }

    private func finishReleases() {
        let completions = releases.values
        releases.removeAll()
        for completion in completions { completion() }
    }

    /// Releases the bound device and engine while keeping device monitoring
    /// alive so a reconnected or newly installed driver is still recognised.
    func releaseDevice() {
        accepting = false
        restartWorkItem?.cancel()
        restartWorkItem = nil
        restartAttempts = 0
        recoveryExhausted = false
        removeObservers()
        resetQueue()
        target = nil
        playback?.stop()
        playback = nil
        finishReleases()
    }

    func stop() {
        releaseDevice()
        removeDeviceListListener()
        onDevicesChanged = nil
    }
}
