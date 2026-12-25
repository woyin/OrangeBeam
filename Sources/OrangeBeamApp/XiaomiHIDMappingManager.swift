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

    struct Service {
        let key: String
        let read: () -> [HIDUsageMapping]?
        let write: ([HIDUsageMapping]) -> Bool
    }

    private let services: (() -> [Service])?

    init(recoveryURL: URL?, services: (() -> [Service])? = nil,
         logger: @escaping (String) -> Void = { logStandardError($0) }) {
        self.services = services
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
        guard let previous = loadRecord(for: bootSession) else { return false }
        var transaction = previous
        var committed = previous
        struct Plan {
            let service: Service
            let snapshot: [HIDUsageMapping]
            let desired: [HIDUsageMapping]
        }
        var plans: [Plan] = []
        var seen = Set<String>()
        for service in services {
            let key = service.key
            guard !key.isEmpty, seen.insert(key).inserted, let snapshot = service.read() else {
                logger("HID mapping: invalid service or unreadable snapshot")
                return false
            }
            let old = previous.sources(for: key)
            let originals = previous.originalsByRegistryID[key] ?? []
            let added = owned.subtracting(old)
            let combined = originals + snapshot.filter { added.contains($0.source) }
            transaction.setRecovery(for: key, sources: old.union(owned), originals: combined)
            committed.setRecovery(for: key, sources: owned, originals: combined)
            let current = XiaomiHIDMappingPolicy.restoring(
                current: snapshot, originals: originals, ownedSources: old.subtracting(owned)
            )
            let desired = XiaomiHIDMappingPolicy.desiredMappings(
                existing: current,
                customMappingEnabled: customMappingEnabled,
                voiceMappingEnabled: voiceMappingEnabled,
                voiceKeyMode: voiceKeyMode,
                functionTapEnabled: functionTapEnabled
            )
            if normalized(desired) != normalized(snapshot) {
                plans.append(Plan(service: service, snapshot: snapshot, desired: desired))
            }
        }

        guard persist(transaction) else {
            logger("HID mapping: failed to persist recovery record")
            return false
        }
        for (index, plan) in plans.enumerated() {
            if writeMappings(plan.desired, to: plan.service) { continue }
            logger("HID mapping: write failed; rolling back")
            var remaining = previous
            // 写入可能已生效但回读失败，当前服务也要回滚。
            for item in plans[...index].reversed() {
                if !writeMappings(item.snapshot, to: item.service) {
                    let key = item.service.key
                    remaining.setRecovery(for: key, sources: transaction.sources(for: key),
                                          originals: transaction.originalsByRegistryID[key] ?? [])
                }
            }
            finish(remaining)
            applied = false
            return false
        }
        applied = finish(committed)
        return applied
    }

    func restore() {
        applied = false
        recoverLeftovers()
    }

    func recoverLeftovers() {
        guard let boot = currentBootSession() else {
            logger("HID mapping: recovery skipped: boot session unavailable")
            return
        }
        guard var record = loadRecord(for: boot), !record.originalsByRegistryID.isEmpty else { return }
        var changed = false
        for service in targetServices() {
            let key = service.key
            guard let originals = record.originalsByRegistryID[key] else { continue }
            guard let current = service.read() else {
                logger("HID mapping: recovery skipped service: unreadable snapshot")
                continue
            }
            let restored = XiaomiHIDMappingPolicy.restoring(
                current: current, originals: originals, ownedSources: record.sources(for: key)
            )
            if normalized(restored) == normalized(current) || writeMappings(restored, to: service) {
                record.setRecovery(for: key, sources: [], originals: [])
                changed = true
            } else {
                logger("HID mapping: recovery write failed for service")
            }
        }
        if changed { finish(record) }
    }

    // MARK: - Services

    private func registryKey(_ service: IOHIDServiceClient) -> String {
        if let number = IOHIDServiceClientGetRegistryID(service) as? NSNumber {
            return number.stringValue
        }
        return ""
    }

    private func targetServices() -> [Service] {
        if let services { return services() }
        let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
        // 服务客户端依附于事件系统客户端；客户端提前释放会让后续属性访问崩溃。
        eventSystemClient = client
        guard let services = IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient] else { return [] }
        return services.filter { service in
            let vendor = (IOHIDServiceClientCopyProperty(service, kIOHIDVendorIDKey as CFString) as? NSNumber)?.intValue
            let product = (IOHIDServiceClientCopyProperty(service, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue
            return vendor == XiaomiHIDMappingPolicy.vendorID && product == XiaomiHIDMappingPolicy.productID
        }.map { service in
            Service(key: registryKey(service), read: { Self.readMappings(service) }, write: { mappings in
                IOHIDServiceClientSetProperty(service, Self.userKeyMappingKey, mappings.map { $0.property } as CFArray)
            })
        }
    }

    static func decodeMappings(_ raw: Any) -> [HIDUsageMapping]? {
        guard let array = raw as? [[String: Any]] else { return nil }
        var mappings: [HIDUsageMapping] = []
        for entry in array {
            guard let source = entry[HIDUsageMapping.sourceKey] as? NSNumber,
                  let destination = entry[HIDUsageMapping.destinationKey] as? NSNumber,
                  let mapping = HIDUsageMapping(property: [HIDUsageMapping.sourceKey: source,
                                                           HIDUsageMapping.destinationKey: destination]) else { return nil }
            mappings.append(mapping)
        }
        return mappings
    }

    private static func readMappings(_ service: IOHIDServiceClient) -> [HIDUsageMapping]? {
        // 未设置 UserKeyMapping 时系统返回 nil。
        guard let raw = IOHIDServiceClientCopyProperty(service, Self.userKeyMappingKey) else { return [] }
        return decodeMappings(raw)
    }

    @discardableResult
    private func writeMappings(_ mappings: [HIDUsageMapping], to service: Service) -> Bool {
        guard service.write(mappings), let readBack = service.read() else { return false }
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

    private func loadRecord(for boot: String) -> XiaomiHIDRecoveryRecord? {
        guard let url = recoveryURL else {
            logger("HID mapping: cannot load recovery record: no storage location")
            return nil
        }
        var record = XiaomiHIDRecoveryRecord(bootSession: boot)
        do {
            let data = try Data(contentsOf: url)
            record = try JSONDecoder().decode(XiaomiHIDRecoveryRecord.self, from: data)
            guard record.isValidForRecovery else {
                logger("HID mapping: recovery record rejected: failed validation")
                return nil
            }
            if record.bootSession == boot { return record }
            // 重启后注册表 ID 可能被复用。
            try FileManager.default.removeItem(at: url)
            record = XiaomiHIDRecoveryRecord(bootSession: boot)
        } catch CocoaError.fileReadNoSuchFile {
            // 首次接管。
        } catch {
            logger("HID mapping: cannot load recovery record: \(Self.reason(for: error))")
            return nil
        }
        return record
    }

    /// 仅保留错误域与错误码，避免把文件路径等敏感信息写进日志。
    private static func reason(for error: Error) -> String {
        let nsError = error as NSError
        return "\(nsError.domain) \(nsError.code)"
    }

    @discardableResult
    private func finish(_ record: XiaomiHIDRecoveryRecord) -> Bool {
        if record.originalsByRegistryID.isEmpty, let url = recoveryURL {
            do {
                try FileManager.default.removeItem(at: url)
                return true
            } catch {
                logger("HID mapping: cannot clear recovery record: \(Self.reason(for: error))")
                return false
            }
        }
        return persist(record)
    }

    @discardableResult
    private func persist(_ record: XiaomiHIDRecoveryRecord) -> Bool {
        guard let url = recoveryURL else {
            logger("HID mapping: cannot persist recovery record: no storage location")
            return false
        }
        do {
            let directory = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(record)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            logger("HID mapping: cannot persist recovery record: \(Self.reason(for: error))")
            return false
        }
    }
}
