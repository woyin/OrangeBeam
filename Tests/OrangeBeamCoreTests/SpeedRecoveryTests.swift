import OrangeBeamCore

private final class SpeedDevice {
    var value: UInt16 = 0x1400
    var failNextReadback = false
    var ignoreRestore = false
    var writes = 0

    func send(_ request: Report) throws -> Report {
        var payload: [UInt8] = []
        if request.function == 1 {
            writes += 1
            if !ignoreRestore || request.softwareId != 0x0b {
                value = UInt16(request.payload[0]) << 8 | UInt16(request.payload[1])
            }
        } else {
            if writes > 0 && failNextReadback {
                failNextReadback = false
                throw MessageError("simulated timeout")
            }
            payload = [UInt8(value >> 8), UInt8(truncatingIfNeeded: value)]
        }
        return try Report.request(device: request.device, feature: request.feature,
                                  function: request.function, softwareId: request.softwareId, payload: payload)
    }

    func begin(_ value: UInt16) throws -> TemporaryPointerSpeed {
        try .start(transact: send, device: 1, feature: 10, targetRaw: value)
    }
}

func runSpeedRecoveryTests() {
    runTest("unconfirmed restoration cannot suppress a retry at the last known speed") {
        let device = SpeedDevice()
        let lease = try device.begin(0x0a00)
        do {
            try lease.update(transact: { request in
                if request.function == 0 || request.softwareId == 0x0b { throw MessageError("offline") }
                return try device.send(request)
            }, preset: .slow25)
            check(false)
        } catch { check(lease.armed) }
        try lease.update(transact: device.send, preset: .half50)
        checkEqual(device.value, 0x0a00)
        try lease.finish(transact: device.send)
    }

    runTest("failed start must verify the original value") {
        let device = SpeedDevice()
        device.failNextReadback = true
        device.ignoreRestore = true
        do { _ = try device.begin(0x0a00); check(false) }
        catch { check(errorMessage(error).contains("RESTORE FAILED")) }
        checkEqual(device.value, 0x0a00)
    }
    runTest("failed live change remains recoverable") {
        let device = SpeedDevice()
        let lease = try device.begin(device.value)
        device.failNextReadback = true
        device.ignoreRestore = true
        do { try lease.update(transact: device.send, preset: .half50); check(false) }
        catch { check(errorMessage(error).contains("RESTORE FAILED")) }
        check(lease.armed)
        device.ignoreRestore = false
        try lease.finish(transact: device.send)
        checkEqual(device.value, 0x1400)
    }
    runTest("restore failure keeps retry enabled") {
        let device = SpeedDevice()
        let lease = try device.begin(0x0a00)
        device.ignoreRestore = true
        do { try lease.finish(transact: device.send); check(false) } catch { check(lease.armed) }
        device.ignoreRestore = false
        try lease.finish(transact: device.send)
        checkEqual(device.value, 0x1400)
        check(!lease.armed)
    }
    runTest("firmware limit is reported and restoration is idempotent") {
        let device = SpeedDevice()
        let lease = try device.begin(0x1400)
        try lease.update(transact: { request in
            let ack = try device.send(request)
            if request.function == 1 { device.value = 0x0c00 }
            return ack
        }, preset: .half50)
        checkEqual(lease.actualRaw, 0x0c00)
        try lease.finish(transact: device.send)
        try lease.finish(transact: device.send)
        checkEqual(device.writes, 2)
    }
}
