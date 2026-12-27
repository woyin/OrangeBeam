import Foundation
import OrangeBeamCore

let helpText = """
orange-beam — Orange Beam (橙现), a macOS companion for the Logitech Spotlight

USAGE:
  orange-beam app
  orange-beam demo [spotlight|laser] [SECONDS]
  orange-beam render-fixtures DIRECTORY
  orange-beam check-resources
  orange-beam list
  orange-beam probe DEVICE [INDEX]
  orange-beam inspect DEVICE [INDEX]
  orange-beam capture DEVICE [SECONDS]
  orange-beam watch-top DEVICE [SECONDS] [INDEX]
  orange-beam watch-controls DEVICE [SECONDS] [INDEX]
  orange-beam watch-page-keys DEVICE [SECONDS] [INDEX]
  orange-beam vibrate DEVICE [INTENSITY] [LENGTH] [INDEX]
  orange-beam test-speed DEVICE PERCENT [SECONDS] [INDEX]
  orange-beam recover-top-default DEVICE [INDEX]
  orange-beam recover-controls-default DEVICE [INDEX]

DEVICE is an interface number from 'list', not a receiver slot.
INDEX is the HID++ receiver slot (default 1, allowed 1..6).
SECONDS defaults to 15 (allowed 1..300).

list: enumerate only, without opening devices.
probe: query feature availability; does not configure or remap the device.
inspect: read battery, pointer speed and control mappings; does not change device settings.
capture: read raw input from one Spotlight interface; does not write reports.
watch-top: temporarily enable top-hold notifications, then restore and verify.
It ends after one press/release cycle, a signal, or SECONDS (default 30).
Raw XY, persistent settings, mappings and other controls are not modified.
watch-controls: temporarily divert top hold (00d8), double click (00df), next
hold (00da) and back hold (00dc); log decoded events for SECONDS (default 60),
then restore and verify each control. Short presses (00d9/00db) stay native.
watch-page-keys: temporarily divert only the short page keys (00d9/00db), log
decoded press/release events and any keyboard report (ID 01) for SECONDS
(default 60), then restore and verify. A KEYBOARD line means the device still
sends arrow keys, so a slide would also turn. Nothing else is diverted.
TAKEOVER ms= and RELEASE ms= report how long each side took; a long press
followed at once by a short press may still turn one slide above ~300 ms.
vibrate: send one PRESENTER_CONTROL vibration (INTENSITY 0..255, default 128;
LENGTH 0..10, default 0). No device settings are changed.
test-speed: temporarily set POINTER_SPEED (0x2205) to PERCENT (10..150) of the
device's current value, print the readback, hold for SECONDS (default 10,
allowed 1..300), then restore the original value and verify it. Ctrl-C ends
the hold early and still restores the original value.
recover-top-default: recover an interrupted session only when its saved original
top flags were 0000, mapping 00d8, and other device-control apps are stopped.
On macOS, unlock the desktop and leave password fields before diagnostics.
recover-controls-default: the same explicit recovery for 00d8, 00df, 00da,
00dc, 00d9 and 00db, each accepted only if its documented original was 0000
mapped to itself.
Secure Input blocks diagnostics; capture stops if it becomes active.
Interface numbers can change after reconnecting. Run list again first.
For probe choose a vendor usage page (usually ff00); for capture also try
the mouse/keyboard interface. Spotlight 2 is not supported in this prototype.
"""

enum Command: Equatable {
    case app
    case checkResources
    case renderQa(directory: String)
    case demo(effect: Effect, seconds: UInt64)
    case help
    case list
    case probe(device: Int, index: UInt8)
    case inspect(device: Int, index: UInt8)
    case recoverTop(device: Int, index: UInt8)
    case recoverControls(device: Int, index: UInt8)
    case capture(device: Int, seconds: UInt64)
    case watchTop(device: Int, seconds: UInt64, index: UInt8)
    case watchControls(device: Int, seconds: UInt64, index: UInt8)
    case watchPageKeys(device: Int, seconds: UInt64, index: UInt8)
    case vibrate(device: Int, intensity: UInt8, length: UInt8, index: UInt8)
    case testSpeed(device: Int, percent: Int, seconds: UInt64, index: UInt8)

    /// Interface number from `list` that the command operates on. Read access
    /// needs the Input Monitoring permission and breaks under Secure Input.
    var device: Int? {
        switch self {
        case let .probe(device, _),
             let .inspect(device, _),
             let .capture(device, _),
             let .watchTop(device, _, _),
             let .watchControls(device, _, _),
             let .watchPageKeys(device, _, _),
             let .vibrate(device, _, _, _),
             let .testSpeed(device, _, _, _),
             let .recoverTop(device, _),
             let .recoverControls(device, _):
            return device
        case .app, .checkResources, .renderQa, .demo, .help, .list:
            return nil
        }
    }

    /// Commands that call the device's HID++ feature API instead of leaving
    /// navigation to the system, so they need the vendor-defined interface.
    var needsVendorInterface: Bool {
        switch self {
        case .probe, .inspect, .watchTop, .watchControls, .watchPageKeys,
             .vibrate, .testSpeed, .recoverTop, .recoverControls:
            return true
        case .app, .checkResources, .renderQa, .demo, .help, .list, .capture:
            return false
        }
    }
}

private func invalidArguments() -> MessageError {
    MessageError("Invalid arguments. Run orange-beam --help")
}

private func parseDevice(_ text: String) throws -> Int {
    guard let value = Int(text), value >= 0 else {
        throw MessageError("Invalid DEVICE '\(text)': expected an interface number from list")
    }
    return value
}

private func parseIndex(_ text: String) throws -> UInt8 {
    guard let value = UInt8(text), (1...6).contains(value) else {
        throw MessageError("INDEX must be 1..6")
    }
    return value
}

private func parseSeconds(_ text: String) throws -> UInt64 {
    guard let value = UInt64(text), (1...300).contains(value) else {
        throw MessageError("SECONDS must be 1..300")
    }
    return value
}

func parseArguments(_ args: [String]) throws -> Command {
    guard let name = args.first else { return .app }
    switch name {
    case "app":
        guard args.count == 1 else { throw invalidArguments() }
        return .app
    case "render-fixtures":
        guard args.count == 2 else { throw invalidArguments() }
        return .renderQa(directory: args[1])
    case "check-resources":
        guard args.count == 1 else { throw invalidArguments() }
        return .checkResources
    case "demo":
        guard args.count <= 3 else { throw invalidArguments() }
        let effectName = args.count >= 2 ? args[1] : "spotlight"
        let effect: Effect
        switch effectName {
        case "spotlight": effect = .spotlight
        case "laser": effect = .laser
        default: throw MessageError("Demo effect must be spotlight or laser")
        }
        var seconds: UInt64 = 10
        if args.count == 3 {
            guard let value = UInt64(args[2]), (1...300).contains(value) else {
                throw MessageError("SECONDS must be 1..300")
            }
            seconds = value
        }
        return .demo(effect: effect, seconds: seconds)
    case "--help", "-h", "help":
        guard args.count == 1 else { throw invalidArguments() }
        return .help
    case "list":
        guard args.count == 1 else { throw invalidArguments() }
        return .list
    case "probe", "inspect", "recover-top-default", "recover-controls-default":
        guard (2...3).contains(args.count) else { throw invalidArguments() }
        let device = try parseDevice(args[1])
        let index = args.count == 3 ? try parseIndex(args[2]) : 1
        switch name {
        case "probe": return .probe(device: device, index: index)
        case "inspect": return .inspect(device: device, index: index)
        case "recover-top-default": return .recoverTop(device: device, index: index)
        default: return .recoverControls(device: device, index: index)
        }
    case "vibrate":
        guard (2...5).contains(args.count) else { throw invalidArguments() }
        let device = try parseDevice(args[1])
        var intensity: UInt8 = 128
        if args.count >= 3 {
            guard let value = UInt8(args[2]) else { throw MessageError("INTENSITY must be 0..255") }
            intensity = value
        }
        var length: UInt8 = 0
        if args.count >= 4 {
            guard let value = UInt8(args[3]), value <= 10 else {
                throw MessageError("LENGTH must be 0..10")
            }
            length = value
        }
        let index = args.count >= 5 ? try parseIndex(args[4]) : 1
        return .vibrate(device: device, intensity: intensity, length: length, index: index)
    case "capture", "watch-top", "watch-controls", "watch-page-keys":
        let maxCount = name == "capture" ? 3 : 4
        guard (2...maxCount).contains(args.count) else { throw invalidArguments() }
        let device = try parseDevice(args[1])
        let defaultSeconds: UInt64
        switch name {
        case "watch-top": defaultSeconds = 30
        case "watch-controls", "watch-page-keys": defaultSeconds = 60
        default: defaultSeconds = 15
        }
        let seconds = args.count >= 3 ? try parseSeconds(args[2]) : defaultSeconds
        guard name != "capture" else { return .capture(device: device, seconds: seconds) }
        let index = args.count >= 4 ? try parseIndex(args[3]) : 1
        switch name {
        case "watch-top": return .watchTop(device: device, seconds: seconds, index: index)
        case "watch-controls": return .watchControls(device: device, seconds: seconds, index: index)
        default: return .watchPageKeys(device: device, seconds: seconds, index: index)
        }
    case "test-speed":
        guard (3...5).contains(args.count) else { throw invalidArguments() }
        let device = try parseDevice(args[1])
        guard let percent = Int(args[2]), (MIN_SPEED_PERCENT...MAX_SPEED_PERCENT).contains(percent) else {
            throw MessageError("PERCENT must be 10..150")
        }
        let seconds = args.count >= 4 ? try parseSeconds(args[3]) : 10
        let index = args.count >= 5 ? try parseIndex(args[4]) : 1
        return .testSpeed(device: device, percent: percent, seconds: seconds, index: index)
    default:
        throw invalidArguments()
    }
}

/// Native app entry point: menu bar app or the remote-free demo.
func launchApplication(demo: (effect: Effect, seconds: UInt64)?) throws {
    try AppController.run(demo: demo)
}

func execute(_ command: Command) throws {
    switch command {
    case .help:
        print(helpText, terminator: "")
        return
    case .app:
        try launchApplication(demo: nil)
        return
    case let .demo(effect, seconds):
        try launchApplication(demo: (effect, seconds))
        return
    case let .renderQa(directory):
        try runRenderFixtures(directory: URL(fileURLWithPath: directory))
        return
    case .checkResources:
        let results = try AppResources.validateRequiredResources()
        for result in results {
            print("RESOURCE \(result.name) \(result.url.path)")
        }
        let root = Bundle.main.resourceURL?.path ?? "main bundle"
        print("PASS resources: \(results.count) files inside \(root)")
        return
    default:
        break
    }

    if command.device != nil {
        try ensureInputAvailable()
    }
    // Diagnostic writes and the app must not lease the same settings concurrently.
    var lock: InstanceLock?
    switch command {
    case .testSpeed, .watchTop, .watchControls, .watchPageKeys, .recoverTop, .recoverControls:
        guard let directory = AppStorage.supportDir("Orange Beam"),
              let acquired = try InstanceLock.acquire(directory.appendingPathComponent("instance.lock")) else {
            throw MessageError("Quit Orange Beam and any active configuration diagnostic before changing device settings.")
        }
        lock = acquired
    default: break
    }
    defer { lock?.release() }
    let interfaces = try enumerateSpotlightInterfaces()
    if command == .list {
        list(interfaces)
        return
    }
    guard let number = command.device else { return }
    guard number >= 0, number < interfaces.count else {
        throw MessageError("No such Spotlight interface. Connect the device and run list again.")
    }
    let info = interfaces[number]
    if command.needsVendorInterface && info.usagePage < 0xff00 {
        throw MessageError(
            "probe/inspect/watch-top/watch-controls/watch-page-keys/vibrate/test-speed requires a vendor-defined HID interface; choose its DEVICE number from list"
        )
    }

    let session = try HIDDeviceSession(device: info.device)
    defer { session.close() }
    let bluetooth = info.isBluetooth
    let address = { (index: UInt8) in notificationAddress(bluetooth: bluetooth, receiverSlot: index) }
    switch command {
    case let .probe(_, index):
        try probe(session, index: index)
    case let .inspect(_, index):
        try inspect(session, index: index)
    case let .capture(_, seconds):
        try capture(session, seconds: seconds)
    case let .watchTop(_, seconds, index):
        try watchTop(session, index: index, notificationIndex: address(index), seconds: seconds)
    case let .watchControls(_, seconds, index):
        try watchControls(session, index: index, notificationIndex: address(index), seconds: seconds)
    case let .watchPageKeys(_, seconds, index):
        try watchPageKeys(session, index: index, notificationIndex: address(index), seconds: seconds)
    case let .vibrate(_, intensity, length, index):
        try vibrate(session, index: index, intensity: intensity, length: length)
    case let .testSpeed(_, percent, seconds, index):
        try testSpeed(session, index: index, percent: percent, seconds: seconds)
    case let .recoverTop(_, index):
        try recoverTop(session, index: index)
    case let .recoverControls(_, index):
        try recoverControls(session, index: index)
    default:
        break
    }
}

public func runMain() -> Int32 {
    do {
        let command = try parseArguments(Array(CommandLine.arguments.dropFirst()))
        try execute(command)
        return 0
    } catch let error {
        logStandardError("orange-beam: \(errorMessage(error))")
        return 1
    }
}
