import Foundation

/// HID++ feature that holds the sensor's pointer-speed multiplier.
public let POINTER_SPEED_FEATURE: UInt16 = 0x2205
/// Factory multiplier of the tested Spotlight (0x1400 raw units, 20.00x).
public let DEFAULT_SPOTLIGHT_RAW: UInt16 = 0x1400
public let MIN_SPEED_PERCENT: Int = 10
public let MAX_SPEED_PERCENT: Int = 150
public let MIN_RAW_SPEED: UInt16 = 0x0080
public let MAX_RAW_SPEED: UInt16 = 0x3000
/// Raw units per 1x scale multiplier, so 0x1400 raw is 20.00x.
public let RAW_UNITS_PER_SCALE: Double = 256.0

/// Nearest settable percentage inside the supported range.
public func clampSpeedPercent(_ percent: Int) -> Int {
    min(max(percent, MIN_SPEED_PERCENT), MAX_SPEED_PERCENT)
}

/// Nearest raw speed inside the range the device accepts.
public func clampRawSpeed(_ raw: UInt16) -> UInt16 {
    min(max(raw, MIN_RAW_SPEED), MAX_RAW_SPEED)
}

public func rawToScale(_ raw: UInt16) -> Double {
    Double(raw) / RAW_UNITS_PER_SCALE
}

/// Nearest raw value for a scale multiplier, clamped to the device range.
public func scaleToRaw(_ scale: Double) -> UInt16 {
    if scale.isNaN { return MIN_RAW_SPEED }
    let raw = (scale * RAW_UNITS_PER_SCALE).rounded()
    if !(raw > Double(MIN_RAW_SPEED)) { return MIN_RAW_SPEED }
    if raw >= Double(MAX_RAW_SPEED) { return MAX_RAW_SPEED }
    return UInt16(raw)
}

/// A selectable speed, expressed as a percentage of the device's own baseline
/// so the same choice feels identical on differently configured units.
public enum PointerSpeedPreset: Equatable {
    /// Leave the device exactly as it is. Recorded, never written.
    case `default`
    case slow25
    case half50
    case medium75
    case full100
    case custom(Int)

    public static let all: [PointerSpeedPreset] = [.default, .slow25, .half50, .medium75, .full100, .custom(50)]

    public var key: String {
        switch self {
        case .`default`: return "default"
        case .slow25: return "slow25"
        case .half50: return "half50"
        case .medium75: return "medium75"
        case .full100: return "full100"
        case .custom: return "custom"
        }
    }

    /// Percentages stored in settings also accept the hyphenated spellings.
    public static func fromKey(_ key: String, customPercent: Int = 50) -> PointerSpeedPreset? {
        switch key {
        case "default", "keep", "": return .default
        case "slow25", "slow-25", "slow": return .slow25
        case "half50", "half-50", "half": return .half50
        case "medium75", "medium-75", "medium": return .medium75
        case "full100", "full-100", "full": return .full100
        case "custom": return .custom(clampSpeedPercent(customPercent))
        default: return nil
        }
    }

    public var label: String {
        switch self {
        case .default: return "不调整（保持设备原值）"
        case .slow25: return "25%（慢速）"
        case .half50: return "50%（降一半）"
        case .medium75: return "75%（中速）"
        case .full100: return "100%（设备默认速度）"
        case let .custom(percent): return "自定义 \(clampSpeedPercent(percent))%"
        }
    }

    /// Percentage of the device baseline this preset asks for.
    public var percent: Int {
        switch self {
        case .default: return 100
        case .slow25: return 25
        case .half50: return 50
        case .medium75: return 75
        case .full100: return 100
        case let .custom(percent): return clampSpeedPercent(percent)
        }
    }

    /// The custom percentage, when this preset carries one.
    public var customPercent: Int? {
        if case let .custom(percent) = self { return clampSpeedPercent(percent) }
        return nil
    }

    /// Raw value to write for this preset. The default preset hands back the
    /// baseline untouched so the lease can see there is nothing to change.
    public func targetRaw(baseline: UInt16) -> UInt16 {
        if case .default = self { return baseline }
        let scale = rawToScale(baseline) * Double(percent) / 100.0
        return scaleToRaw(scale)
    }
}

public func getPointerSpeedRequest(
    device: UInt8,
    feature: UInt8,
    softwareId: UInt8 = SOFTWARE_ID
) throws -> Report {
    try Report.request(device: device, feature: feature, function: 0, softwareId: softwareId, payload: [])
}

public func setPointerSpeedRequest(
    device: UInt8,
    feature: UInt8,
    raw: UInt16,
    softwareId: UInt8 = SOFTWARE_ID
) throws -> Report {
    try Report.request(
        device: device,
        feature: feature,
        function: 1,
        softwareId: softwareId,
        payload: [UInt8(raw >> 8), UInt8(raw & 0xff)]
    )
}

/// Big-endian raw speed from a getPointerSpeed reply. Nil means the reply was
/// truncated or carried zero, which no working device reports.
public func parsePointerSpeed(reply: Report) -> UInt16? {
    let payload = reply.payload
    guard payload.count >= 2 else { return nil }
    let raw = UInt16(payload[0]) << 8 | UInt16(payload[1])
    return raw == 0 ? nil : raw
}

/// Temporarily changes one device's pointer speed and restores it on exit.
/// Ordinary return paths must call finish; deinit attempts the same restore
/// during unwinding.
public final class TemporaryPointerSpeed {
    public let device: UInt8
    public let feature: UInt8
    public let softwareId: UInt8
    /// The value read before this lease changed anything.
    public private(set) var originalRaw: UInt16
    /// The value this lease last asked for.
    public private(set) var targetRaw: UInt16
    /// The value the device last confirmed; firmware may limit the request.
    public private(set) var actualRaw: UInt16
    /// Whether this lease still owes the device its original value.
    public private(set) var armed: Bool

    private let startTransact: Transport

    private init(
        startTransact: @escaping Transport,
        device: UInt8,
        feature: UInt8,
        softwareId: UInt8,
        originalRaw: UInt16,
        targetRaw: UInt16
    ) {
        self.startTransact = startTransact
        self.device = device
        self.feature = feature
        self.softwareId = softwareId
        self.originalRaw = originalRaw
        self.targetRaw = targetRaw
        self.actualRaw = originalRaw
        self.armed = false
    }

    /// The value actually in effect differs from the device's original.
    public var applied: Bool { actualRaw != originalRaw }

    /// Reads the original speed, then writes targetRaw unless it is unchanged.
    /// The write is followed by an independent getPointerSpeed readback; the
    /// readback must succeed and be non-zero but need not equal the request,
    /// because firmware may limit the value.
    public static func start(
        transact: @escaping Transport,
        device: UInt8,
        feature: UInt8,
        targetRaw: UInt16,
        softwareId: UInt8 = SOFTWARE_ID
    ) throws -> TemporaryPointerSpeed {
        let reply = try transact(try getPointerSpeedRequest(device: device, feature: feature, softwareId: softwareId))
        guard let original = parsePointerSpeed(reply: reply) else {
            throw MessageError("Pointer speed read returned nothing; the device setting was not changed.")
        }
        let lease = TemporaryPointerSpeed(
            startTransact: transact,
            device: device,
            feature: feature,
            softwareId: softwareId,
            originalRaw: original,
            targetRaw: targetRaw
        )
        if targetRaw == original {
            return lease
        }
        lease.armed = true
        var failure: Error?
        do {
            try lease.write(targetRaw: targetRaw, softwareId: softwareId, transact: transact)
            let readback = try lease.readBack(softwareId: softwareId, transact: transact)
            lease.actualRaw = readback
            lease.targetRaw = targetRaw
        } catch let error {
            failure = error
        }
        if let error = failure {
            var rollback: Error?
            do {
                try lease.write(targetRaw: original, softwareId: 0x0b, transact: transact)
                _ = try lease.readBack(softwareId: 0x0b, transact: transact)
                lease.armed = false
                lease.actualRaw = original
                lease.targetRaw = original
            } catch let rollbackError {
                rollback = rollbackError
            }
            if let rollback = rollback {
                throw MessageError("\(errorMessage(error)); RESTORE FAILED: \(errorMessage(rollback))")
            }
            throw MessageError("\(errorMessage(error)); original pointer speed \(hex4(original)) restored and verified")
        }
        return lease
    }

    /// Switches to another percentage, or to another raw value, while the same
    /// lease is alive. Switching back to the original value restores the device.
    public func update(transact: Transport, targetRaw: UInt16) throws {
        if targetRaw == actualRaw {
            self.targetRaw = targetRaw
            return
        }
        if targetRaw == originalRaw {
            try finish(transact: transact)
            return
        }
        let previousTarget = self.targetRaw
        let previousActual = actualRaw
        let wasArmed = armed
        armed = true
        var failure: Error?
        do {
            try write(targetRaw: targetRaw, softwareId: softwareId, transact: transact)
            let readback = try readBack(softwareId: softwareId, transact: transact)
            actualRaw = readback
            self.targetRaw = targetRaw
        } catch let error {
            failure = error
        }
        if let error = failure {
            self.targetRaw = previousTarget
            actualRaw = previousActual
            armed = wasArmed
            var rollback: Error?
            do {
                try write(targetRaw: originalRaw, softwareId: 0x0b, transact: transact)
                _ = try readBack(softwareId: 0x0b, transact: transact)
                armed = false
                actualRaw = originalRaw
                self.targetRaw = originalRaw
            } catch let rollbackError {
                rollback = rollbackError
            }
            if let rollback = rollback {
                throw MessageError("\(errorMessage(error)); RESTORE FAILED: \(errorMessage(rollback))")
            }
            throw MessageError("\(errorMessage(error)); original pointer speed \(hex4(originalRaw)) restored and verified")
        }
    }

    /// Convenience wrapper: switch to a preset relative to the original speed.
    public func update(transact: Transport, preset: PointerSpeedPreset) throws {
        try update(transact: transact, targetRaw: preset.targetRaw(baseline: originalRaw))
    }

    /// Restores the original speed and verifies it independently. Safe to call
    /// twice; only the first call writes.
    public func finish(transact: Transport) throws {
        guard armed else { return }
        armed = false
        // A different software ID keeps a delayed write reply from matching cleanup.
        try write(targetRaw: originalRaw, softwareId: 0x0b, transact: transact)
        let readback = try readBack(softwareId: 0x0b, transact: transact)
        if readback != originalRaw {
            throw MessageError(
                "Pointer speed restoration readback differs: original=\(hex4(originalRaw)), actual=\(hex4(readback)); unrelated settings were not overwritten"
            )
        }
        actualRaw = readback
        targetRaw = originalRaw
    }

    private func write(targetRaw raw: UInt16, softwareId: UInt8, transact: Transport) throws {
        let request = try setPointerSpeedRequest(device: device, feature: feature, raw: raw, softwareId: softwareId)
        let reply = try transact(request)
        let payload = request.payload
        let echoed = reply.payload.count >= payload.count && Array(reply.payload.prefix(payload.count)) == payload
        // Version 1 firmware acknowledges a write with a zero payload instead of
        // the echo; neither form proves the value was applied, so callers verify.
        if !echoed && reply.payload.contains(where: { $0 != 0 }) {
            throw MessageError("Unexpected setPointerSpeed acknowledgement for \(hex4(raw))")
        }
    }

    private func readBack(softwareId: UInt8, transact: Transport) throws -> UInt16 {
        let reply = try transact(try getPointerSpeedRequest(device: device, feature: feature, softwareId: softwareId))
        guard let raw = parsePointerSpeed(reply: reply) else {
            throw MessageError("Pointer speed readback returned nothing after writing a new value.")
        }
        return raw
    }

    deinit {
        guard armed else { return }
        do {
            try finish(transact: startTransact)
        } catch let error {
            logStandardError("RESTORE FAILED for Spotlight pointer speed: \(errorMessage(error))")
        }
    }
}
