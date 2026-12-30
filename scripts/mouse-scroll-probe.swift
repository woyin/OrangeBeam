import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

private let shottrBundleID = "cc.ffitch.shottr"
private let sampleInterval: TimeInterval = 0.1

private func diagnostic(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

private func runProbe(seconds: Int) -> Int32 {
    guard CGPreflightListenEventAccess(), AXIsProcessTrusted() else {
        diagnostic("需要已有的输入监控和辅助功能权限。诊断未开始。")
        return 1
    }

    let scrollMask = CGEventMask(1) << CGEventType.scrollWheel.rawValue
    guard let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap,
        place: .tailAppendEventTap,
        options: .listenOnly,
        eventsOfInterest: scrollMask,
        callback: { _, type, event, _ in
            if type == .scrollWheel {
                let pid = event.getIntegerValueField(.eventSourceUnixProcessID)
                let phase = event.getIntegerValueField(.scrollWheelEventScrollPhase)
                let momentum = event.getIntegerValueField(.scrollWheelEventMomentumPhase)
                print("scroll pid=\(pid) phase=\(phase) momentum=\(momentum)")
            }
            return Unmanaged.passUnretained(event)
        },
        userInfo: nil
    ), let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
        diagnostic("无法创建只读滚轮事件监听。")
        return 1
    }

    let loop = CFRunLoopGetCurrent()
    CFRunLoopAddSource(loop, source, .defaultMode)
    defer {
        CGEvent.tapEnable(tap: tap, enable: false)
        CFRunLoopRemoveSource(loop, source, .defaultMode)
        CFMachPortInvalidate(tap)
    }

    let shottr = ShottrWindows()
    let deadline = ProcessInfo.processInfo.systemUptime + Double(seconds)
    print("probe started seconds=\(seconds)")
    while true {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { break }
        guard CGEvent.tapIsEnabled(tap: tap) else {
            diagnostic("系统停用了滚轮监听，诊断提前结束。")
            return 1
        }
        shottr.sample()
        let sleep = deadline - ProcessInfo.processInfo.systemUptime
        if sleep > 0 {
            CFRunLoopRunInMode(.defaultMode, min(sampleInterval, sleep), false)
        }
    }
    print("probe finished")
    return 0
}

private final class ShottrWindows {
    private struct Window {
        let element: AXUIElement
        let role: String
    }

    private var pid: pid_t?
    private var application: AXUIElement?
    private var windows: [Window] = []
    private var lastError: AXError?

    func sample() {
        let currentPID = NSRunningApplication.runningApplications(withBundleIdentifier: shottrBundleID)
            .first(where: { !$0.isTerminated })?.processIdentifier
        if currentPID != pid {
            for window in windows {
                print("shottr window=disappeared role=\(window.role)")
            }
            windows = []
            if let pid { print("shottr app=disappeared pid=\(pid)") }
            pid = currentPID
            lastError = nil
            application = currentPID.map { pid in
                print("shottr app=appeared pid=\(pid)")
                let element = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(element, 0.15)
                return element
            }
        }
        guard let application else { return }

        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &value)
        let elements: [AXUIElement]
        switch status {
        case .success:
            guard let list = value as? [AXUIElement] else {
                report(.failure)
                return
            }
            elements = list
        case .noValue:
            elements = []
        default:
            report(status)
            return
        }
        if lastError != nil { print("shottr ax=available") }
        lastError = nil

        for window in windows where !elements.contains(where: { CFEqual($0, window.element) }) {
            print("shottr window=disappeared role=\(window.role)")
        }
        windows = elements.map { element in
            if let window = windows.first(where: { CFEqual($0.element, element) }) { return window }
            let role = Self.role(of: element)
            print("shottr window=appeared role=\(role)")
            return Window(element: element, role: role)
        }
    }

    private func report(_ error: AXError) {
        guard lastError != error else { return }
        lastError = error
        print("shottr ax=unavailable code=\(error.rawValue)")
    }

    private static func role(of window: AXUIElement) -> String {
        AXUIElementSetMessagingTimeout(window, 0.15)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXRoleAttribute as CFString, &value) == .success,
              let role = value as? String else { return "unavailable" }
        switch role {
        case "AXWindow", "AXDialog", "AXSystemDialog", "AXSheet", "AXPopover", "AXUnknown":
            return role
        default:
            return "other"
        }
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.count == 2, arguments[0] == "--observe", let seconds = Int(arguments[1]),
   (1...30).contains(seconds) {
    exit(runProbe(seconds: seconds))
}
diagnostic("用法：mouse-scroll-probe --observe <1–30 秒>。按 Ctrl-C 可提前终止。")
exit(2)
