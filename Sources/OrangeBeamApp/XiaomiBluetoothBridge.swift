import AppKit
import CoreBluetooth
import Foundation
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

final class XiaomiBluetoothBridge: NSObject {
    weak var delegate: XiaomiBluetoothBridgeDelegate?

    private(set) var state: XiaomiBLEState {
        didSet {
            guard oldValue != state else { return }
            delegate?.xiaomiBLE(self, didChange: state)
        }
    }

    var isReady: Bool {
        if case .ready = state { return true }
        return false
    }

    private var central: CBCentralManager?
    private var running = false
    private var targetPeripheral: CBPeripheral?
    private var knownID: UUID?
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

    init(delegate: XiaomiBluetoothBridgeDelegate?) {
        self.delegate = delegate
        self.state = .stopped
        super.init()
    }

    func start() {
        guard !running else { return }
        running = true
        installWakeObserverIfNeeded()
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
        }
        switch central?.state ?? .unknown {
        case .poweredOn:
            beginScanOrReconnect()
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
        resetForCentralUnavailable()
        central?.delegate = nil
        central = nil
        knownID = nil
        state = .stopped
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

    private func beginScanOrReconnect() {
        guard running, let central, central.state == .poweredOn, targetPeripheral == nil,
              reconnectWorkItem == nil else { return }
        if let knownID, let known = central.retrievePeripherals(withIdentifiers: [knownID]).first {
            connect(known)
        } else {
            startScan()
        }
    }

    private func startScan() {
        guard running, let central, central.state == .poweredOn else { return }
        central.stopScan()
        state = .scanning
        let service = CBUUID(string: ATVVProtocol.serviceUUID)
        central.scanForPeripherals(
            withServices: [service],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        let connected = central.retrieveConnectedPeripherals(withServices: [service])
        for peripheral in connected {
            if isPlausibleName(peripheral.name) {
                connect(peripheral)
                break
            }
        }
    }

    private func connect(_ peripheral: CBPeripheral) {
        guard running, central?.state == .poweredOn, targetPeripheral == nil else { return }
        central?.stopScan()
        targetPeripheral = peripheral
        knownID = peripheral.identifier
        peripheral.delegate = self
        deviceName = peripheral.name ?? ""
        link.connect(now: now)
        armDeadline()
        state = .connecting
        central?.connect(peripheral, options: nil)
    }

    private func scheduleReconnect(_ message: String) {
        guard running, let delay = link.retryDelay() else {
            if running { state = .failed(message) }
            return
        }
        state = .reconnecting
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.running else { return }
            self.reconnectWorkItem = nil
            if self.central == nil {
                self.central = CBCentralManager(delegate: self, queue: .main)
            } else {
                self.beginScanOrReconnect()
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
        guard running, !isReady, targetPeripheral == nil, reconnectWorkItem == nil else { return }
        link = XiaomiBLELink()
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
        } else {
            beginScanOrReconnect()
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension XiaomiBluetoothBridge: CBCentralManagerDelegate {
    private func resetForCentralUnavailable() {
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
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
            beginScanOrReconnect()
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
