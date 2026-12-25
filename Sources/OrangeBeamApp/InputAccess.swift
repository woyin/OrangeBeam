import Carbon
import CoreBluetooth
import Foundation
import IOKit.hid
import OrangeBeamCore

/// Read-only preflight for diagnostics; never changes the system's input policy.

/// macOS Secure Input blocks every HID read from this process, regardless of
/// the Input Monitoring permission. The Carbon query is read-only.
func secureInputEnabled() -> Bool {
    IsSecureEventInputEnabled()
}

/// macOS 27.3 split the old Accessibility permission: ordinary apps that
/// control the Mac now need System & App Protection Override, while the
/// Accessibility pane is reserved for assistive technologies.
var usesSystemAppProtectionOverride: Bool {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    return version.majorVersion > 27 || (version.majorVersion == 27 && version.minorVersion >= 3)
}

var accessibilityPermissionDisplayName: String {
    usesSystemAppProtectionOverride ? "系统与 App 保护" : "辅助功能"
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

/// Bluetooth permission, needed to connect to the Xiaomi remote and receive voice.
func bluetoothGranted() -> Bool {
    CBManager.authorization == .allowedAlways
}

/// Shows the system Bluetooth prompt the first time.
func requestBluetoothPermission() {
    _ = CBCentralManager(delegate: nil, queue: nil)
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
