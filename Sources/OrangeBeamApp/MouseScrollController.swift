import AppKit
import CoreGraphics
import CoreVideo
import OrangeBeamCore
import QuartzCore

@MainActor
final class MouseScrollController {
    private var settings = MouseScrollSettings()
    private var motion = MouseScrollMotion()
    private let applicationRules = ScrollApplicationRules()
    private var motionReversed = false
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var displayLink: CVDisplayLink?
    private var frameSignal: DispatchSourceUserDataAdd?
    private var destination: MouseScrollDestination?
    private var flags: CGEventFlags = []

    init() {}

    deinit {
        if let tap { CFMachPortInvalidate(tap) }
        if let displayLink { CVDisplayLinkStop(displayLink) }
        frameSignal?.cancel()
    }

    func apply(_ settings: MouseScrollSettings) {
        if self.settings != settings { cancelMotion() }
        self.settings = settings
        guard settings.reverseVertical || settings.reverseHorizontal || settings.smooth else {
            stop()
            return
        }
        installTap()
        applicationRules.apply(tap == nil ? [:] : settings.exceptions)
    }

    func stop() {
        cancelMotion()
        applicationRules.stop()
        if let tap { CFMachPortInvalidate(tap) }
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        tapSource = nil
        tap = nil
    }

    private func installTap() {
        guard tap == nil, CGPreflightListenEventAccess(), CGPreflightPostEventAccess(),
              let port = CGEvent.tapCreate(
                  tap: .cgAnnotatedSessionEventTap,
                  place: .headInsertEventTap,
                  options: .defaultTap,
                  eventsOfInterest: CGEventMask(1) << CGEventType.scrollWheel.rawValue,
                  callback: { _, type, event, context in
                      guard let context else { return Unmanaged.passUnretained(event) }
                      // This source is attached exclusively to the main run loop.
                      return MainActor.assumeIsolated {
                          Unmanaged<MouseScrollController>.fromOpaque(context)
                              .takeUnretainedValue().handle(type, event: event)
                      }
                  },
                  userInfo: Unmanaged.passUnretained(self).toOpaque()
              ) else { return }
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            CFMachPortInvalidate(port)
            return
        }
        tap = port
        tapSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    private func handle(_ type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let original = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            cancelMotion()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return original
        }
        guard type == .scrollWheel else { return original }
        let pid = Int32(clamping: event.getIntegerValueField(.eventTargetUnixProcessID))
        let source = Int32(clamping: event.getIntegerValueField(.eventSourceUnixProcessID))
        let exceptions = applicationRules.exceptions(sourcePID: source, targetPID: pid)
        let route = MouseScrollRoute(settings: settings, exceptions: exceptions)
        if route.cancelsMotion(reversed: motionReversed) { cancelMotion() }
        guard route.accepts(event) else { return original }

        MouseScrollFilter.reverse(event, vertical: route.reverseVertical, horizontal: route.reverseHorizontal)
        guard route.smooth, let target = MouseScrollDestination(pid: pid, window: MouseScrollDestination.currentWindow()) else {
            cancelMotion()
            return original
        }
        let delta = MouseScrollFilter.pixels(event)
        let x = smoothedMouseScrollPixels(delta.x, step: settings.step, speed: settings.speed)
        let y = smoothedMouseScrollPixels(delta.y, step: settings.step, speed: settings.speed)
        guard x.isFinite, y.isFinite, x != 0 || y != 0,
              settings.duration.isFinite, settings.duration > 0 else { return original }

        if target != destination || flags != event.flags || motionReversed != route.reverses { cancelMotion() }
        destination = target
        flags = event.flags
        motionReversed = route.reverses
        motion.push(x: x, y: y, at: CACurrentMediaTime(), duration: settings.duration)
        guard motion.active, startFrames() else {
            cancelMotion()
            return original
        }
        return nil
    }

    private func startFrames() -> Bool {
        if displayLink != nil { return true }
        var link: CVDisplayLink?
        guard CVDisplayLinkCreateWithActiveCGDisplays(&link) == kCVReturnSuccess,
              let link else { return false }
        let signal = DispatchSource.makeUserDataAddSource(queue: .main)
        signal.setEventHandler { [weak self] in self?.renderFrame() }
        signal.activate()
        guard CVDisplayLinkSetOutputHandler(link, { _, _, _, _, _ in
            signal.add(data: 1)
            return kCVReturnSuccess
        }) == kCVReturnSuccess, CVDisplayLinkStart(link) == kCVReturnSuccess else {
            signal.cancel()
            return false
        }
        frameSignal = signal
        displayLink = link
        return true
    }

    private func renderFrame() {
        guard let destination,
              !MouseScrollRoute(settings: settings, exceptions: applicationRules.exceptions(
                  sourcePID: 0, targetPID: destination.pid
              )).cancelsMotion(reversed: motionReversed),
              let tap, CGEvent.tapIsEnabled(tap: tap),
              CGPreflightPostEventAccess(),
              let location = CGEvent(source: nil)?.location,
              destination.window == MouseScrollDestination.currentWindow() else {
            cancelMotion()
            return
        }
        let delta = motion.tick(at: CACurrentMediaTime())
        if delta.x != 0 || delta.y != 0 {
            guard let event = CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                wheel1: Int32(clamping: delta.y), wheel2: Int32(clamping: delta.x), wheel3: 0
            ) else {
                cancelMotion()
                return
            }
            event.location = location
            event.flags = flags
            MouseScrollFilter.mark(event)
            // Let WindowServer resolve the window and convert screen coordinates.
            // Direct PID delivery can yield an NSEvent with windowNumber == 0.
            event.post(tap: .cgSessionEventTap)
        }
        if !motion.active { cancelMotion() }
    }

    private func cancelMotion() {
        motion.reset()
        motionReversed = false
        destination = nil
        if let displayLink { CVDisplayLinkStop(displayLink) }
        displayLink = nil
        frameSignal?.cancel()
        frameSignal = nil
    }
}

struct MouseScrollRoute {
    let smooth: Bool
    let reverseVertical: Bool
    let reverseHorizontal: Bool
    private let exceptions: ScrollException

    init(settings: MouseScrollSettings, exceptions: ScrollException) {
        self.exceptions = exceptions
        smooth = settings.smooth && !exceptions.contains(.smooth)
        reverseVertical = settings.reverseVertical && !exceptions.contains(.reverse)
        reverseHorizontal = settings.reverseHorizontal && !exceptions.contains(.reverse)
    }

    var reverses: Bool { reverseVertical || reverseHorizontal }

    func accepts(_ event: CGEvent) -> Bool {
        (smooth || reverses) && MouseScrollFilter.accepts(event)
    }

    func cancelsMotion(reversed: Bool) -> Bool {
        exceptions.contains(.smooth) || (reversed && exceptions.contains(.reverse))
    }
}

func smoothedMouseScrollPixels(_ pixels: Double, step: Double, speed: Double) -> Double {
    guard pixels.isFinite, pixels != 0 else { return pixels }
    let magnitude = max(abs(pixels), step) * speed
    return pixels < 0 ? -magnitude : magnitude
}

struct MouseScrollDestination: Equatable {
    let pid: Int32
    let window: Int64

    init?(pid: Int32, window: Int64) {
        guard pid > 0, window > 0 else { return nil }
        self.pid = pid
        self.window = window
    }

    @MainActor static func currentWindow() -> Int64 {
        Int64(NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0))
    }
}
