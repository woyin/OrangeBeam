import Foundation

/// Main-queue ATVV state. All deadlines use monotonic seconds.
package struct XiaomiBLELink {
    package enum WriteMode {
        case blocked, acknowledged, unacknowledged

        package static func select(withoutResponse: Bool, withResponse: Bool, writable: Bool) -> Self? {
            if withoutResponse && writable { return .unacknowledged }
            if withResponse { return .acknowledged }
            return withoutResponse ? .blocked : nil
        }
    }

    package enum Command: Equatable { case capabilities, open, close(UInt8) }
    package enum Timeout { case retryCapabilities, disconnect }
    private enum Phase { case idle, connecting, discovering, requesting, ready }
    private var phase = Phase.idle
    private var retries = 0
    private var attempts = 0
    private var phaseDeadline: TimeInterval?
    private var writeDeadline: TimeInterval?
    private var replyDeadline: TimeInterval?
    private var awaitingAck = false
    private var queue: [Command] = []
    package private(set) var opened = false
    private var deviceSessionID: UInt8?
    package private(set) var sessionID: UInt8?

    package init() {}

    package var deadline: TimeInterval? {
        [phaseDeadline, writeDeadline, replyDeadline].compactMap { $0 }.min()
    }

    package mutating func reset() {
        let count = retries
        self = Self()
        retries = count
    }

    package mutating func connect(now: TimeInterval) {
        reset()
        phase = .connecting
        phaseDeadline = now + 10
    }

    package mutating func connected(now: TimeInterval) {
        reset()
        phase = .discovering
        phaseDeadline = now + 10
    }

    package mutating func retryDelay() -> TimeInterval? {
        guard retries < 3 else { return nil }
        defer { retries += 1 }
        return Double(2 << retries)
    }

    package mutating func requestCapabilities() -> Bool {
        guard phase == .discovering else { return false }
        phase = .requesting
        queue.append(.capabilities)
        return true
    }

    package mutating func acceptCapabilities() -> Bool {
        guard phase == .requesting, attempts > 0 else { return false }
        phase = .ready
        retries = 0
        phaseDeadline = nil
        replyDeadline = nil
        queue.removeAll()
        if !awaitingAck { writeDeadline = nil }
        return true
    }

    package mutating func timeout(now: TimeInterval) -> Timeout? {
        guard let deadline, now >= deadline else { return nil }
        guard phaseDeadline.map({ now < $0 }) ?? true,
              writeDeadline.map({ now < $0 }) ?? true,
              !awaitingAck, attempts < 3 else { return .disconnect }
        replyDeadline = nil
        queue.append(.capabilities)
        return .retryCapabilities
    }

    package mutating func nextWrite(mode: WriteMode, now: TimeInterval) -> Command? {
        guard !awaitingAck, !queue.isEmpty else { return nil }
        if mode == .blocked {
            if writeDeadline == nil { writeDeadline = now + 3 }
            return nil
        }
        awaitingAck = mode == .acknowledged
        writeDeadline = awaitingAck ? now + 3 : nil
        let command = queue.removeFirst()
        switch command {
        case .capabilities:
            attempts += 1
            replyDeadline = now + 2
        case .open: opened = true
        case .close: break
        }
        return command
    }

    package mutating func acknowledge(success: Bool) -> Bool {
        guard awaitingAck else { return true }
        awaitingAck = false
        writeDeadline = nil
        if !success {
            phase = .idle
            opened = false
        }
        return success
    }

    package mutating func open() -> Bool {
        guard phase == .ready, !opened, queue.last != .open else { return false }
        queue.append(.open)
        return true
    }

    package mutating func close() -> Bool {
        if queue.last == .open {
            queue.removeLast()
            if queue.isEmpty && !awaitingAck { writeDeadline = nil }
            return true
        }
        guard opened else { return false }
        queue.append(.close(deviceSessionID ?? 0))
        deviceSessionID = nil
        opened = false
        sessionID = nil
        return true
    }

    /// Explicit ATVV START (0x04) can arrive from the remote before macOS
    /// delivers the HID key-down report. Accept it when ready and not closing,
    /// so subsequent openMicrophone() does not interrupt the active stream.
    package mutating func remoteStart(_ id: UInt8?) -> Bool {
        if opened { return start(id) }
        guard phase == .ready, !queue.contains(where: { if case .close = $0 { return true }; return false }) else {
            return false
        }
        opened = true
        deviceSessionID = id
        sessionID = id ?? 0
        return true
    }

    package mutating func start(_ id: UInt8?) -> Bool {
        guard opened else { return false }
        // Audio may precede START. Learn the wire ID for CLOSE without
        // restarting the decoder or changing the delegate’s original ID.
        if deviceSessionID == nil { deviceSessionID = id }
        guard sessionID == nil else { return false }
        sessionID = id ?? 0
        return true
    }

    // STOP carries a reason, not a device session ID. Only attribute it to
    // an active stream. A previous stream's STOP after a new START is ambiguous.
    package mutating func remoteStop() -> UInt8? {
        guard let id = sessionID else { return nil }
        deviceSessionID = nil
        sessionID = nil
        opened = false
        return id
    }
}

// MARK: - BLE recovery policy, persistence and logging redaction

/// Bounded retry budget for an idle BLE scan. The scan window is short and the
/// delay between attempts doubles up to maxDelay, then stops until an explicit
/// trigger resets the budget.
package struct XiaomiBLEScanPolicy: Equatable {
    package var baseDelay: TimeInterval
    package var maxDelay: TimeInterval
    package var maxScans: Int
    package var scanWindow: TimeInterval

    package init(baseDelay: TimeInterval, maxDelay: TimeInterval, maxScans: Int, scanWindow: TimeInterval) {
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
        self.maxScans = maxScans
        self.scanWindow = scanWindow
    }

    package static let standard = XiaomiBLEScanPolicy(
        baseDelay: 5,
        maxDelay: 120,
        maxScans: 8,
        scanWindow: 8
    )
}

package struct XiaomiBLEScanBackoff {
    package let policy: XiaomiBLEScanPolicy
    package private(set) var scans = 0

    package init(policy: XiaomiBLEScanPolicy = .standard) {
        self.policy = policy
    }

    package var isExhausted: Bool { scans >= policy.maxScans }
    package var remaining: Int { max(0, policy.maxScans - scans) }

    package mutating func reset() {
        scans = 0
    }

    /// Reserves one scan attempt. Returns false once the budget is exhausted.
    package mutating func beginScan() -> Bool {
        guard scans < policy.maxScans else { return false }
        scans += 1
        return true
    }

    /// Exponential delay after the just-finished scan failed; nil once the
    /// budget is exhausted and scanning must stay stopped.
    package mutating func delayAfterFailedScan() -> TimeInterval? {
        guard scans < policy.maxScans else { return nil }
        let exponent = max(0, scans - 1)
        let delay = policy.baseDelay * pow(2, Double(exponent))
        return min(policy.maxDelay, delay)
    }
}

/// Persists the last connected remote identifier in its own file, separate
/// from settings.conf, with atomic replacement and owner-only permissions.
package struct XiaomiBLEKnownIDStore {
    package let fileURL: URL?

    package init(fileURL: URL?) {
        self.fileURL = fileURL
    }

    package func load() -> UUID? {
        guard let fileURL,
              let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let size = (attributes[.size] as? NSNumber)?.intValue,
              size > 0, size <= 128,
              let raw = try? String(contentsOf: fileURL, encoding: .utf8)
        else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return UUID(uuidString: trimmed)
    }

    @discardableResult
    package func save(_ identifier: UUID) -> Bool {
        guard let fileURL else { return false }
        do {
            let directory = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = Data((identifier.uuidString + "\n").utf8)
            try data.write(to: fileURL, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: fileURL.path
            )
            return true
        } catch {
            return false
        }
    }

    package func clear() {
        guard let fileURL else { return }
        try? FileManager.default.removeItem(at: fileURL)
    }
}

/// Produces redacted values for logs so BLE identifiers and device names never
/// appear in full.
package enum XiaomiBLELogRedaction {
    package static func identifier(_ identifier: UUID?) -> String {
        guard let identifier else { return "id:none" }
        return "id:…" + String(identifier.uuidString.suffix(4))
    }

    package static func deviceName(_ name: String?) -> String {
        guard let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "name:none"
        }
        return "name:redacted"
    }
}
