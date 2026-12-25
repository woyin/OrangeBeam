import Foundation

public enum BluetoothVoiceStopReason: String {
    case remoteRelease = "remote_release"
    case remoteTimeout = "remote_timeout"
}

public enum ATVVProtocol {
    public static let serviceUUID = "AB5E0001-5A21-4F05-BC7D-AF01F617B664"
    public static let transmitUUID = "AB5E0002-5A21-4F05-BC7D-AF01F617B664"
    public static let audioUUID = "AB5E0003-5A21-4F05-BC7D-AF01F617B664"
    public static let controlUUID = "AB5E0004-5A21-4F05-BC7D-AF01F617B664"
    public static let getCapabilitiesV10 = Data([0x0A, 0x01, 0x00, 0x00, 0x03, 0x03])

    public static func microphoneOpen(version: UInt16, codec: UInt8) -> Data {
        if version >= 0x0100 {
            return Data([0x0C, 0x00])
        }
        return Data([0x0C, 0x00, codec])
    }

    public static func microphoneClose(version: UInt16, sessionID: UInt8) -> Data {
        if version >= 0x0100 {
            return Data([0x0D, sessionID])
        }
        return Data([0x0D])
    }

    public static func microphoneExtend(version: UInt16, sessionID: UInt8) -> Data? {
        guard version >= 0x0100 else { return nil }
        return Data([0x0E, sessionID])
    }

    public static func supportsAudio(sampleRate: Double) -> Bool {
        sampleRate == 16000
    }

    public static func voiceStopReason(for bytes: [UInt8]) -> BluetoothVoiceStopReason {
        if bytes.count >= 2, bytes[1] == 0x08 {
            return .remoteTimeout
        }
        return .remoteRelease
    }
}

public struct ATVVCapabilities: Equatable {
    public let version: UInt16
    public let codecs: UInt8
    public let interaction: UInt8
    public let frameSize: Int
    public let selectedCodec: UInt8
    public let sampleRate: Double

    public init(version: UInt16, codecs: UInt8, interaction: UInt8, frameSize: Int, selectedCodec: UInt8, sampleRate: Double) {
        self.version = version
        self.codecs = codecs
        self.interaction = interaction
        self.frameSize = frameSize
        self.selectedCodec = selectedCodec
        self.sampleRate = sampleRate
    }

    public static func parse(_ data: Data) -> ATVVCapabilities? {
        let bytes = [UInt8](data)
        guard bytes.count >= 3, bytes[0] == 0x0B else { return nil }
        let version = UInt16(bytes[1]) << 8 | UInt16(bytes[2])
        var codecs: UInt8
        var interaction: UInt8

        if version >= 0x0100 {
            guard bytes.count >= 7 else { return nil }
            codecs = bytes[3]
            interaction = bytes[4]
            if codecs == 0, bytes.count >= 9, bytes[4] & 0x03 != 0 {
                codecs = bytes[4]
                interaction = 0x03
            }
        } else {
            guard bytes.count >= 9 else { return nil }
            codecs = bytes[4]
            interaction = 0
        }

        let rawFrameSize = Int(bytes[5]) << 8 | Int(bytes[6])
        let frameSize = rawFrameSize == 0 ? 120 : rawFrameSize
        let selectedCodec: UInt8 = (codecs & 0x02 != 0) ? 0x02 : 0x01
        let sampleRate: Double = selectedCodec == 0x02 ? 16000 : 8000
        return ATVVCapabilities(
            version: version,
            codecs: codecs,
            interaction: interaction,
            frameSize: frameSize,
            selectedCodec: selectedCodec,
            sampleRate: sampleRate
        )
    }
}

public final class IMAADPCMDecoder {
    private static let stepTable: [Int] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31,
        34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143,
        157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658,
        724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024,
        3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
        15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
    ]
    private static let indexTable: [Int] = [-1, -1, -1, -1, 2, 4, 6, 8]

    public private(set) var predictor: Int
    public private(set) var stepIndex: Int
    public var lowNibbleFirst: Bool

    public init() {
        self.predictor = 0
        self.stepIndex = 0
        self.lowNibbleFirst = false
    }

    public func reset(predictor: Int = 0, stepIndex: Int = 0) {
        self.predictor = min(max(predictor, -32768), 32767)
        self.stepIndex = min(max(stepIndex, 0), 88)
    }

    public func decode(_ data: Data) -> [Int16] {
        var output: [Int16] = []
        output.reserveCapacity(data.count * 2)
        for byte in data {
            let high = Int((byte >> 4) & 0x0F)
            let low = Int(byte & 0x0F)
            if lowNibbleFirst {
                output.append(decodeNibble(low))
                output.append(decodeNibble(high))
            } else {
                output.append(decodeNibble(high))
                output.append(decodeNibble(low))
            }
        }
        return output
    }

    private func decodeNibble(_ nibble: Int) -> Int16 {
        let step = Self.stepTable[stepIndex]
        var diff = step >> 3
        if nibble & 4 != 0 { diff += step }
        if nibble & 2 != 0 { diff += step >> 1 }
        if nibble & 1 != 0 { diff += step >> 2 }
        if nibble & 8 != 0 {
            predictor -= diff
        } else {
            predictor += diff
        }
        predictor = min(max(predictor, -32768), 32767)
        stepIndex += Self.indexTable[nibble & 7]
        stepIndex = min(max(stepIndex, 0), 88)
        return Int16(predictor)
    }
}

public enum PCMPostprocessor {
    public static func process(_ input: [Int16], gainDB: Double) -> [Int16] {
        guard !input.isEmpty else { return [] }

        var smoothed = [Int](repeating: 0, count: input.count)
        smoothed[0] = Int(input[0])
        if input.count > 1 {
            smoothed[input.count - 1] = Int(input[input.count - 1])
        }
        if input.count > 2 {
            for i in 1..<(input.count - 1) {
                smoothed[i] = (Int(input[i - 1]) + 2 * Int(input[i]) + Int(input[i + 1])) >> 2
            }
        }

        let clampedGain: Double
        if gainDB.isFinite {
            clampedGain = min(max(gainDB, -24), 24)
        } else {
            clampedGain = 0
        }
        let factor = pow(10.0, clampedGain / 20.0)

        var output: [Int16] = []
        output.reserveCapacity(input.count)
        for value in smoothed {
            let scaled = (Double(value) * factor).rounded()
            let clamped = min(max(scaled, Double(Int16.min)), Double(Int16.max))
            output.append(Int16(clamped))
        }
        return output
    }
}

public struct FrameAccumulator {
    public private(set) var pending: Data

    public init() {
        self.pending = Data()
    }

    public mutating func append(_ data: Data, frameSize: Int) -> [Data] {
        guard frameSize > 0 else { return [] }
        pending.append(data)
        var frames: [Data] = []
        while pending.count >= frameSize {
            let frame = pending.prefix(frameSize)
            frames.append(Data(frame))
            pending.removeFirst(frameSize)
        }
        return frames
    }

    public mutating func reset() {
        pending = Data()
    }
}
