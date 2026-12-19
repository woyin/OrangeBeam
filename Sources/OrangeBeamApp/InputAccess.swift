import Carbon
import Foundation
import IOKit.hid
import OrangeBeamCore

/// Read-only preflight for diagnostics; never changes the system's input policy.

/// macOS Secure Input blocks every HID read from this process, regardless of
/// the Input Monitoring permission. The Carbon query is read-only.
func secureInputEnabled() -> Bool {
    IsSecureEventInputEnabled()
}

/// Input Monitoring, needed to open a Spotlight interface and read its reports.
func inputMonitoringGranted() -> Bool {
    IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
}

/// Shows the system prompt the first time; later calls only report state.
@discardableResult
func requestInputMonitoring() -> Bool {
    IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
}

/// Refuses to continue while Secure Input would silently swallow reports.
func ensureInputAvailable() throws {
    if secureInputEnabled() {
        throw MessageError(
            "macOS Secure Input is active; Spotlight diagnostics cannot read reports. "
                + "Unlock this Mac and leave password fields, then retry. "
                + "Input Monitoring permission alone does not resolve this state."
        )
    }
}
