import Foundation
@testable import OrangeBeamAppKit
import OrangeBeamCore

private final class BLETestCancellable: XiaomiBLECancellable {
    private(set) var cancelled = false
    func cancel() { cancelled = true }
}

private final class ManualBLEScheduler: XiaomiBLEScheduling {
    private struct Entry {
        let id: Int
        let deadline: TimeInterval
        let token: BLETestCancellable
        let work: () -> Void
    }

    private var now: TimeInterval = 0
    private var entries: [Entry] = []
    private var nextID = 0
    var pendingCount: Int { entries.count }

    func schedule(after delay: TimeInterval, _ work: @escaping () -> Void) -> XiaomiBLECancellable {
        nextID += 1
        let token = BLETestCancellable()
        entries.append(Entry(id: nextID, deadline: now + max(0, delay), token: token, work: work))
        return token
    }

    func advance(by interval: TimeInterval) {
        advance(to: now + interval)
    }

    func advance(to target: TimeInterval) {
        while true {
            entries.sort { left, right in
                if left.deadline != right.deadline { return left.deadline < right.deadline }
                return left.id < right.id
            }
            guard let first = entries.first, first.deadline <= target else { break }
            entries.removeFirst()
            now = first.deadline
            if !first.token.cancelled { first.work() }
        }
        now = target
    }
}

private final class BLECoordinatorHarness {
    let store: XiaomiBLEKnownIDStore
    let policy: XiaomiBLEScanPolicy
    let scheduler = ManualBLEScheduler()
    var known: [UUID: [XiaomiBLEReconnectCandidate]] = [:]
    var connected: [XiaomiBLEReconnectCandidate] = []
    var scanCount = 0
    var stopScanCount = 0
    var connectOrder: [UUID] = []
    var states: [XiaomiBLEState] = []
    var logs: [String] = []
    var knownLookups: [UUID] = []
    var connectedLookups = 0

    private(set) lazy var coordinator: XiaomiBLEReconnectCoordinator = {
        let actions = XiaomiBLEReconnectActions(
            retrievePeripherals: { [weak self] id in
                guard let self else { return [] }
                self.knownLookups.append(id)
                return self.known[id] ?? []
            },
            retrieveConnectedPeripherals: { [weak self] in
                guard let self else { return [] }
                self.connectedLookups += 1
                return self.connected
            },
            startScan: { [weak self] in self?.scanCount += 1 },
            stopScan: { [weak self] in self?.stopScanCount += 1 },
            setState: { [weak self] state in self?.states.append(state) },
            log: { [weak self] line in self?.logs.append(line) }
        )
        return XiaomiBLEReconnectCoordinator(
            store: store,
            policy: policy,
            scheduler: scheduler,
            actions: actions
        )
    }()

    init(store: XiaomiBLEKnownIDStore, policy: XiaomiBLEScanPolicy = .standard) {
        self.store = store
        self.policy = policy
    }

    func candidate(_ id: UUID, name: String? = nil) -> XiaomiBLEReconnectCandidate {
        XiaomiBLEReconnectCandidate(identifier: id, name: name) { [weak self] in
            self?.connectOrder.append(id)
        }
    }
}

func runXiaomiBluetoothBridgeTests() {
    func tempURL(_ name: String = "xiaomi-ble-known-id.txt") -> (dir: URL, file: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ob-ble-\(UUID().uuidString)", isDirectory: true)
        return (dir, dir.appendingPathComponent(name))
    }

    runTest("xiaomi ble known id persists in separate support file") {
        let temp = tempURL()
        defer { try? FileManager.default.removeItem(at: temp.dir) }
        try FileManager.default.createDirectory(at: temp.dir, withIntermediateDirectories: true)
        let settingsURL = temp.dir.appendingPathComponent("settings.conf")
        let settingsText = "xiaomi.remote.enabled=true\nvoice.enabled=true\n"
        try settingsText.write(to: settingsURL, atomically: true, encoding: .utf8)

        let identifier = UUID()
        let store = XiaomiBLEKnownIDStore(fileURL: temp.file)
        check(store.load() == nil, "empty store must load nil")
        check(store.save(identifier), "known id must save")
        let reloaded = XiaomiBLEKnownIDStore(fileURL: temp.file)
        check(reloaded.load() == identifier, "known id must survive a new store instance")

        let attributes = try FileManager.default.attributesOfItem(atPath: temp.file.path)
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue
        checkEqual(permissions, 0o600)
        let settingsAfter = try String(contentsOf: settingsURL, encoding: .utf8)
        checkEqual(settingsAfter, settingsText)

        try "not-a-uuid".write(to: temp.file, atomically: true, encoding: .utf8)
        check(reloaded.load() == nil, "corrupt file must be ignored")
        check(reloaded.save(identifier), "save must replace corrupt content")
        check(reloaded.load() == identifier, "valid save must be readable again")
        reloaded.clear()
        check(!FileManager.default.fileExists(atPath: temp.file.path), "clear removes the file")
        checkEqual(try String(contentsOf: settingsURL, encoding: .utf8), settingsText)
    }

    runTest("xiaomi ble bridge keeps persisted known id across stop and restart") {
        let temp = tempURL()
        defer { try? FileManager.default.removeItem(at: temp.dir) }
        let identifier = UUID()
        check(XiaomiBLEKnownIDStore(fileURL: temp.file).save(identifier))

        let bridge = XiaomiBluetoothBridge(delegate: nil, knownIDURL: temp.file, log: { _ in })
        check(bridge.knownPeripheralID == identifier, "bridge must load persisted known id")
        bridge.stop()
        check(XiaomiBLEKnownIDStore(fileURL: temp.file).load() == identifier, "stop must not erase saved known id")
        let restarted = XiaomiBluetoothBridge(delegate: nil, knownIDURL: temp.file, log: { _ in })
        check(restarted.knownPeripheralID == identifier, "restarted bridge must reuse saved known id")
    }

    runTest("xiaomi ble reconnect after restart prefers persisted id over scanning") {
        let temp = tempURL()
        defer { try? FileManager.default.removeItem(at: temp.dir) }
        let identifier = UUID()
        check(XiaomiBLEKnownIDStore(fileURL: temp.file).save(identifier))

        let first = BLECoordinatorHarness(store: XiaomiBLEKnownIDStore(fileURL: temp.file))
        first.coordinator.activate()
        first.known[identifier] = [first.candidate(identifier, name: "Xiaomi Remote")]
        first.coordinator.recover(reason: .start)
        checkEqual(first.connectOrder, [identifier])
        checkEqual(first.scanCount, 0)

        let restarted = BLECoordinatorHarness(store: XiaomiBLEKnownIDStore(fileURL: temp.file))
        restarted.coordinator.activate()
        restarted.known[identifier] = [restarted.candidate(identifier, name: "Xiaomi Remote")]
        restarted.coordinator.recover(reason: .start)
        checkEqual(restarted.knownLookups, [identifier])
        checkEqual(restarted.connectOrder, [identifier])
        check(restarted.scanCount == 0, "known id must avoid scanning after restart")
        check(restarted.connectedLookups == 0, "known hit must precede retrieveConnected")
    }

    runTest("xiaomi ble recovery prefers known then connected then short scan") {
        let temp = tempURL()
        defer { try? FileManager.default.removeItem(at: temp.dir) }
        let knownID = UUID()
        let connectedID = UUID()
        check(XiaomiBLEKnownIDStore(fileURL: temp.file).save(knownID))

        let knownMiss = BLECoordinatorHarness(store: XiaomiBLEKnownIDStore(fileURL: temp.file))
        knownMiss.coordinator.activate()
        knownMiss.connected = [knownMiss.candidate(connectedID)]
        knownMiss.coordinator.recover(reason: .start)
        checkEqual(knownMiss.knownLookups, [knownID])
        checkEqual(knownMiss.connectedLookups, 1)
        checkEqual(knownMiss.connectOrder, [connectedID])
        check(knownMiss.scanCount == 0, "connected peripheral must avoid scanning")

        let temp2 = tempURL()
        defer { try? FileManager.default.removeItem(at: temp2.dir) }
        let empty = BLECoordinatorHarness(store: XiaomiBLEKnownIDStore(fileURL: temp2.file))
        empty.coordinator.activate()
        empty.coordinator.recover(reason: .start)
        checkEqual(empty.scanCount, 1)
        checkEqual(empty.states.last, .scanning)
        empty.scheduler.advance(by: XiaomiBLEScanPolicy.standard.scanWindow)
        check(empty.stopScanCount >= 1, "scan window must stop scanning")
        checkEqual(empty.states.last, .reconnecting)
        empty.scheduler.advance(by: 5)
        check(empty.scanCount == 2, "backoff must trigger exactly one next scan")
    }

    runTest("xiaomi ble scan backoff caps 30 minute idle scanning") {
        var backoff = XiaomiBLEScanBackoff(policy: .standard)
        var delays: [TimeInterval] = []
        var attempts = 0
        while backoff.beginScan() {
            attempts += 1
            guard let delay = backoff.delayAfterFailedScan() else { break }
            delays.append(delay)
        }
        checkEqual(attempts, XiaomiBLEScanPolicy.standard.maxScans)
        checkEqual(delays, [5, 10, 20, 40, 80, 120, 120])
        check(backoff.isExhausted)
        check(!backoff.beginScan(), "exhausted budget must refuse new scans")
        check(delays.reduce(0, +) < 600, "backoff schedule must fit well under 30 minutes")

        let temp = tempURL()
        defer { try? FileManager.default.removeItem(at: temp.dir) }
        let harness = BLECoordinatorHarness(store: XiaomiBLEKnownIDStore(fileURL: temp.file))
        harness.coordinator.activate()
        harness.coordinator.recover(reason: .start)
        harness.scheduler.advance(by: 30 * 60)
        checkEqual(harness.scanCount, XiaomiBLEScanPolicy.standard.maxScans)
        check(harness.scanCount <= 8, "30 idle minutes must not keep scanning repeatedly")
        checkEqual(harness.states.last, .failed("未找到小米遥控器"))
        check(harness.scheduler.pendingCount == 0, "exhausted budget must leave no timer")
    }

    runTest("xiaomi ble backoff resets on explicit wake and bluetooth restart") {
        let temp = tempURL()
        defer { try? FileManager.default.removeItem(at: temp.dir) }
        let harness = BLECoordinatorHarness(store: XiaomiBLEKnownIDStore(fileURL: temp.file))
        harness.coordinator.activate()
        harness.coordinator.recover(reason: .start)
        harness.scheduler.advance(by: 30 * 60)
        checkEqual(harness.scanCount, 8)
        checkEqual(harness.states.last, .failed("未找到小米遥控器"))

        harness.coordinator.recover(reason: .explicit)
        check(harness.scanCount == 9, "explicit recovery must reset budget immediately")
        harness.scheduler.advance(by: 30 * 60)
        checkEqual(harness.scanCount, 16)

        harness.coordinator.recover(reason: .wake)
        check(harness.scanCount == 17, "wake must reset scan budget")
        harness.scheduler.advance(by: 30 * 60)
        checkEqual(harness.scanCount, 24)

        harness.coordinator.recover(reason: .bluetoothRestart)
        check(harness.scanCount == 25, "bluetooth restart must reset scan budget")
    }

    runTest("xiaomi ble logs redact identifiers and device names") {
        let identifier = UUID(uuidString: "12345678-1234-1234-1234-123456789ABC")!
        let redacted = XiaomiBLELogRedaction.identifier(identifier)
        check(!redacted.uppercased().contains(identifier.uuidString.uppercased()))
        check(redacted.hasSuffix("9ABC"), "redacted id keeps only a short suffix")
        let redactedName = XiaomiBLELogRedaction.deviceName("Xiaomi Secret Remote")
        check(!redactedName.lowercased().contains("xiaomi"))
        check(!redactedName.contains("Secret"))

        let temp = tempURL()
        defer { try? FileManager.default.removeItem(at: temp.dir) }
        let harness = BLECoordinatorHarness(store: XiaomiBLEKnownIDStore(fileURL: temp.file))
        harness.coordinator.activate()
        harness.coordinator.remember(identifier)
        harness.connected = [harness.candidate(UUID(), name: "Xiaomi Secret Remote")]
        harness.coordinator.recover(reason: .start)
        let joined = harness.logs.joined(separator: "\n")
        check(!joined.uppercased().contains(identifier.uuidString.uppercased()))
        check(!joined.contains("Xiaomi Secret Remote"))
        check(joined.contains("9ABC"), "logs must retain a short redacted suffix")
        check(joined.contains("recover"), "logs must record recovery decisions")

        let stateText = XiaomiBluetoothBridge.redactedStateDescription(.ready(name: "Xiaomi Secret Remote"))
        check(!stateText.contains("Xiaomi Secret Remote"))
        check(stateText.contains("ready"))
    }
}
