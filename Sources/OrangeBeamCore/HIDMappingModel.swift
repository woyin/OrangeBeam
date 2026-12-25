import Foundation

public struct HIDUsageMapping: Equatable, Codable {
    public static let sourceKey = "HIDKeyboardModifierMappingSrc"
    public static let destinationKey = "HIDKeyboardModifierMappingDst"

    public let source: UInt64
    public let destination: UInt64

    public init(source: UInt64, destination: UInt64) {
        self.source = source
        self.destination = destination
    }

    public init?(property: [String: NSNumber]) {
        guard let source = property[Self.sourceKey]?.uint64Value,
              let destination = property[Self.destinationKey]?.uint64Value else {
            return nil
        }
        self.source = source
        self.destination = destination
    }

    public var property: [String: NSNumber] {
        [
            Self.sourceKey: NSNumber(value: source),
            Self.destinationKey: NSNumber(value: destination),
        ]
    }
}

public enum XiaomiHIDMappingPolicy {
    public static let vendorID = 0x2717
    public static let productID = 0x32B8
    public static let voiceSource: UInt64 = 0x0000_0007_0000_003E
    public static let fnDestination: UInt64 = 0x0000_00FF_0000_0003
    public static let powerSource: UInt64 = 0x0000_0007_0000_0066
    public static let f20Destination: UInt64 = 0x0000_0007_0000_006F

    // 固定顺序：0x35, 0x80, 0x81, 0x28, 0x4A, 0x4F, 0x50, 0x51, 0x52, 0x65
    public static let neutralizedSources: [UInt64] = [0x35, 0x80, 0x81, 0x28, 0x4A, 0x4F, 0x50, 0x51, 0x52, 0x65].map {
        UInt64(7) << 32 | UInt64($0)
    }

    public static func ownedSources(customMappingEnabled: Bool, voiceMappingEnabled: Bool) -> Set<UInt64> {
        var owned: Set<UInt64> = []
        if voiceMappingEnabled {
            owned.insert(voiceSource)
        }
        if customMappingEnabled {
            owned.formUnion(neutralizedSources)
            owned.insert(powerSource)
        }
        return owned
    }

    public static func desiredMappings(
        existing: [HIDUsageMapping],
        customMappingEnabled: Bool,
        voiceMappingEnabled: Bool,
        voiceKeyMode: VoiceKeyMode,
        functionTapEnabled: Bool
    ) -> [HIDUsageMapping] {
        let owned = ownedSources(customMappingEnabled: customMappingEnabled, voiceMappingEnabled: voiceMappingEnabled)
        var result = existing.filter { !owned.contains($0.source) }

        if voiceMappingEnabled {
            let destination = (functionTapEnabled || voiceKeyMode != .function) ? 0 : fnDestination
            result.append(HIDUsageMapping(source: voiceSource, destination: destination))
        }
        if customMappingEnabled {
            for source in neutralizedSources {
                result.append(HIDUsageMapping(source: source, destination: 0))
            }
            result.append(HIDUsageMapping(source: powerSource, destination: f20Destination))
        }
        return result
    }

    public static func restoring(
        current: [HIDUsageMapping],
        originals: [HIDUsageMapping],
        ownedSources: Set<UInt64>
    ) -> [HIDUsageMapping] {
        var result = current.filter { !ownedSources.contains($0.source) }
        for mapping in originals where ownedSources.contains(mapping.source) {
            result.append(mapping)
        }
        return result
    }
}

public struct XiaomiHIDRecoveryRecord: Codable, Equatable {
    public var bootSession: String
    public var originalsByRegistryID: [String: [HIDUsageMapping]]
    public var ownedSources: [UInt64]?

    public init(
        bootSession: String,
        originalsByRegistryID: [String: [HIDUsageMapping]] = [:],
        ownedSources: [UInt64]? = nil
    ) {
        self.bootSession = bootSession
        self.originalsByRegistryID = originalsByRegistryID
        self.ownedSources = ownedSources
    }
}
