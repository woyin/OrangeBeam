import Darwin
import Foundation
import IOKit.hid
import IOKit.hidsystem
import OrangeBeamCore

final class XiaomiHIDMappingManager {
    private static let userKeyMappingKey = "UserKeyMapping" as CFString

    private let recoveryURL: URL?
    private let logger: (String) -> Void
    private var applied = false
    private var eventSystemClient: IOHIDEventSystemClient?

    var isApplied: Bool { applied }

    init(recoveryURL: URL?, logger: @escaping (String) -> Void = { logStandardError($0) }) {
        self.recoveryURL = recoveryURL
        self.logger = logger
    }

    func serviceCount() -> Int {
        targetServices().count
    }

    func apply(
        customMappingEnabled: Bool,
        voiceMappingEnabled: Bool,
        voiceKeyMode: VoiceKeyMode,
        functionTapEnabled: Bool
    ) -> Bool {
        let services = targetServices()
        guard !services.isEmpty else {
            logger("HID mapping: no matching services")
            return false
        }
        guard let bootSession = currentBootSession() else {
            logger("HID mapping: boot session unavailable")
            return false
        }

        let owned = XiaomiHIDMappingPolicy.ownedSources(
            customMappingEnabled: customMappingEnabled,
            voiceMappingEnabled: voiceMappingEnabled
        )
        var record = loadRecord() ?? XiaomiHIDRecoveryRecord(bootSession: bootSession)
        if record.bootSession != bootSession {
            record = XiaomiHIDRecoveryRecord(bootSession: bootSession)
        }
        let previouslyOwned = Set(record.ownedSources ?? record.originalsByRegistryID.values.flatMap { $0.map(\.source) })
        let dropped = previouslyOwned.subtracting(owned)

        struct Plan {
            let service: IOHIDServiceClient
            let registryKey: String
            let snapshot: [HIDUsageMapping]
            let original: [HIDUsageMapping]
            let desired: [HIDUsageMapping]
        }

        var plans: [Plan] = []
        for service in services {
            let key = registryKey(service)
            let snapshot = readMappings(service)
            var current = snapshot
            let previousOriginals = record.originalsByRegistryID[key] ?? []
            if !dropped.isEmpty {
                current = XiaomiHIDMappingPolicy.restoring(
                    current: current,
                    originals: previousOriginals,
                    ownedSources: dropped
                )
            }
            let original: [HIDUsageMapping]
            if let existing = record.originalsByRegistryID[key] {
                var kept = existing.filter { owned.contains($0.source) }
                let recorded = Set(kept.map(\.source))
                for source in owned.subtracting(recorded).sorted() {
                    // 之前由本程序接管但缺少原始记录时，不能把当前值当原始值。
                    if previouslyOwned.contains(source) { continue }
                    if let mapping = current.first(where: { $0.source == source }) {
                        kept.append(mapping)
                    }
                }
                original = kept
            } else {
                original = current.filter { owned.contains($0.source) }
            }
            record.originalsByRegistryID[key] = original
            let desired = XiaomiHIDMappingPolicy.desiredMappings(
                existing: current,
                customMappingEnabled: customMappingEnabled,
                voiceMappingEnabled: voiceMappingEnabled,
                voiceKeyMode: voiceKeyMode,
                functionTapEnabled: functionTapEnabled
            )
            plans.append(Plan(
                service: service,
                registryKey: key,
                snapshot: snapshot,
                original: original,
                desired: desired
            ))
        }
        record.ownedSources = owned.sorted()

        guard persist(record) else {
            logger("HID mapping: failed to persist recovery record")
            return false
        }

        var wroteAny = false
        for (index, plan) in plans.enumerated() {
            logger("HID mapping: plan key=\(plan.registryKey) snapshot=\(plan.snapshot.count) original=\(plan.original.count) desired=\(plan.desired.count)")
            if normalized(plan.desired) == normalized(plan.snapshot) { continue }
            if writeMappings(plan.desired, to: plan.service) {
                wroteAny = true
                logger("HID mapping: wrote desired=\(plan.desired.count)")
            } else {
                logger("HID mapping: write failed; rolling back")
                var rollbackFailed = false
                for rollbackIndex in stride(from: index, through: 0, by: -1) {
                    let item = plans[rollbackIndex]
                    if normalized(item.desired) == normalized(item.snapshot) { continue }
                    if !writeMappings(item.snapshot, to: item.service) {
                        rollbackFailed = true
                    }
                }
                if rollbackFailed {
                    _ = persist(record)
                } else {
                    clearRecord()
                }
                applied = false
                return false
            }
        }

        applied = true
        if owned.isEmpty && record.originalsByRegistryID.values.allSatisfy({ $0.isEmpty }) {
            clearRecord()
        }
        logger("HID mapping: applied to \(plans.count) service(s) wrote=\(wroteAny)")
        return true
    }

    func restore() {
        guard var record = loadRecord() else {
            applied = false
            return
        }
        let ownedList = record.ownedSources ?? record.originalsByRegistryID.values.flatMap { $0.map(\.source) }
        let owned = Set(ownedList)
        guard !owned.isEmpty else {
            clearRecord()
            applied = false
            return
        }
        let services = targetServices()
        guard !services.isEmpty else {
            // 设备暂时不在；保留恢复记录，下次连接或启动时再恢复。
            logger("HID mapping: restore deferred (no matching service)")
            applied = false
            return
        }
        var failed = 0
        for service in services {
            let key = registryKey(service)
            guard let originals = record.originalsByRegistryID[key] else { continue }
            let current = readMappings(service)
            let restored = XiaomiHIDMappingPolicy.restoring(
                current: current,
                originals: originals,
                ownedSources: owned
            )
            if writeMappings(restored, to: service) {
                record.originalsByRegistryID.removeValue(forKey: key)
            } else {
                failed += 1
            }
        }
        applied = false
        if record.originalsByRegistryID.isEmpty {
            clearRecord()
            logger("HID mapping: restored all recorded service(s)")
        } else {
            record.ownedSources = Array(owned)
            _ = persist(record)
            logger("HID mapping: restore incomplete failed=\(failed) remaining=\(record.originalsByRegistryID.count)")
        }
    }

    func recoverLeftovers() {
        guard let record = loadRecord() else { return }
        guard let bootSession = currentBootSession() else {
            logger("HID mapping: boot session unavailable; keeping recovery record")
            return
        }
        guard record.bootSession == bootSession else {
            clearRecord()
            return
        }
        let services = targetServices()
        guard !services.isEmpty else { return }
        let owned = Set(record.ownedSources ?? record.originalsByRegistryID.values.flatMap { $0.map(\.source) })
        var remaining = record
        var changed = false
        for service in services {
            let key = registryKey(service)
            guard let originals = remaining.originalsByRegistryID[key] else { continue }
            let current = readMappings(service)
            let restored = XiaomiHIDMappingPolicy.restoring(
                current: current,
                originals: originals,
                ownedSources: owned
            )
            if writeMappings(restored, to: service) {
                remaining.originalsByRegistryID.removeValue(forKey: key)
                changed = true
            } else {
                logger("HID mapping: leftover recovery write failed")
            }
        }
        if changed {
            if remaining.originalsByRegistryID.isEmpty {
                clearRecord()
            } else {
                remaining.ownedSources = Array(owned)
                _ = persist(remaining)
            }
            logger("HID mapping: recovered leftovers")
        }
    }

    // MARK: - Services

    private func registryKey(_ service: IOHIDServiceClient) -> String {
        if let number = IOHIDServiceClientGetRegistryID(service) as? NSNumber {
            return number.stringValue
        }
        return String(describing: IOHIDServiceClientGetRegistryID(service))
    }

    private func targetServices() -> [IOHIDServiceClient] {
        let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
        // 服务客户端依附于事件系统客户端；客户端提前释放会让后续属性访问崩溃。
        eventSystemClient = client
        guard let services = IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient] else { return [] }
        return services.filter { service in
            let vendor = (IOHIDServiceClientCopyProperty(service, kIOHIDVendorIDKey as CFString) as? NSNumber)?.intValue
            let product = (IOHIDServiceClientCopyProperty(service, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue
            return vendor == XiaomiHIDMappingPolicy.vendorID && product == XiaomiHIDMappingPolicy.productID
        }
    }

    private func readMappings(_ service: IOHIDServiceClient) -> [HIDUsageMapping] {
        guard let raw = IOHIDServiceClientCopyProperty(service, Self.userKeyMappingKey) else { return [] }
        guard let array = raw as? [[String: Any]] else { return [] }
        return array.compactMap { entry in
            var property: [String: NSNumber] = [:]
            for (key, value) in entry {
                if let number = value as? NSNumber {
                    property[key] = number
                }
            }
            return HIDUsageMapping(property: property)
        }
    }

    @discardableResult
    private func writeMappings(_ mappings: [HIDUsageMapping], to service: IOHIDServiceClient) -> Bool {
        let array = mappings.map { $0.property } as CFArray
        guard IOHIDServiceClientSetProperty(service, Self.userKeyMappingKey, array) else {
            return false
        }
        let readBack = readMappings(service)
        return normalized(readBack) == normalized(mappings)
    }

    private func normalized(_ mappings: [HIDUsageMapping]) -> [HIDUsageMapping] {
        mappings.sorted { lhs, rhs in
            if lhs.source != rhs.source { return lhs.source < rhs.source }
            return lhs.destination < rhs.destination
        }
    }

    // MARK: - Recovery record

    private func currentBootSession() -> String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        let result = buffer.withUnsafeMutableBufferPointer { pointer -> Int32 in
            sysctlbyname("kern.bootsessionuuid", pointer.baseAddress, &size, nil, 0)
        }
        guard result == 0 else { return nil }
        let value = String(cString: buffer)
        return value.isEmpty ? nil : value
    }

    private func loadRecord() -> XiaomiHIDRecoveryRecord? {
        guard let url = recoveryURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(XiaomiHIDRecoveryRecord.self, from: data)
    }

    @discardableResult
    private func persist(_ record: XiaomiHIDRecoveryRecord) -> Bool {
        guard let url = recoveryURL else { return true }
        do {
            let directory = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(record)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private func clearRecord() {
        guard let url = recoveryURL else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
