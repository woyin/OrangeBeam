import Foundation

/// Logitech vendor ID for every device this app claims.
public let LOGITECH_VENDOR: UInt16 = 0x046d
/// Software ID of ordinary requests; 0x0b is reserved for cleanup writes.
public let SOFTWARE_ID: UInt8 = 0x0a

/// Only first-generation Spotlight IDs are eligible for device access.
/// Shared Bolt receiver IDs do not identify a Spotlight and are excluded.
public func isSpotlight(vendor: UInt16, product: UInt16) -> Bool {
    vendor == LOGITECH_VENDOR && (product == 0xc53e || product == 0xb503)
}

public enum ProtocolError: Error, Equatable, CustomStringConvertible {
    case invalidReport
    case invalidFunction
    case invalidSoftwareId
    case payloadTooLong
    case unrelatedResponse
    case device(legacy: Bool, code: UInt8)

    public var description: String {
        switch self {
        case .invalidReport: return "invalidReport"
        case .invalidFunction: return "invalidFunction"
        case .invalidSoftwareId: return "invalidSoftwareId"
        case .payloadTooLong: return "payloadTooLong"
        case .unrelatedResponse: return "unrelatedResponse"
        case let .device(legacy, code): return "device(legacy: \(legacy), code: \(code))"
        }
    }
}

/// A carried error message, used where the reference implementation boxes a
/// free-form error. Callers only ever display these strings.
public struct MessageError: Error, Equatable, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// Message of any thrown value, for composing combined error texts.
public func errorMessage(_ error: Error) -> String {
    if let message = error as? MessageError { return message.message }
    if let described = error as? CustomStringConvertible { return described.description }
    return "\(error)"
}

public func logStandardError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

/// Four lower-case hex digits, the format used by the protocol diagnostics.
public func hex4(_ value: UInt16) -> String {
    String(format: "%04x", Int(value))
}

public enum ResponseKind: Equatable {
    case reply
    case error(legacy: Bool, code: UInt8)
    case unrelated
}

/// One HID++ report. A short report keeps its seven bytes; a long report keeps
/// twenty. The storage is always twenty bytes so payload access never traps.
public struct Report: Equatable {
    private var storage: [UInt8]
    private var length: Int

    private init(storage: [UInt8], length: Int) {
        self.storage = storage
        self.length = length
    }

    /// Incoming buffers include the report ID. Truncated and overlong reports
    /// are rejected.
    public static func parse(_ data: [UInt8]) throws -> Report {
        let valid = (data.count == 7 && data.first == 0x10)
            || (data.count == 20 && data.first == 0x11)
        guard valid else { throw ProtocolError.invalidReport }
        var bytes = [UInt8](repeating: 0, count: 20)
        bytes.replaceSubrange(0..<data.count, with: data)
        return Report(storage: bytes, length: data.count)
    }

    /// Always send long reports: first-generation Bluetooth requires this.
    public static func request(
        device: UInt8,
        feature: UInt8,
        function: UInt8,
        softwareId: UInt8,
        payload: [UInt8] = []
    ) throws -> Report {
        if function > 15 { throw ProtocolError.invalidFunction }
        if softwareId < 1 || softwareId > 15 { throw ProtocolError.invalidSoftwareId }
        if payload.count > 16 { throw ProtocolError.payloadTooLong }
        var bytes = [UInt8](repeating: 0, count: 20)
        bytes[0] = 0x11
        bytes[1] = device
        bytes[2] = feature
        bytes[3] = (function << 4) | softwareId
        bytes.replaceSubrange(4..<(4 + payload.count), with: payload)
        return Report(storage: bytes, length: 20)
    }

    public var bytes: [UInt8] { Array(storage[0..<length]) }
    public var payload: [UInt8] { Array(storage[4..<length]) }
    public var device: UInt8 { storage[1] }
    public var feature: UInt8 { storage[2] }
    public var function: UInt8 { storage[3] >> 4 }
    public var softwareId: UInt8 { storage[3] & 15 }

    /// Distinguish notifications, other applications' replies and matching errors.
    public func responseTo(_ request: Report) -> ResponseKind {
        if device != request.device { return .unrelated }
        if feature == 0x8f || feature == 0xfe {
            if storage[3] == request.feature && storage[4] == request.storage[3] {
                return .error(legacy: feature == 0x8f, code: storage[5])
            }
            return .unrelated
        }
        if feature == request.feature && storage[3] == request.storage[3] {
            return .reply
        }
        return .unrelated
    }
}

public func featureRequest(device: UInt8, code: UInt16) -> Report {
    let high = UInt8(code >> 8)
    let low = UInt8(code & 0xff)
    return try! Report.request(
        device: device,
        feature: 0,
        function: 0,
        softwareId: SOFTWARE_ID,
        payload: [high, low, 0]
    )
}

/// Resolve a feature code through ROOT; index zero means unsupported.
public func featureIndex(reply: Report, request: Report) throws -> UInt8? {
    if request.feature != 0 || request.function != 0 {
        throw ProtocolError.unrelatedResponse
    }
    switch reply.responseTo(request) {
    case .reply:
        let payload = reply.payload
        guard let index = payload.first else { throw ProtocolError.invalidReport }
        return index == 0 ? nil : index
    case let .error(legacy, code):
        throw ProtocolError.device(legacy: legacy, code: code)
    case .unrelated:
        throw ProtocolError.unrelatedResponse
    }
}
