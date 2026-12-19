import Foundation

/// One HID++ exchange: send a request, receive the device's reply.
public typealias Transport = (Report) throws -> Report

/// One control's persisted-original reporting state.
public struct UnrestoredEntry: Equatable {
    public var cid: UInt16
    public var reporting: Reporting

    public init(cid: UInt16, reporting: Reporting) {
        self.cid = cid
        self.reporting = reporting
    }
}

/// Controls whose original state a crashed session recorded but did not restore.
public typealias Unrestored = [UnrestoredEntry]

public let TOP_HOLD: UInt16 = 0x00d8
/// Firmware-detected top-button double click ("Switch Highlight").
public let SWITCH_HIGHLIGHT: UInt16 = 0x00df
public let NEXT_HOLD: UInt16 = 0x00da
public let BACK_HOLD: UInt16 = 0x00dc
/// Short press of the page-turn keys. Normally the device sends arrow keys
/// instead; diverting these two only while the classroom countdown is set up
/// turns them into the minute adjustment.
public let NEXT_SHORT: UInt16 = 0x00d9
public let BACK_SHORT: UInt16 = 0x00db
/// The short page keys, in the order the countdown diverts them. They are
/// always taken over together.
public let SHORT_PAGE_KEYS: [UInt16] = [NEXT_SHORT, BACK_SHORT]

/// Bluetooth requests on the tested first-generation unit use slot 1, while
/// unsolicited notifications use the directly connected device address 0xff.
/// Receiver notifications stay scoped to the selected receiver slot.
public func notificationAddress(bluetooth: Bool, receiverSlot: UInt8) -> UInt8 {
    bluetooth ? 0xff : receiverSlot
}

public struct Reporting: Equatable, CustomStringConvertible {
    public var flags: UInt16
    public var mappedTo: UInt16

    public init(flags: UInt16, mappedTo: UInt16) {
        self.flags = flags
        self.mappedTo = mappedTo
    }

    public var description: String {
        "Reporting(flags: \(hex4(flags)), mappedTo: \(hex4(mappedTo)))"
    }

    /// getCidReporting reply: cid, flags low byte, mapped control, flags high byte.
    init(reply: Report, cid: UInt16) throws {
        let payload = reply.payload
        guard payload.count >= 5,
              payload[0] == UInt8(cid >> 8),
              payload[1] == UInt8(cid & 0xff)
        else {
            throw MessageError("Truncated or mismatched reporting reply for control \(hex4(cid))")
        }
        let mapped = UInt16(payload[3]) << 8 | UInt16(payload[4])
        let high: UInt16 = payload.count > 5 ? UInt16(payload[5]) : 0
        self.flags = UInt16(payload[2]) | (high << 8)
        self.mappedTo = mapped == 0 ? cid : mapped
    }
}

/// Controls reported as currently held by a diverted-button notification
/// (REPROG_CONTROLS_V4 event 0). Nil means unrelated traffic; an empty list is
/// an explicit "nothing held" snapshot.
public func activeControls(
    _ report: Report,
    notificationIndex: UInt8,
    feature: UInt8
) -> [UInt16]? {
    guard report.device == notificationIndex,
          report.feature == feature,
          report.softwareId == 0,
          report.function == 0
    else { return nil }
    let payload = report.payload
    guard payload.count >= 8 else { return nil }
    var held: [UInt16] = []
    for offset in stride(from: 0, to: 8, by: 2) {
        let cid = UInt16(payload[offset]) << 8 | UInt16(payload[offset + 1])
        if cid != 0 { held.append(cid) }
    }
    return held
}

/// Nil means unrelated traffic. false is an explicit state snapshot without the
/// top control, never an inference from a gap in mouse movement.
public func topButtonState(
    _ report: Report,
    notificationIndex: UInt8,
    feature: UInt8
) -> Bool? {
    activeControls(report, notificationIndex: notificationIndex, feature: feature)?
        .contains(TOP_HOLD)
}

/// Owns only the temporary divert bit of one previously undiverted control
/// (the top hold by default). Ordinary return paths must call finish to observe
/// restoration errors; deinit attempts the same restoration during unwinding.
public final class TemporaryTopButton {
    private let transport: Transport
    private let index: UInt8
    private let feature: UInt8
    private let cid: UInt16
    private let originalReporting: Reporting
    private var armed: Bool

    private init(
        transport: @escaping Transport,
        index: UInt8,
        feature: UInt8,
        cid: UInt16,
        original: Reporting,
        armed: Bool
    ) {
        self.transport = transport
        self.index = index
        self.feature = feature
        self.cid = cid
        self.originalReporting = original
        self.armed = armed
    }

    public static func start(transport: @escaping Transport, index: UInt8, feature: UInt8) throws -> TemporaryTopButton {
        try startControl(transport: transport, index: index, feature: feature, cid: TOP_HOLD)
    }

    public static func startControl(
        transport: @escaping Transport,
        index: UInt8,
        feature: UInt8,
        cid: UInt16
    ) throws -> TemporaryTopButton {
        try startOrAdopt(transport: transport, index: index, feature: feature, cid: cid, unrestored: nil)
    }

    /// unrestored is this process's own recorded original from an earlier
    /// session whose restoration failed (typically a disconnect). If the device
    /// still shows exactly that state plus the divert bit, the diversion is
    /// adopted without writing. Any other preexisting diversion is refused.
    public static func startOrAdopt(
        transport: @escaping Transport,
        index: UInt8,
        feature: UInt8,
        cid: UInt16,
        unrestored: Reporting?,
        beforeWrite: (Reporting) throws -> Void = { _ in },
        afterRollback: () -> Void = {}
    ) throws -> TemporaryTopButton {
        // Verify the control and its capability before writing anything.
        let countReply = try transport(
            try Report.request(device: index, feature: feature, function: 0, softwareId: 0x0a, payload: [])
        )
        guard let count = countReply.payload.first else {
            throw MessageError("Truncated control count reply")
        }
        if count > 32 {
            throw MessageError("Unexpected Spotlight control count")
        }
        var supported = false
        if count > 0 {
            for position in 0..<count {
                let reply = try transport(
                    try Report.request(
                        device: index,
                        feature: feature,
                        function: 1,
                        softwareId: 0x0a,
                        payload: [position]
                    )
                )
                let payload = reply.payload
                if payload.count < 9 {
                    throw MessageError("Truncated control capability reply")
                }
                if payload[0] == UInt8(cid >> 8) && payload[1] == UInt8(cid & 0xff) {
                    supported = payload[4] & 0x20 != 0
                    break
                }
            }
        }
        if !supported {
            throw MessageError("This device does not report a divertible Spotlight control \(hex4(cid))")
        }
        let original = try Reporting(
            reply: try transport(
                try Report.request(
                    device: index,
                    feature: feature,
                    function: 2,
                    softwareId: 0x0a,
                    payload: [UInt8(cid >> 8), UInt8(cid & 0xff)]
                )
            ),
            cid: cid
        )
        if original.flags & 0x15 != 0 {
            if let previous = unrestored {
                let ours = Reporting(flags: previous.flags | 1, mappedTo: previous.mappedTo)
                if previous.flags & 0x15 == 0 && original == ours {
                    return TemporaryTopButton(
                        transport: transport,
                        index: index,
                        feature: feature,
                        cid: cid,
                        original: previous,
                        armed: true
                    )
                }
            }
            throw MessageError(
                "Control \(hex4(cid)) is already diverted or using raw XY (flags=\(hex4(original.flags))); "
                    + "another client or an unfinished session may own it. No settings changed."
            )
        }
        try beforeWrite(original)
        let lease = TemporaryTopButton(
            transport: transport,
            index: index,
            feature: feature,
            cid: cid,
            original: original,
            armed: true
        )
        var configurationError: Error?
        do {
            try lease.setDivert(true, softwareId: 0x0a)
            let actual = try lease.readReporting(softwareId: 0x0a)
            if actual != Reporting(flags: original.flags | 1, mappedTo: original.mappedTo) {
                throw MessageError("Control \(hex4(cid)) readback mismatch: \(actual.description)")
            }
        } catch let error {
            configurationError = error
        }
        if let error = configurationError {
            var restoreError: Error?
            do {
                try lease.restore()
                afterRollback()
            } catch let error {
                restoreError = error
            }
            if let restoreError = restoreError {
                throw MessageError("\(errorMessage(error)); RESTORE FAILED: \(errorMessage(restoreError))")
            }
            throw MessageError(
                "\(errorMessage(error)); original setting of control \(hex4(cid)) restored and verified"
            )
        }
        return lease
    }

    public var original: Reporting { originalReporting }

    public var control: UInt16 { cid }

    /// Explicit recovery only when a saved pre-session query proves default top
    /// settings. Never called by normal connection or automatic cleanup.
    public static func recoverDefault(
        transport: @escaping Transport,
        index: UInt8,
        feature: UInt8
    ) throws {
        try recoverDefaultControl(transport: transport, index: index, feature: feature, cid: TOP_HOLD)
    }

    /// Same explicit recovery for any control whose documented pre-session
    /// state was flags 0000 and a mapping to itself.
    public static func recoverDefaultControl(
        transport: @escaping Transport,
        index: UInt8,
        feature: UInt8,
        cid: UInt16
    ) throws {
        let current = try Reporting(
            reply: try transport(
                try Report.request(
                    device: index,
                    feature: feature,
                    function: 2,
                    softwareId: 0x0a,
                    payload: [UInt8(cid >> 8), UInt8(cid & 0xff)]
                )
            ),
            cid: cid
        )
        if current.flags & ~UInt16(1) != 0 || current.mappedTo != cid {
            throw MessageError(
                "Recovery refused: control \(hex4(cid)) settings differ from an interrupted default session"
            )
        }
        if current.flags == 0 {
            return
        }
        let lease = TemporaryTopButton(
            transport: transport,
            index: index,
            feature: feature,
            cid: cid,
            original: Reporting(flags: 0, mappedTo: cid),
            armed: true
        )
        try lease.finish()
    }

    private func setDivert(_ enabled: Bool, softwareId: UInt8) throws {
        // DVALID only. PVALID/RVALID are zero; a remap of zero means unchanged.
        let payload: [UInt8] = [
            UInt8(cid >> 8),
            UInt8(cid & 0xff),
            0x02 | (enabled ? 1 : 0),
            0x00,
            0x00,
        ]
        let request = try Report.request(
            device: index,
            feature: feature,
            function: 3,
            softwareId: softwareId,
            payload: payload
        )
        let reply = try transport(request)
        let echoed = reply.payload.count >= payload.count
            && Array(reply.payload.prefix(payload.count)) == payload
        // The tested Spotlight (feature version 3) acknowledges with a zero
        // payload instead of the v2 spec's echo. Neither form proves application;
        // start and restore always follow it with getCidReporting verification.
        if !echoed && reply.payload.contains(where: { $0 != 0 }) {
            throw MessageError("Unexpected setCidReporting acknowledgement")
        }
    }

    private func readReporting(softwareId: UInt8) throws -> Reporting {
        let reply = try transport(
            try Report.request(
                device: index,
                feature: feature,
                function: 2,
                softwareId: softwareId,
                payload: [UInt8(cid >> 8), UInt8(cid & 0xff)]
            )
        )
        return try Reporting(reply: reply, cid: cid)
    }

    private func restore() throws {
        guard armed else { return }
        armed = false
        // A different software ID prevents a delayed enable reply matching cleanup.
        try setDivert(originalReporting.flags & 1 != 0, softwareId: 0x0b)
        let actual = try readReporting(softwareId: 0x0b)
        if actual != originalReporting {
            throw MessageError(
                "Control \(hex4(cid)) restoration readback differs: original=\(originalReporting.description), "
                    + "actual=\(actual.description); unrelated settings were not overwritten"
            )
        }
    }

    public func finish() throws {
        try restore()
    }

    deinit {
        guard armed else { return }
        do {
            try restore()
        } catch let error {
            logStandardError("RESTORE FAILED for Spotlight control \(hex4(cid)): \(errorMessage(error))")
        }
    }
}

/// Replaces the record entries for cids with entries, keeping every other entry.
/// Used when a worker reports a subset of the record: entries the caller cannot
/// account for must never be dropped.
public func mergeRecord(record: inout Unrestored, cids: [UInt16], entries: Unrestored) {
    record.removeAll { cids.contains($0.cid) }
    record.append(contentsOf: entries)
}

/// The crash-recovery record after a session starts: every record this session
/// did not resolve, plus every control it now diverts.
public func startRecord(unresolved: Unrestored, leased: Unrestored) -> Unrestored {
    var items = unresolved.filter { entry in
        !leased.contains(where: { $0.cid == entry.cid })
    }
    items.append(contentsOf: leased)
    return items
}

/// Adopts and immediately restores this process's own leftover diversion of each
/// control in cids, and returns the controls now verified as restored.
public func restoreLeftovers(
    transport: @escaping Transport,
    index: UInt8,
    feature: UInt8,
    cids: [UInt16],
    leftover: (UInt16) -> Reporting?
) -> [UInt16] {
    var restored: [UInt16] = []
    for cid in cids {
        guard let previous = leftover(cid) else { continue }
        do {
            let lease = try TemporaryTopButton.startOrAdopt(
                transport: transport,
                index: index,
                feature: feature,
                cid: cid,
                unrestored: previous
            )
            do {
                try lease.finish()
                logStandardError("RESTORED and verified leftover control \(hex4(cid))")
                restored.append(cid)
            } catch let error {
                logStandardError("LEFTOVER control \(hex4(cid)) restore failed: \(errorMessage(error))")
            }
        } catch let error {
            logStandardError("LEFTOVER control \(hex4(cid)) not adopted: \(errorMessage(error))")
        }
    }
    return restored
}

/// Diverts every control in cids through one transport. A refusal restores the
/// controls this call already diverted, so a half-diverted pair never reaches
/// the caller: either every key answers, or the device keeps its own.
public func leaseControls(
    transport: @escaping Transport,
    index: UInt8,
    feature: UInt8,
    cids: [UInt16],
    leftover: (UInt16) -> Reporting?
) throws -> [TemporaryTopButton] {
    var leases: [TemporaryTopButton] = []
    for cid in cids {
        do {
            let lease = try TemporaryTopButton.startOrAdopt(
                transport: transport,
                index: index,
                feature: feature,
                cid: cid,
                unrestored: leftover(cid)
            )
            leases.append(lease)
        } catch let error {
            var restoreErrors: [String] = []
            for lease in leases {
                let held = lease.control
                do {
                    try lease.finish()
                } catch let restoreError {
                    restoreErrors.append("\(hex4(held)): \(errorMessage(restoreError))")
                }
            }
            leases.removeAll()
            if restoreErrors.isEmpty {
                throw error
            }
            throw MessageError(
                "\(errorMessage(error)); RESTORE FAILED: \(restoreErrors.joined(separator: "; "))"
            )
        }
    }
    return leases
}

/// Leftover diversions persisted between app runs: one "cid flags mapping" line
/// of hex per control. Malformed lines are ignored.
public func formatUnrestored(_ items: Unrestored) -> String {
    items
        .map { String(format: "%04x %04x %04x\n", Int($0.cid), Int($0.reporting.flags), Int($0.reporting.mappedTo)) }
        .joined()
}

/// Parses one hexadecimal UInt16 without a 0x prefix or sign.
func parseHexUInt16(_ text: String) -> UInt16? {
    var digits = text
    if digits.hasPrefix("+") { digits.removeFirst() }
    guard !digits.isEmpty else { return nil }
    var value: UInt32 = 0
    for character in digits {
        guard let scalar = character.unicodeScalars.first,
              let digit = hexDigit(scalar)
        else { return nil }
        value = value << 4 | UInt32(digit)
        if value > 0xffff { return nil }
    }
    return UInt16(value)
}

private func hexDigit(_ scalar: Unicode.Scalar) -> UInt8? {
    switch scalar {
    case "0"..."9": return UInt8(scalar.value - 0x30)
    case "a"..."f": return UInt8(scalar.value - 0x61 + 10)
    case "A"..."F": return UInt8(scalar.value - 0x41 + 10)
    default: return nil
    }
}

public func parseUnrestored(_ text: String) -> Unrestored {
    var items: Unrestored = []
    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
        let fields = line.split(whereSeparator: { $0.isWhitespace })
        guard fields.count == 3,
              let cid = parseHexUInt16(String(fields[0])),
              let flags = parseHexUInt16(String(fields[1])),
              let mappedTo = parseHexUInt16(String(fields[2]))
        else { continue }
        items.append(UnrestoredEntry(cid: cid, reporting: Reporting(flags: flags, mappedTo: mappedTo)))
    }
    return items
}
