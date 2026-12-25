import Foundation
import OrangeBeamCore

func runHIDMappingModelTests() {
    func usage(_ n: UInt64) -> UInt64 { UInt64(7) << 32 | n }

    runTest("hid_mapping_owned_sources_combinations") {
        let none = XiaomiHIDMappingPolicy.ownedSources(customMappingEnabled: false, voiceMappingEnabled: false)
        check(none.isEmpty, "both disabled -> empty")

        let voiceOnly = XiaomiHIDMappingPolicy.ownedSources(customMappingEnabled: false, voiceMappingEnabled: true)
        checkEqual(voiceOnly, [XiaomiHIDMappingPolicy.voiceSource])

        let customOnly = XiaomiHIDMappingPolicy.ownedSources(customMappingEnabled: true, voiceMappingEnabled: false)
        var expectedCustom = Set(XiaomiHIDMappingPolicy.neutralizedSources)
        expectedCustom.insert(XiaomiHIDMappingPolicy.powerSource)
        checkEqual(customOnly, expectedCustom)

        let both = XiaomiHIDMappingPolicy.ownedSources(customMappingEnabled: true, voiceMappingEnabled: true)
        var expectedBoth = expectedCustom
        expectedBoth.insert(XiaomiHIDMappingPolicy.voiceSource)
        checkEqual(both, expectedBoth)

        let expectedNeutral: [UInt64] = [0x35, 0x80, 0x81, 0x28, 0x4A, 0x4F, 0x50, 0x51, 0x52, 0x65].map { UInt64(7) << 32 | UInt64($0) }
        checkEqual(XiaomiHIDMappingPolicy.neutralizedSources, expectedNeutral)
    }

    runTest("hid_mapping_desired_voice_function") {
        let existing = [HIDUsageMapping(source: usage(0x10), destination: usage(0x20))]
        let result = XiaomiHIDMappingPolicy.desiredMappings(
            existing: existing,
            customMappingEnabled: false,
            voiceMappingEnabled: true,
            voiceKeyMode: .function,
            functionTapEnabled: false
        )
        checkEqual(result, [
            HIDUsageMapping(source: usage(0x10), destination: usage(0x20)),
            HIDUsageMapping(source: XiaomiHIDMappingPolicy.voiceSource, destination: XiaomiHIDMappingPolicy.fnDestination),
        ])
    }

    runTest("hid_mapping_desired_voice_function_with_fn_tap") {
        let result = XiaomiHIDMappingPolicy.desiredMappings(
            existing: [],
            customMappingEnabled: false,
            voiceMappingEnabled: true,
            voiceKeyMode: .function,
            functionTapEnabled: true
        )
        checkEqual(result, [
            HIDUsageMapping(source: XiaomiHIDMappingPolicy.voiceSource, destination: 0),
        ])
    }

    runTest("hid_mapping_desired_voice_non_function_mode") {
        for mode in [VoiceKeyMode.leftCommand, .rightCommand, .leftOption, .rightOption, .custom] {
            let result = XiaomiHIDMappingPolicy.desiredMappings(
                existing: [],
                customMappingEnabled: false,
                voiceMappingEnabled: true,
                voiceKeyMode: mode,
                functionTapEnabled: false
            )
            checkEqual(result, [
                HIDUsageMapping(source: XiaomiHIDMappingPolicy.voiceSource, destination: 0),
            ], "mode \(mode.rawValue) should neutralize voice key")
        }
    }

    runTest("hid_mapping_desired_voice_disabled") {
        let existing = [HIDUsageMapping(source: usage(0x10), destination: usage(0x20))]
        let result = XiaomiHIDMappingPolicy.desiredMappings(
            existing: existing,
            customMappingEnabled: false,
            voiceMappingEnabled: false,
            voiceKeyMode: .function,
            functionTapEnabled: false
        )
        checkEqual(result, existing)
    }

    runTest("hid_mapping_desired_custom_enabled") {
        let existing = [
            HIDUsageMapping(source: XiaomiHIDMappingPolicy.voiceSource, destination: XiaomiHIDMappingPolicy.fnDestination),
            HIDUsageMapping(source: usage(0x10), destination: usage(0x20)),
        ]
        let result = XiaomiHIDMappingPolicy.desiredMappings(
            existing: existing,
            customMappingEnabled: true,
            voiceMappingEnabled: false,
            voiceKeyMode: .function,
            functionTapEnabled: false
        )
        var expected: [HIDUsageMapping] = [
            HIDUsageMapping(source: XiaomiHIDMappingPolicy.voiceSource, destination: XiaomiHIDMappingPolicy.fnDestination),
            HIDUsageMapping(source: usage(0x10), destination: usage(0x20)),
        ]
        for source in XiaomiHIDMappingPolicy.neutralizedSources {
            expected.append(HIDUsageMapping(source: source, destination: 0))
        }
        expected.append(HIDUsageMapping(source: XiaomiHIDMappingPolicy.powerSource, destination: XiaomiHIDMappingPolicy.f20Destination))
        checkEqual(result, expected)
    }

    runTest("hid_mapping_desired_both_enabled") {
        let result = XiaomiHIDMappingPolicy.desiredMappings(
            existing: [],
            customMappingEnabled: true,
            voiceMappingEnabled: true,
            voiceKeyMode: .function,
            functionTapEnabled: false
        )
        var expected: [HIDUsageMapping] = [
            HIDUsageMapping(source: XiaomiHIDMappingPolicy.voiceSource, destination: XiaomiHIDMappingPolicy.fnDestination),
        ]
        for source in XiaomiHIDMappingPolicy.neutralizedSources {
            expected.append(HIDUsageMapping(source: source, destination: 0))
        }
        expected.append(HIDUsageMapping(source: XiaomiHIDMappingPolicy.powerSource, destination: XiaomiHIDMappingPolicy.f20Destination))
        checkEqual(result, expected)
    }

    runTest("hid_mapping_desired_preserves_unrelated_order") {
        let unrelated = [
            HIDUsageMapping(source: usage(0x04), destination: usage(0x05)),
            HIDUsageMapping(source: usage(0x06), destination: usage(0x07)),
        ]
        let existing = [unrelated[0], HIDUsageMapping(source: XiaomiHIDMappingPolicy.voiceSource, destination: 123), unrelated[1]]
        let result = XiaomiHIDMappingPolicy.desiredMappings(
            existing: existing,
            customMappingEnabled: false,
            voiceMappingEnabled: true,
            voiceKeyMode: .function,
            functionTapEnabled: false
        )
        checkEqual(result, unrelated + [
            HIDUsageMapping(source: XiaomiHIDMappingPolicy.voiceSource, destination: XiaomiHIDMappingPolicy.fnDestination),
        ])
    }

    runTest("hid_mapping_restoring") {
        let unrelated = HIDUsageMapping(source: usage(0x10), destination: usage(0x20))
        let originalVoice = HIDUsageMapping(source: XiaomiHIDMappingPolicy.voiceSource, destination: usage(0xAA))
        let originalPower = HIDUsageMapping(source: XiaomiHIDMappingPolicy.powerSource, destination: usage(0xBB))
        let current = [
            HIDUsageMapping(source: XiaomiHIDMappingPolicy.voiceSource, destination: XiaomiHIDMappingPolicy.fnDestination),
            unrelated,
            HIDUsageMapping(source: XiaomiHIDMappingPolicy.powerSource, destination: XiaomiHIDMappingPolicy.f20Destination),
            HIDUsageMapping(source: XiaomiHIDMappingPolicy.neutralizedSources[0], destination: 0),
        ]
        let originals = [originalVoice, originalPower]
        let owned = XiaomiHIDMappingPolicy.ownedSources(customMappingEnabled: true, voiceMappingEnabled: true)
        let result = XiaomiHIDMappingPolicy.restoring(current: current, originals: originals, ownedSources: owned)
        checkEqual(result, [unrelated, originalVoice, originalPower])
    }

    runTest("hid_mapping_restoring_omits_absent_originals") {
        let current = [
            HIDUsageMapping(source: XiaomiHIDMappingPolicy.voiceSource, destination: XiaomiHIDMappingPolicy.fnDestination),
        ]
        let owned = XiaomiHIDMappingPolicy.ownedSources(customMappingEnabled: false, voiceMappingEnabled: true)
        let result = XiaomiHIDMappingPolicy.restoring(current: current, originals: [], ownedSources: owned)
        check(result.isEmpty, "owned source without original should be dropped")
    }

    runTest("hid_mapping_usage_json_roundtrip") {
        let mapping = HIDUsageMapping(source: XiaomiHIDMappingPolicy.voiceSource, destination: XiaomiHIDMappingPolicy.fnDestination)
        let data = try! JSONEncoder().encode(mapping)
        let decoded = try! JSONDecoder().decode(HIDUsageMapping.self, from: data)
        checkEqual(decoded, mapping)

        let property = mapping.property
        checkEqual(property[HIDUsageMapping.sourceKey]?.uint64Value, mapping.source)
        checkEqual(property[HIDUsageMapping.destinationKey]?.uint64Value, mapping.destination)
        checkEqual(HIDUsageMapping(property: property), mapping)
        checkEqual(HIDUsageMapping(property: [HIDUsageMapping.sourceKey: NSNumber(value: 1)]), nil)
    }

    runTest("hid_invalid_property_rejected_without_truncation") {
        for invalid in [NSNumber(value: true), NSNumber(value: -1), NSNumber(value: 1.5)] {
            checkEqual(HIDUsageMapping(property: [HIDUsageMapping.sourceKey: invalid,
                                                 HIDUsageMapping.destinationKey: 0]), nil)
        }
    }

    runTest("hid_recovery_record_roundtrip") {
        let record = XiaomiHIDRecoveryRecord(
            bootSession: "session-1",
            originalsByRegistryID: [
                "registry-1": [
                    HIDUsageMapping(source: XiaomiHIDMappingPolicy.voiceSource, destination: 1),
                    HIDUsageMapping(source: XiaomiHIDMappingPolicy.powerSource, destination: 2),
                ],
                "registry-2": [],
            ]
        )
        let data = try! JSONEncoder().encode(record)
        let decoded = try! JSONDecoder().decode(XiaomiHIDRecoveryRecord.self, from: data)
        checkEqual(decoded, record)
        checkEqual(decoded.bootSession, "session-1")
        checkEqual(decoded.originalsByRegistryID["registry-1"]?.count, 2)
        check(decoded.isValidForRecovery, "legacy record remains readable")
        checkEqual(decoded.sources(for: "registry-2"), [XiaomiHIDMappingPolicy.voiceSource, XiaomiHIDMappingPolicy.powerSource])
        var mixed = decoded
        mixed.setRecovery(for: "registry-2", sources: [XiaomiHIDMappingPolicy.voiceSource], originals: [])
        let saved = try! JSONDecoder().decode(XiaomiHIDRecoveryRecord.self, from: JSONEncoder().encode(mixed))
        check(saved.isValidForRecovery, "per-service record must round-trip")
        checkEqual(saved.sources(for: "registry-2"), [XiaomiHIDMappingPolicy.voiceSource])
        mixed.ownedSources = [123]
        check(!mixed.isValidForRecovery, "unrelated sources cannot be restored")
    }
}
