import Foundation
import OrangeBeamCore

protocol VoiceSessionBridge: AnyObject {
    var delegate: XiaomiBluetoothBridgeDelegate? { get set }
    var state: XiaomiBLEState { get }
    var isReady: Bool { get }
    func start()
    func stop()
    func openMicrophone()
    func closeMicrophone()
    /// Ask the bridge to actively recover a stalled connection.
    func recoverConnection()
}
extension XiaomiBluetoothBridge: VoiceSessionBridge {}
extension VoiceSessionBridge {
    /// Default no-op keeps older mocks and bridges without recovery support compatible.
    func recoverConnection() {}
}

protocol VoiceSessionAudio: AnyObject {
    var isReady: Bool { get }
    /// Device is bound and present, even if the engine is idle.
    var isConfigured: Bool { get }
    var levelPercent: Int { get set }
    func configure(deviceID: UInt32) throws
    @discardableResult func beginSession() -> Bool
    func enqueue(samples: [Int16])
    func endSession(completion: @escaping () -> Void)
    func playTestTone(duration: Double)
    func startMonitoring(_ onChange: @escaping () -> Void)
    func releaseDevice()
    func stop()
}
extension VoiceSessionAudio {
    var isConfigured: Bool { isReady }
    func startMonitoring(_ onChange: @escaping () -> Void) {}
    func releaseDevice() { stop() }
}
extension VirtualAudioOutput: VoiceSessionAudio {}

protocol VoiceSessionKeys: AnyObject {
    func performKeyShortcut(_ shortcut: RemoteKeyShortcut)
    func postVoiceKey(_ key: ResolvedVoiceKey, down: Bool)
}
extension KeyboardInjector: VoiceSessionKeys {}

struct VoiceSessionEnvironment {
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var devices = VirtualAudioOutput.outputDevices
    var permitted = KeyboardInjector.hasAccessibilityPermission
    var current = InputSourceSwitcher.currentInputSourceID
    var select = InputSourceSwitcher.selectInputSource(id:)
    var restore = InputSourceSwitcher.restoreInputSource(id:)
}

struct VoiceSession {
    struct Snapshot {
        let id: Int
        let plan: VoiceTriggerPlan
        let key: ResolvedVoiceKey
        let switched: (previous: String, target: String)?
    }

    enum Phase {
        case idle
        case recording(Snapshot, ble: UInt8?, lastActivity: TimeInterval)
        case draining(Snapshot)
    }

    // A new BLE stream may precede HID down while the previous tail is playing.
    private struct Pending {
        let id: UInt8
        let started: TimeInterval
        var samples: [Int16] = []
    }
    static let lead: TimeInterval = 0.3
    static let capacity = 4_800 // 300 ms at 16 kHz
    private var pending: Pending?
    private(set) var phase: Phase = .idle
    private var generation = 0

    var hasPending: Bool { pending != nil }
    var isRecording: Bool {
        if case .recording = phase { return true }
        return false
    }

    mutating func startBLE(_ id: UInt8, at now: TimeInterval) {
        if case let .recording(snapshot, _, last) = phase {
            // Audio can infer a stream before the explicit ATVV start arrives.
            phase = .recording(snapshot, ble: id, lastActivity: last)
        } else if pending?.id != id {
            pending = Pending(id: id, started: now)
        }
    }

    mutating func begin(plan: VoiceTriggerPlan, key: ResolvedVoiceKey,
                        switched: (String, String)?, at now: TimeInterval) -> (Snapshot, [Int16]) {
        generation += 1
        let snapshot = Snapshot(id: generation, plan: plan, key: key, switched: switched)
        phase = .recording(snapshot, ble: pending?.id, lastActivity: now)
        defer { pending = nil }
        return (snapshot, pending?.samples ?? [])
    }

    mutating func receive(_ samples: [Int16], at now: TimeInterval) -> Bool {
        guard !samples.isEmpty else { return false }
        if case let .recording(snapshot, owner?, _) = phase {
            phase = .recording(snapshot, ble: owner, lastActivity: now)
            return true
        }
        if pending != nil {
            pending?.samples.append(contentsOf: samples.suffix(Self.capacity))
            if let count = pending?.samples.count, count > Self.capacity {
                pending?.samples.removeFirst(count - Self.capacity)
            }
        }
        return false
    }

    mutating func expirePending(at now: TimeInterval) -> Bool {
        guard let pending, now - pending.started >= Self.lead else { return false }
        self.pending = nil
        return true
    }

    mutating func clearPending() { pending = nil }

    // A legacy untagged stop still needs a preceding start. A local HID up
    // can end a press even if the remote never acknowledged microphone open.
    // Only a tagged stop whose ID differs from the known owner is a stale
    // session; an ownerless recording still ends on an untagged remote stop.
    mutating func drain(remote: Bool, id: UInt8? = nil) -> Int? {
        if remote, let pending, id == nil || pending.id == id {
            self.pending = nil
            return nil
        }
        guard case let .recording(snapshot, owner, _) = phase else { return nil }
        if remote, let id, id != owner { return nil }
        phase = .draining(snapshot)
        return snapshot.id
    }

    mutating func complete(tailID: Int? = nil) -> Snapshot? {
        let snapshot: Snapshot
        switch phase {
        case .idle: return nil
        case .recording(let active, _, _):
            guard tailID == nil else { return nil }
            snapshot = active
        case .draining(let active):
            guard tailID == nil || tailID == active.id else { return nil }
            snapshot = active
        }
        phase = .idle
        return snapshot
    }
}
