import AppKit
import CoreBluetooth
import Foundation
import OSLog
import OrangeBeamCore

enum XiaomiBLEState: Equatable {
    case stopped
    case unavailable(String)
    case scanning
    case connecting
    case discovering
    case ready(name: String)
    case reconnecting
    case failed(String)

    var displayName: String {
        switch self {
        case .stopped:
            return "已停止"
        case .unavailable(let message):
            return message
        case .scanning:
            return "正在搜索小米遥控器"
        case .connecting:
            return "正在连接"
        case .discovering:
            return "正在识别设备"
        case .ready(let name):
            return "已连接 \(name)"
        case .reconnecting:
            return "正在重连"
        case .failed(let message):
            return message
        }
    }
}

protocol XiaomiBluetoothBridgeDelegate: AnyObject {
    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didChange state: XiaomiBLEState)
    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didStartVoice sessionID: UInt8)
    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didStopVoice reason: BluetoothVoiceStopReason)
    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didStopVoice reason: BluetoothVoiceStopReason, sessionID: UInt8)
    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didDecode samples: [Int16])
    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didUpdateBattery level: Int?)
    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didIdentifyModel model: String?)
}

extension XiaomiBluetoothBridgeDelegate {
    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didStopVoice reason: BluetoothVoiceStopReason, sessionID: UInt8) {
        xiaomiBLE(bridge, didStopVoice: reason)
    }

    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didStopVoice reason: BluetoothVoiceStopReason) {}
}

// MARK: - BLE scheduling and recovery

protocol XiaomiBLECancellable: AnyObject {
    func cancel()
}

protocol XiaomiBLEScheduling: AnyObject {
    func schedule(after delay: TimeInterval, _ work: @escaping () -> Void) -> XiaomiBLECancellable
}

private final class XiaomiBLEDispatchToken: XiaomiBLECancellable {
    private(set) var cancelled = false
    func cancel() { cancelled = true }
}

final class XiaomiBLEDispatchScheduler: XiaomiBLEScheduling {
    private let queue: DispatchQueue

    init(queue: DispatchQueue = .main) {
        self.queue = queue
    }

    func schedule(after delay: TimeInterval, _ work: @escaping () -> Void) -> XiaomiBLECancellable {
        let token = XiaomiBLEDispatchToken()
        queue.asyncAfter(deadline: .now() + max(0, delay)) {
            guard !token.cancelled else { return }
            work()
        }
        return token
    }
}

struct XiaomiBLEReconnectCandidate {
    let identifier: UUID
    let name: String?
    let connect: () -> Void
}

struct XiaomiBLEReconnectActions {
    var retrievePeripherals: (UUID) -> [XiaomiBLEReconnectCandidate]
    var retrieveConnectedPeripherals: () -> [XiaomiBLEReconnectCandidate]
    var startScan: () -> Void
    var stopScan: () -> Void
    var setState: (XiaomiBLEState) -> Void
    var log: (String) -> Void
}

enum XiaomiBLERecoveryReason: String {
    case start
    case explicit
    case wake
    case bluetoothRestart
    case retry
    case backoff

    var resetsScanBudget: Bool {
        switch self {
        case .start, .explicit, .wake, .bluetoothRestart:
            return true
        case .retry, .backoff:
            return false
        }
    }
}

final class XiaomiBLEReconnectCoordinator {
    let policy: XiaomiBLEScanPolicy
    private let store: XiaomiBLEKnownIDStore
    private let scheduler: XiaomiBLEScheduling
    private let actions: XiaomiBLEReconnectActions
    private var backoff: XiaomiBLEScanBackoff
    private var pendingTask: XiaomiBLECancellable?
    private var scanWindowTask: XiaomiBLECancellable?
    private(set) var knownID: UUID?
    private(set) var isActive = false

    var scanAttempts: Int { backoff.scans }
    var isScanBudgetExhausted: Bool { backoff.isExhausted }

    init(store: XiaomiBLEKnownIDStore,
         policy: XiaomiBLEScanPolicy = .standard,
         scheduler: XiaomiBLEScheduling,
         actions: XiaomiBLEReconnectActions) {
        self.store = store
        self.policy = policy
        self.scheduler = scheduler
        self.actions = actions
        self.backoff = XiaomiBLEScanBackoff(policy: policy)
        self.knownID = store.load()
        actions.log("known-id \(XiaomiBLELogRedaction.identifier(self.knownID))")
    }

    func activate() {
        isActive = true
        cancelScheduledWork()
        backoff.reset()
        actions.log("backoff-reset reason=start scans=0")
    }

    func deactivate() {
        isActive = false
        cancelScheduledWork()
        actions.stopScan()
        actions.log("deactivate known=\(XiaomiBLELogRedaction.identifier(knownID))")
    }

    func cancelScheduledWork() {
        pendingTask?.cancel()
        pendingTask = nil
        scanWindowTask?.cancel()
        scanWindowTask = nil
    }

    func remember(_ identifier: UUID) {
        if knownID == identifier { return }
        knownID = identifier
        let saved = store.save(identifier)
        actions.log("known-id-saved \(XiaomiBLELogRedaction.identifier(identifier)) saved=\(saved)")
    }

    func discovered(_ identifier: UUID) {
        cancelScheduledWork()
        backoff.reset()
        actions.stopScan()
        remember(identifier)
        actions.log("discovered \(XiaomiBLELogRedaction.identifier(identifier)) scans=0")
    }

    func recover(reason: XiaomiBLERecoveryReason) {
        guard isActive else { return }
        cancelScheduledWork()
        if reason.resetsScanBudget {
            backoff.reset()
            actions.log("backoff-reset reason=\(reason.rawValue) scans=0")
        }
        if let knownID {
            let known = actions.retrievePeripherals(knownID)
            if let candidate = known.first {
                actions.log("recover reason=\(reason.rawValue) source=known \(XiaomiBLELogRedaction.identifier(knownID)) hits=\(known.count)")
                candidate.connect()
                return
            }
            actions.log("recover reason=\(reason.rawValue) source=known \(XiaomiBLELogRedaction.identifier(knownID)) hits=0")
        }
        let connected = actions.retrieveConnectedPeripherals()
        if let candidate = connected.first {
            actions.log("recover reason=\(reason.rawValue) source=connected \(XiaomiBLELogRedaction.identifier(candidate.identifier)) count=\(connected.count)")
            candidate.connect()
            return
        }
        actions.log("recover reason=\(reason.rawValue) source=connected count=0")
        guard backoff.beginScan() else {
            actions.log("recover reason=\(reason.rawValue) result=scan-exhausted scans=\(backoff.scans)")
            actions.setState(.failed("未找到小米遥控器"))
            return
        }
        actions.log("recover reason=\(reason.rawValue) source=scan attempt=\(backoff.scans)/\(policy.maxScans)")
        actions.setState(.scanning)
        actions.startScan()
        scanWindowTask = scheduler.schedule(after: policy.scanWindow) { [weak self] in
            guard let self, self.isActive else { return }
            self.scanWindowTask = nil
            self.handleScanWindowExpired()
        }
    }

    private func handleScanWindowExpired() {
        guard isActive else { return }
        actions.log("scan-window-expired scans=\(backoff.scans)")
        actions.stopScan()
        guard let delay = backoff.delayAfterFailedScan() else {
            actions.log("scan-budget-exhausted scans=\(backoff.scans)")
            actions.setState(.failed("未找到小米遥控器"))
            return
        }
        actions.log("scan-backoff delay=\(Int(delay)) next=\(backoff.scans + 1)")
        actions.setState(.reconnecting)
        pendingTask = scheduler.schedule(after: delay) { [weak self] in
            guard let self, self.isActive else { return }
            self.pendingTask = nil
            self.recover(reason: .backoff)
        }
    }
}

final class XiaomiBluetoothBridge: NSObject {
    weak var delegate: XiaomiBluetoothBridgeDelegate?

    private(set) var state: XiaomiBLEState {
        didSet {
            guard oldValue != state else { return }
            logSink("state \(Self.redactedStateDescription(state))")
            delegate?.xiaomiBLE(self, didChange: state)
        }
    }

    var isReady: Bool {
        if case .ready = state { return true }
        return false
    }

    private let logSink: (String) -> Void
    private var coordinator: XiaomiBLEReconnectCoordinator!

    private var central: CBCentralManager?
    private var running = false
    private var targetPeripheral: CBPeripheral?
    private var pendingCentralReason: XiaomiBLERecoveryReason = .bluetoothRestart

    var knownPeripheralID: UUID? { coordinator?.knownID }
    private var transmitCharacteristic: CBCharacteristic?
    private var audioCharacteristic: CBCharacteristic?
    private var controlCharacteristic: CBCharacteristic?
    private var modelCharacteristic: CBCharacteristic?
    private var batteryCharacteristic: CBCharacteristic?

    private var capabilities: ATVVCapabilities?
    private var decoder = IMAADPCMDecoder()
    private var accumulator = FrameAccumulator()
    private var pendingSync: (predictor: Int, stepIndex: Int)?
    private var link = XiaomiBLELink()
    private var deadlineWorkItem: DispatchWorkItem?
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private var reconnectWorkItem: DispatchWorkItem?
    private var modelTimeoutWorkItem: DispatchWorkItem?
    private var wakeObserver: NSObjectProtocol?
    private var deviceName = ""
    private var modelCheckCompleted = false

    init(delegate: XiaomiBluetoothBridgeDelegate?,
         knownIDURL: URL? = nil,
         scanPolicy: XiaomiBLEScanPolicy = .standard,
         scheduler: XiaomiBLEScheduling? = nil,
         log: ((String) -> Void)? = nil) {
        self.delegate = delegate
        self.logSink = log ?? Self.defaultLog
        self.state = .stopped
        super.init()
        let store = XiaomiBLEKnownIDStore(fileURL: knownIDURL ?? Self.defaultKnownIDURL())
        let actions = XiaomiBLEReconnectActions(
            retrievePeripherals: { [weak self] identifier in
                guard let self, let central = self.central, central.state == .poweredOn else { return [] }
                return central.retrievePeripherals(withIdentifiers: [identifier]).map { self.candidate(for: $0) }
            },
            retrieveConnectedPeripherals: { [weak self] in
                guard let self, let central = self.central, central.state == .poweredOn else { return [] }
                let service = CBUUID(string: ATVVProtocol.serviceUUID)
                return central.retrieveConnectedPeripherals(withServices: [service])
                    .filter { self.isPlausibleName($0.name) }
                    .map { self.candidate(for: $0) }
            },
            startScan: { [weak self] in self?.performScan() },
            stopScan: { [weak self] in self?.central?.stopScan() },
            setState: { [weak self] state in self?.state = state },
            log: { [weak self] line in self?.logSink(line) }
        )
        self.coordinator = XiaomiBLEReconnectCoordinator(
            store: store,
            policy: scanPolicy,
            scheduler: scheduler ?? XiaomiBLEDispatchScheduler(),
            actions: actions
        )
    }

    private static func defaultLog(_ message: String) {
        Logger(subsystem: "io.github.woyin.orangebeam", category: "xiaomi-ble")
            .notice("\(message, privacy: .public)")
    }

    private static func defaultKnownIDURL() -> URL? {
        AppStorage.supportDir("Orange Beam")?.appendingPathComponent("xiaomi-ble-known-id.txt")
    }

    static func redactedStateDescription(_ state: XiaomiBLEState) -> String {
        switch state {
        case .stopped:
            return "stopped"
        case .unavailable(let message):
            return "unavailable(\(message))"
        case .scanning:
            return "scanning"
        case .connecting:
            return "connecting"
        case .discovering:
            return "discovering"
        case .ready(let name):
            return "ready(\(XiaomiBLELogRedaction.deviceName(name)))"
        case .reconnecting:
            return "reconnecting"
        case .failed(let message):
            return "failed(\(message))"
        }
    }

    func start() {
        guard !running else { return }
        running = true
        installWakeObserverIfNeeded()
        coordinator.activate()
        logSink("start known=\(XiaomiBLELogRedaction.identifier(coordinator.knownID))")
        if central == nil {
            pendingCentralReason = .start
            central = CBCentralManager(delegate: self, queue: .main)
        }
        switch central?.state ?? .unknown {
        case .poweredOn:
            beginScanOrReconnect(reason: .start)
        case .unauthorized:
            state = .unavailable("蓝牙权限未授权")
        case .poweredOff:
            state = .unavailable("蓝牙已关闭")
        case .unsupported:
            state = .unavailable("不支持蓝牙")
        default:
            state = .scanning
        }
    }

    func stop() {
        running = false
        removeWakeObserver()
        coordinator.deactivate()
        resetForCentralUnavailable()
        central?.delegate = nil
        central = nil
        // Keep the persisted known identifier so the next start can reconnect
        // without falling back to an indefinite scan.
        state = .stopped
        logSink("stop known=\(XiaomiBLELogRedaction.identifier(coordinator.knownID))")
    }

    /// Explicit recovery trigger: re-check the persisted peripheral and remotes
    /// already connected to the system, reset scan backoff, then scan briefly.
    func recoverConnection() {
        guard running, !isReady, targetPeripheral == nil else { return }
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        link = XiaomiBLELink()
        if central == nil {
            pendingCentralReason = .explicit
            central = CBCentralManager(delegate: self, queue: .main)
        }
        logSink("recover trigger=explicit known=\(XiaomiBLELogRedaction.identifier(coordinator.knownID))")
        switch central?.state ?? .unknown {
        case .poweredOn:
            beginScanOrReconnect(reason: .explicit)
        case .unauthorized:
            state = .unavailable("蓝牙权限未授权")
        case .poweredOff:
            state = .unavailable("蓝牙已关闭")
        case .unsupported:
            state = .unavailable("不支持蓝牙")
        default:
            break
        }
    }

    func reconnectIfNeeded() {
        guard running, !isReady, targetPeripheral == nil else { return }
        recoverConnection()
    }

    func openMicrophone() {
        guard isReady, link.open() else { return }
        drainWrites()
    }

    func closeMicrophone() {
        guard isReady, link.close() else { return }
        resetAudio()
        drainWrites()
    }

    // MARK: - Scan / Connect

    private func beginScanOrReconnect(reason: XiaomiBLERecoveryReason) {
        guard running, let central, central.state == .poweredOn, targetPeripheral == nil,
              reconnectWorkItem == nil else { return }
        coordinator.recover(reason: reason)
    }

    private func performScan() {
        guard running, let central, central.state == .poweredOn, targetPeripheral == nil else { return }
        central.stopScan()
        state = .scanning
        let service = CBUUID(string: ATVVProtocol.serviceUUID)
        central.scanForPeripherals(
            withServices: [service],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        logSink("scan-start scans=\(coordinator.scanAttempts)")
    }

    private func candidate(for peripheral: CBPeripheral) -> XiaomiBLEReconnectCandidate {
        XiaomiBLEReconnectCandidate(identifier: peripheral.identifier, name: peripheral.name) { [weak self] in
            self?.connect(peripheral)
        }
    }

    private func connect(_ peripheral: CBPeripheral) {
        guard running, central?.state == .poweredOn, targetPeripheral == nil else { return }
        central?.stopScan()
        targetPeripheral = peripheral
        coordinator.remember(peripheral.identifier)
        peripheral.delegate = self
        deviceName = peripheral.name ?? ""
        link.connect(now: now)
        armDeadline()
        state = .connecting
        logSink("connect \(XiaomiBLELogRedaction.identifier(peripheral.identifier)) \(XiaomiBLELogRedaction.deviceName(peripheral.name))")
        central?.connect(peripheral, options: nil)
    }

    private func scheduleReconnect(_ message: String) {
        coordinator.cancelScheduledWork()
        guard running, let delay = link.retryDelay() else {
            if running {
                logSink("retry-exhausted reason=\(message)")
                state = .failed(message)
            }
            return
        }
        state = .reconnecting
        logSink("retry-scheduled delay=\(Int(delay)) reason=\(message)")
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.running else { return }
            self.reconnectWorkItem = nil
            if self.central == nil {
                self.pendingCentralReason = .retry
                self.central = CBCentralManager(delegate: self, queue: .main)
            } else {
                self.beginScanOrReconnect(reason: .retry)
            }
        }
        reconnectWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func failAndDisconnect(_ message: String, retry: Bool = false) {
        guard let peripheral = targetPeripheral else { return }
        central?.cancelPeripheralConnection(peripheral)
        // Cancellation has no attempt token. Retire this manager so a late
        // disconnect cannot tear down a new connection to the same UUID.
        if retry {
            central?.delegate = nil
            central = nil
        }
        resetSession()
        if retry {
            scheduleReconnect(message)
        } else {
            state = .failed(message)
        }
    }

    private func armDeadline() {
        deadlineWorkItem?.cancel()
        deadlineWorkItem = nil
        guard let deadline = link.deadline else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.running, self.targetPeripheral != nil else { return }
            switch self.link.timeout(now: self.now) {
            case .disconnect:
                self.failAndDisconnect("蓝牙连接或语音通信超时", retry: true)
            case .retryCapabilities:
                self.drainWrites()
            case nil:
                self.armDeadline()
            }
        }
        deadlineWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline - now), execute: item)
    }

    private func clearCharacteristics() {
        modelTimeoutWorkItem?.cancel()
        modelTimeoutWorkItem = nil
        transmitCharacteristic = nil
        audioCharacteristic = nil
        controlCharacteristic = nil
        modelCharacteristic = nil
        batteryCharacteristic = nil
        modelCheckCompleted = false
    }

    private func resetAudio() {
        accumulator.reset()
        pendingSync = nil
        decoder.reset()
    }

    private func resetSession() {
        deadlineWorkItem?.cancel()
        deadlineWorkItem = nil
        targetPeripheral?.delegate = nil
        targetPeripheral = nil
        clearCharacteristics()
        let id = link.sessionID
        link.reset()
        resetAudio()
        capabilities = nil
        decoder.lowNibbleFirst = false
        if let id {
            delegate?.xiaomiBLE(self, didStopVoice: .remoteRelease, sessionID: id)
        }
    }

    private func isPlausibleName(_ name: String?) -> Bool {
        guard let raw = name?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return true
        }
        let lower = raw.lowercased()
        let whitelist = [
            "mi rc",
            "xiaomi bluetooth remote 2",
            "xiaomi bluetooth remote 2 pro",
            "小米蓝牙语音遥控器",
            "小米蓝牙遥控器2",
            "小米蓝牙遥控器2 pro",
            "arn9"
        ]
        if whitelist.contains(where: { lower == $0 || lower.contains($0) }) {
            return true
        }
        let keywords = ["xiaomi", "mi rc", "arn9", "小米"]
        return keywords.contains(where: { lower.contains($0) })
    }

    // MARK: - ATVV

    private func tryStartATVV() {
        guard running, targetPeripheral != nil else { return }
        guard modelCheckCompleted else { return }
        guard transmitCharacteristic != nil,
              let audio = audioCharacteristic,
              let control = controlCharacteristic else { return }
        guard audio.isNotifying, control.isNotifying else { return }
        guard link.requestCapabilities() else { return }
        drainWrites()
    }

    private func drainWrites() {
        guard let peripheral = targetPeripheral, let tx = transmitCharacteristic else { return }
        while true {
            guard let mode = XiaomiBLELink.WriteMode.select(
                withoutResponse: tx.properties.contains(.writeWithoutResponse),
                withResponse: tx.properties.contains(.write),
                writable: peripheral.canSendWriteWithoutResponse
            ) else {
                failAndDisconnect("语音通道不可写")
                return
            }
            guard let command = link.nextWrite(mode: mode, now: now) else { break }
            let data: Data
            switch command {
            case .capabilities:
                data = ATVVProtocol.getCapabilitiesV10
            case .open:
                guard let capabilities else { return }
                data = ATVVProtocol.microphoneOpen(version: capabilities.version, codec: capabilities.selectedCodec)
            case .close(let id):
                guard let capabilities else { return }
                data = ATVVProtocol.microphoneClose(version: capabilities.version, sessionID: id)
            }
            peripheral.writeValue(data, for: tx, type: mode == .acknowledged ? .withResponse : .withoutResponse)
        }
        armDeadline()
    }

    private func handleControl(_ data: Data) {
        let bytes = [UInt8](data)
        guard let command = bytes.first else { return }
        switch command {
        case 0x0B:
            guard let parsed = ATVVCapabilities.parse(data), link.acceptCapabilities() else { return }
            armDeadline()
            capabilities = parsed
            guard ATVVProtocol.supportsAudio(sampleRate: parsed.sampleRate) else {
                failAndDisconnect("设备不支持 16kHz 音频")
                return
            }
            let name = deviceName.isEmpty ? "小米遥控器" : deviceName
            state = .ready(name: name)
        case 0x04:
            guard isReady else { return }
            if bytes.count > 2, bytes[2] != 0x02 {
                if link.sessionID == nil { failAndDisconnect("仅支持 16kHz 语音") }
                return
            }
            startStreaming(sessionID: bytes.count > 3 ? bytes[3] : nil, remoteInitiated: true)
        case 0x00:
            let reason = ATVVProtocol.voiceStopReason(for: bytes)
            stopStreaming(reason: reason)
        case 0x0A:
            guard link.opened, bytes.count >= 7 else { return }
            let rawPredictor = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
            let predictor = Int(Int16(bitPattern: rawPredictor))
            let stepIndex = Int(bytes[6])
            pendingSync = (predictor, stepIndex)
            accumulator.reset()
        case 0x08:
            break
        default:
            break
        }
    }

    private func handleAudio(_ data: Data) {
        guard isReady, link.opened, !data.isEmpty else { return }
        // Some remotes send audio before START. Keep the local ID stable.
        if link.sessionID == nil { startStreaming(sessionID: nil) }
        let frameSize = capabilities?.frameSize ?? 120
        let frames = accumulator.append(data, frameSize: frameSize)
        for frame in frames {
            guard link.sessionID != nil else { return }
            if let sync = pendingSync {
                decoder.reset(predictor: sync.predictor, stepIndex: sync.stepIndex)
                pendingSync = nil
            }
            let decoded = decoder.decode(frame)
            let processed = PCMPostprocessor.process(decoded, gainDB: 0)
            if !processed.isEmpty {
                delegate?.xiaomiBLE(self, didDecode: processed)
            }
        }
    }

    private func startStreaming(sessionID: UInt8?, remoteInitiated: Bool = false) {
        let accepted = remoteInitiated ? link.remoteStart(sessionID) : link.start(sessionID)
        guard accepted, let sessionID = link.sessionID else { return }
        accumulator.reset()
        decoder.reset()
        delegate?.xiaomiBLE(self, didStartVoice: sessionID)
    }

    private func stopStreaming(reason: BluetoothVoiceStopReason) {
        guard let id = link.remoteStop() else { return }
        resetAudio()
        delegate?.xiaomiBLE(self, didStopVoice: reason, sessionID: id)
    }

    private func handleModel(_ data: Data) {
        let model = (String(data: data, encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        delegate?.xiaomiBLE(self, didIdentifyModel: model.isEmpty ? nil : model)
        if model.isEmpty {
            modelCheckCompleted = true
            tryStartATVV()
            return
        }
        modelTimeoutWorkItem?.cancel()
        modelTimeoutWorkItem = nil
        let upper = model.uppercased()
        decoder.lowNibbleFirst = upper.contains("ARN9")
        if upper.contains("ARN9") {
            modelCheckCompleted = true
            tryStartATVV()
            return
        }
        if upper.contains("RC001") || upper.contains("RC003") {
            modelCheckCompleted = true
            tryStartATVV()
            return
        }
        failAndDisconnect("不支持的设备型号：\(model)")
    }

    // MARK: - Wake

    private func installWakeObserverIfNeeded() {
        guard wakeObserver == nil else { return }
        // NSWorkspace.didWakeNotification raw value; keeps this file Foundation-only.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleWake()
        }
    }

    private func removeWakeObserver() {
        if let observer = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            wakeObserver = nil
        }
    }

    private func handleWake() {
        guard running, !isReady, targetPeripheral == nil else { return }
        link = XiaomiBLELink()
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        logSink("wake known=\(XiaomiBLELogRedaction.identifier(coordinator.knownID))")
        if central == nil {
            pendingCentralReason = .wake
            central = CBCentralManager(delegate: self, queue: .main)
        } else {
            beginScanOrReconnect(reason: .wake)
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension XiaomiBluetoothBridge: CBCentralManagerDelegate {
    private func resetForCentralUnavailable() {
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        coordinator.cancelScheduledWork()
        if central?.state == .poweredOn {
            central?.stopScan()
            if let targetPeripheral { central?.cancelPeripheralConnection(targetPeripheral) }
        }
        resetSession()
        link = XiaomiBLELink()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard running, central === self.central else { return }
        switch central.state {
        case .poweredOn:
            let reason = pendingCentralReason
            pendingCentralReason = .bluetoothRestart
            logSink("central powered-on reason=\(reason.rawValue)")
            beginScanOrReconnect(reason: reason)
        case .unauthorized:
            resetForCentralUnavailable()
            state = .unavailable("蓝牙权限未授权")
        case .poweredOff:
            resetForCentralUnavailable()
            state = .unavailable("蓝牙已关闭")
        case .unsupported:
            resetForCentralUnavailable()
            state = .unavailable("不支持蓝牙")
        case .resetting:
            resetForCentralUnavailable()
            state = .scanning
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        guard running, self.central === central, state == .scanning else { return }
        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = peripheral.name ?? advertisedName
        guard isPlausibleName(name) else { return }
        coordinator.discovered(peripheral.identifier)
        logSink("discover \(XiaomiBLELogRedaction.identifier(peripheral.identifier)) \(XiaomiBLELogRedaction.deviceName(name))")
        connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard running, self.central === central, targetPeripheral === peripheral else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        guard state == .connecting else { return }
        link.connected(now: now)
        armDeadline()
        if let name = peripheral.name, !name.isEmpty { deviceName = name }
        state = .discovering
        peripheral.discoverServices([
            CBUUID(string: ATVVProtocol.serviceUUID),
            CBUUID(string: "180A"),
            CBUUID(string: "180F")
        ])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard running, self.central === central, targetPeripheral === peripheral, state == .connecting else { return }
        resetSession()
        scheduleReconnect("蓝牙连接失败")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard running, self.central === central, targetPeripheral === peripheral else { return }
        resetSession()
        scheduleReconnect("蓝牙连接已断开")
    }
}

// MARK: - CBPeripheralDelegate

extension XiaomiBluetoothBridge: CBPeripheralDelegate {
    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard running, targetPeripheral === peripheral else { return }
        drainWrites()
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard running, targetPeripheral === peripheral, characteristic === transmitCharacteristic else { return }
        guard link.acknowledge(success: error == nil) else {
            failAndDisconnect("语音指令写入失败", retry: true)
            return
        }
        drainWrites()
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard running, targetPeripheral === peripheral, state == .discovering else { return }
        guard error == nil else {
            failAndDisconnect("发现服务失败", retry: true)
            return
        }
        let services = peripheral.services ?? []
        var hasModelService = false
        var hasATVVService = false
        for service in services {
            let uuid = service.uuid.uuidString.uppercased()
            if uuid == ATVVProtocol.serviceUUID.uppercased() {
                hasATVVService = true
                peripheral.discoverCharacteristics([
                    CBUUID(string: ATVVProtocol.transmitUUID),
                    CBUUID(string: ATVVProtocol.audioUUID),
                    CBUUID(string: ATVVProtocol.controlUUID)
                ], for: service)
            } else if uuid == "180A" {
                hasModelService = true
                peripheral.discoverCharacteristics([CBUUID(string: "2A24")], for: service)
            } else if uuid == "180F" {
                peripheral.discoverCharacteristics([CBUUID(string: "2A19")], for: service)
            }
        }
        if !hasATVVService {
            failAndDisconnect("未找到语音服务")
            return
        }
        if !hasModelService {
            modelCheckCompleted = true
            tryStartATVV()
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard running, targetPeripheral === peripheral,
              peripheral.services?.contains(where: { $0 === service }) == true,
              state == .discovering || (isReady && service.uuid == CBUUID(string: "180F")) else { return }
        if error != nil {
            if service.uuid.uuidString.uppercased() == ATVVProtocol.serviceUUID.uppercased() {
                failAndDisconnect("发现语音特征失败", retry: true)
            } else if service.uuid.uuidString.uppercased() == "180A" {
                modelCheckCompleted = true
                tryStartATVV()
            }
            return
        }
        let uuid = service.uuid.uuidString.uppercased()
        let characteristics = service.characteristics ?? []
        if uuid == ATVVProtocol.serviceUUID.uppercased() {
            for characteristic in characteristics {
                let charUUID = characteristic.uuid.uuidString.uppercased()
                if charUUID == ATVVProtocol.transmitUUID.uppercased() {
                    transmitCharacteristic = characteristic
                } else if charUUID == ATVVProtocol.audioUUID.uppercased() {
                    audioCharacteristic = characteristic
                    peripheral.setNotifyValue(true, for: characteristic)
                } else if charUUID == ATVVProtocol.controlUUID.uppercased() {
                    controlCharacteristic = characteristic
                    peripheral.setNotifyValue(true, for: characteristic)
                }
            }
            tryStartATVV()
        } else if uuid == "180A" {
            if let model = characteristics.first(where: {
                $0.uuid.uuidString.uppercased() == "2A24"
            }) {
                modelCharacteristic = model
                modelTimeoutWorkItem?.cancel()
                let item = DispatchWorkItem { [weak self] in
                    guard let self, self.running, !self.modelCheckCompleted else { return }
                    self.modelTimeoutWorkItem = nil
                    self.modelCheckCompleted = true
                    self.tryStartATVV()
                }
                modelTimeoutWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: item)
                peripheral.readValue(for: model)
            } else {
                modelCheckCompleted = true
                tryStartATVV()
            }
        } else if uuid == "180F" {
            if let battery = characteristics.first(where: {
                $0.uuid.uuidString.uppercased() == "2A19"
            }) {
                batteryCharacteristic = battery
                peripheral.readValue(for: battery)
                if battery.properties.contains(.notify) || battery.properties.contains(.indicate) {
                    peripheral.setNotifyValue(true, for: battery)
                }
            }
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard running, targetPeripheral === peripheral,
              characteristic === audioCharacteristic || characteristic === controlCharacteristic else { return }
        guard error == nil, characteristic.isNotifying else {
            failAndDisconnect("订阅语音通道失败", retry: true)
            return
        }
        tryStartATVV()
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard running, targetPeripheral === peripheral else { return }
        if characteristic === modelCharacteristic {
            guard !modelCheckCompleted, state == .discovering else { return }
            modelTimeoutWorkItem?.cancel()
            modelTimeoutWorkItem = nil
            if error == nil, let value = characteristic.value {
                handleModel(value)
            } else {
                modelCheckCompleted = true
                tryStartATVV()
            }
            return
        }
        guard error == nil, let value = characteristic.value else { return }
        if characteristic === controlCharacteristic {
            handleControl(value)
        } else if characteristic === audioCharacteristic {
            handleAudio(value)
        } else if characteristic === batteryCharacteristic {
            let level = value.first.map { Int($0) }
            delegate?.xiaomiBLE(self, didUpdateBattery: level)
        }
    }
}
