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
    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didDecode samples: [Int16])
    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didUpdateBattery level: Int?)
    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didIdentifyModel model: String?)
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
    private var knownPeripheral: CBPeripheral?
    private var transmitCharacteristic: CBCharacteristic?
    private var audioCharacteristic: CBCharacteristic?
    private var controlCharacteristic: CBCharacteristic?
    private var modelCharacteristic: CBCharacteristic?
    private var batteryCharacteristic: CBCharacteristic?

    private var capabilities: ATVVCapabilities?
    private var decoder = IMAADPCMDecoder()
    private var accumulator = FrameAccumulator()
    private var pendingSync: (predictor: Int, stepIndex: Int)?
    private var streaming = false
    private var microphoneOpened = false
    private var sessionID: UInt8 = 0
    private var lastStopTime: Date?

    private var reconnectWorkItem: DispatchWorkItem?
    private var modelTimeoutWorkItem: DispatchWorkItem?
    private var wakeObserver: NSObjectProtocol?
    private var deviceName = ""
    private var hasRequestedCapabilities = false
    private var modelCheckCompleted = false
    private var pendingFailure: String?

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
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        modelTimeoutWorkItem?.cancel()
        modelTimeoutWorkItem = nil
        pendingFailure = nil
        removeWakeObserver()
        central?.stopScan()
        if let peripheral = targetPeripheral {
            central?.cancelPeripheralConnection(peripheral)
        }
        targetPeripheral = nil
        knownPeripheral = nil
        clearCharacteristics()
        resetSession()
        state = .stopped
    }

    func openMicrophone() {
        guard isReady else {
            return
        }
        guard !microphoneOpened, !streaming else {
            return
        }
        let version = capabilities?.version ?? 0x0100
        let codec = capabilities?.selectedCodec ?? 0x02
        let payload = ATVVProtocol.microphoneOpen(version: version, codec: codec)
        let wrote = writeToTransmit(payload)
        if wrote {
            microphoneOpened = true
        }
    }

    func closeMicrophone() {
        guard isReady else {
            return
        }
        guard microphoneOpened || streaming else {
            return
        }
        let version = capabilities?.version ?? 0x0100
        let payload = ATVVProtocol.microphoneClose(version: version, sessionID: sessionID)
        _ = writeToTransmit(payload)
        microphoneOpened = false
        streaming = false
        lastStopTime = Date()
    }

    // MARK: - Scan / Connect

    private func beginScanOrReconnect() {
        guard running, central?.state == .poweredOn else { return }
        if let known = knownPeripheral {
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
        guard running, central?.state == .poweredOn else { return }
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        central?.stopScan()
        targetPeripheral = peripheral
        knownPeripheral = peripheral
        peripheral.delegate = self
        if let name = peripheral.name, !name.isEmpty {
            deviceName = name
        }
        state = .connecting
        central?.connect(peripheral, options: nil)
    }

    private func scheduleReconnect() {
        guard running else { return }
        reconnectWorkItem?.cancel()
        state = .reconnecting
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.running else { return }
            self.reconnectWorkItem = nil
            guard let central = self.central, central.state == .poweredOn else { return }
            self.targetPeripheral = nil
            self.clearCharacteristics()
            if let known = self.knownPeripheral {
                self.connect(known)
            } else {
                self.startScan()
            }
        }
        reconnectWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: item)
    }

    private func failAndDisconnect(_ message: String) {
        pendingFailure = message
        let peripheral = targetPeripheral
        state = .failed(message)
        if let peripheral = peripheral {
            central?.cancelPeripheralConnection(peripheral)
        }
    }

    private func clearCharacteristics() {
        modelTimeoutWorkItem?.cancel()
        modelTimeoutWorkItem = nil
        transmitCharacteristic = nil
        audioCharacteristic = nil
        controlCharacteristic = nil
        modelCharacteristic = nil
        batteryCharacteristic = nil
        hasRequestedCapabilities = false
        modelCheckCompleted = false
    }

    private func resetSession() {
        if streaming {
            streaming = false
            microphoneOpened = false
            accumulator.reset()
            pendingSync = nil
            lastStopTime = Date()
            delegate?.xiaomiBLE(self, didStopVoice: .remoteRelease)
        }
        streaming = false
        microphoneOpened = false
        accumulator.reset()
        pendingSync = nil
        capabilities = nil
        sessionID = 0
        decoder.lowNibbleFirst = false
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
        guard !hasRequestedCapabilities else { return }
        guard writeToTransmit(ATVVProtocol.getCapabilitiesV10) else { return }
        hasRequestedCapabilities = true
    }

    @discardableResult
    private func writeToTransmit(_ data: Data) -> Bool {
        guard let peripheral = targetPeripheral, let transmit = transmitCharacteristic else {
            return false
        }
        let type: CBCharacteristicWriteType
        if transmit.properties.contains(.writeWithoutResponse), peripheral.canSendWriteWithoutResponse {
            type = .withoutResponse
        } else {
            type = .withResponse
        }
        peripheral.writeValue(data, for: transmit, type: type)
        return true
    }

    private func handleControl(_ data: Data) {
        let bytes = [UInt8](data)
        guard let command = bytes.first else { return }
        switch command {
        case 0x0B:
            guard let parsed = ATVVCapabilities.parse(data) else { return }
            capabilities = parsed
            guard ATVVProtocol.supportsAudio(sampleRate: parsed.sampleRate) else {
                failAndDisconnect("设备不支持 16kHz 音频")
                return
            }
            let name = deviceName.isEmpty ? "小米遥控器" : deviceName
            if case .ready = state { return }
            state = .ready(name: name)
        case 0x04:
            guard isReady else { return }
            if bytes.count > 2, bytes[2] != 0x02 {
                failAndDisconnect("仅支持 16kHz 语音")
                return
            }
            let newSession: UInt8 = bytes.count > 3 ? bytes[3] : 0
            sessionID = newSession
            startStreaming(sessionID: newSession)
        case 0x00:
            let reason = ATVVProtocol.voiceStopReason(for: bytes)
            stopStreaming(reason: reason)
        case 0x0A:
            guard bytes.count >= 7 else { return }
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
        guard running, targetPeripheral != nil, isReady else { return }
        if !streaming {
            if !microphoneOpened, let last = lastStopTime, Date().timeIntervalSince(last) < 0.3 {
                return
            }
            startStreaming(sessionID: sessionID)
        }
        let frameSize = capabilities?.frameSize ?? 120
        let frames = accumulator.append(data, frameSize: frameSize)
        for frame in frames {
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

    private func startStreaming(sessionID: UInt8) {
        accumulator.reset()
        pendingSync = nil
        decoder.reset()
        streaming = true
        self.sessionID = sessionID
        delegate?.xiaomiBLE(self, didStartVoice: sessionID)
    }

    private func stopStreaming(reason: BluetoothVoiceStopReason) {
        guard streaming else {
            return
        }
        streaming = false
        microphoneOpened = false
        accumulator.reset()
        pendingSync = nil
        lastStopTime = Date()
        delegate?.xiaomiBLE(self, didStopVoice: reason)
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
        guard running, !isReady else { return }
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        if let known = knownPeripheral {
            connect(known)
        } else {
            startScan()
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension XiaomiBluetoothBridge: CBCentralManagerDelegate {
    private func resetForCentralUnavailable() {
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        modelTimeoutWorkItem?.cancel()
        modelTimeoutWorkItem = nil
        central?.stopScan()
        targetPeripheral = nil
        clearCharacteristics()
        resetSession()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if running {
                beginScanOrReconnect()
            }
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
        guard running else { return }
        switch state {
        case .connecting, .discovering, .ready:
            return
        default:
            break
        }
        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = peripheral.name ?? advertisedName
        guard isPlausibleName(name) else { return }
        connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard running, targetPeripheral?.identifier == peripheral.identifier else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        clearCharacteristics()
        resetSession()
        peripheral.delegate = self
        if let name = peripheral.name, !name.isEmpty {
            deviceName = name
        }
        hasRequestedCapabilities = false
        modelCheckCompleted = false
        pendingFailure = nil
        state = .discovering
        peripheral.discoverServices([
            CBUUID(string: ATVVProtocol.serviceUUID),
            CBUUID(string: "180A"),
            CBUUID(string: "180F")
        ])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard running, targetPeripheral?.identifier == peripheral.identifier else { return }
        targetPeripheral = nil
        clearCharacteristics()
        resetSession()
        scheduleReconnect()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard targetPeripheral?.identifier == peripheral.identifier else { return }
        targetPeripheral = nil
        clearCharacteristics()
        resetSession()
        if let failure = pendingFailure {
            pendingFailure = nil
            state = .failed(failure)
            return
        }
        guard running else { return }
        scheduleReconnect()
    }
}

// MARK: - CBPeripheralDelegate

extension XiaomiBluetoothBridge: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard running, targetPeripheral?.identifier == peripheral.identifier else { return }
        guard error == nil else {
            failAndDisconnect("发现服务失败")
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
        guard running, targetPeripheral?.identifier == peripheral.identifier else { return }
        if error != nil {
            if service.uuid.uuidString.uppercased() == ATVVProtocol.serviceUUID.uppercased() {
                failAndDisconnect("发现语音特征失败")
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
        guard running, targetPeripheral?.identifier == peripheral.identifier else { return }
        let uuid = characteristic.uuid.uuidString.uppercased()
        if uuid == ATVVProtocol.audioUUID.uppercased() || uuid == ATVVProtocol.controlUUID.uppercased() {
            if error != nil {
                failAndDisconnect("订阅语音通道失败")
                return
            }
            tryStartATVV()
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard running, targetPeripheral?.identifier == peripheral.identifier else { return }
        let uuid = characteristic.uuid.uuidString.uppercased()
        if error != nil {
            if uuid == "2A24" {
                modelTimeoutWorkItem?.cancel()
                modelTimeoutWorkItem = nil
                modelCheckCompleted = true
                tryStartATVV()
            }
            return
        }
        guard let value = characteristic.value else { return }
        if uuid == ATVVProtocol.controlUUID.uppercased() {
            handleControl(value)
        } else if uuid == ATVVProtocol.audioUUID.uppercased() {
            handleAudio(value)
        } else if uuid == "2A24" {
            handleModel(value)
        } else if uuid == "2A19" {
            let level = value.first.map { Int($0) }
            delegate?.xiaomiBLE(self, didUpdateBattery: level)
        }
    }
}
