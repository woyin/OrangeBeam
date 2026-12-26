import AppKit
import CoreGraphics
import Foundation
@testable import OrangeBeamAppKit
import OrangeBeamCore

/// Records the capture calls the overlay controller makes without touching
/// ScreenCaptureKit, while mirroring real start()'s display-switch stop.
private final class OverlayCaptureRecorder: ScreenCaptureControlling {
    struct Start: Equatable {
        let displayID: UInt32
        let width: Int
        let height: Int
    }

    var starts: [Start] = []
    var stopCount = 0
    var hasFrame = false
    var error: String?
    private var currentDisplayID: UInt32?

    func start(displayID: UInt32, width: Int, height: Int) {
        starts.append(Start(displayID: displayID, width: width, height: height))
        if let currentDisplayID, currentDisplayID != displayID {
            // ScreenCapture.start() calls stop() before switching displays.
            stopCount += 1
            hasFrame = false
        }
        currentDisplayID = displayID
    }

    func stop() {
        stopCount += 1
        currentDisplayID = nil
        hasFrame = false
    }

    func clearError() {
        error = nil
    }

    func tile(
        center: CGPoint,
        radius: CGFloat,
        zoom: CGFloat,
        scale: CGFloat,
        viewSize: CGSize
    ) -> (sequence: UInt64, pointRect: CGRect, image: CGImage)? {
        nil
    }
}

private func activeState(_ effect: Effect) -> Presentation {
    var state = Presentation(effect: effect)
    state.preview(0, seconds: 100)
    return state
}

private func screenCenter(_ screen: NSScreen) -> CGPoint {
    CGPoint(x: screen.frame.midX, y: screen.frame.midY)
}

/// Lifecycle regression checks for OverlayWindowController's capture driver.
func runOverlayLifecycleTests() {
    let screens = NSScreen.screens
    guard let firstScreen = screens.first else {
        check(false, "overlay lifecycle tests need at least one display")
        return
    }
    let pointer = screenCenter(firstScreen)

    runTest("overlay spotlight never stops idle capture") {
        let controller = OverlayWindowController()
        let capture = OverlayCaptureRecorder()
        let spotlight = activeState(.spotlight)
        for _ in 0..<5 {
            controller.render(pointer: pointer, state: spotlight, now: 1, capture: capture)
        }
        check(capture.stopCount == 0, "spotlight repeated stop calls: \(capture.stopCount)")
        controller.retire()
    }

    runTest("overlay leaving magnify stops capture once") {
        let controller = OverlayWindowController()
        let capture = OverlayCaptureRecorder()
        let magnify = activeState(.magnify)
        controller.render(pointer: pointer, state: magnify, now: 1, capture: capture)
        check(capture.starts.count == 1, "magnify should start capture: \(capture.starts.count)")
        check(capture.stopCount == 0, "magnify startup should not stop: \(capture.stopCount)")
        let spotlight = activeState(.spotlight)
        for _ in 0..<5 {
            controller.render(pointer: pointer, state: spotlight, now: 1, capture: capture)
        }
        check(capture.stopCount == 1, "switching to spotlight should stop once: \(capture.stopCount)")
        controller.retire()
    }

    runTest("overlay startup cancel stops capture once") {
        let controller = OverlayWindowController()
        let capture = OverlayCaptureRecorder()
        var magnify = activeState(.magnify)
        controller.render(pointer: pointer, state: magnify, now: 1, capture: capture)
        check(capture.starts.count == 1, "startup should request capture: \(capture.starts.count)")
        check(!capture.hasFrame, "startup fixture has no frame yet")
        magnify.hide()
        for _ in 0..<5 {
            controller.render(pointer: pointer, state: magnify, now: 1, capture: capture)
        }
        check(capture.stopCount == 1, "startup cancel should stop once: \(capture.stopCount)")
        controller.retire()
    }

    runTest("overlay permission loss stops in-flight capture once and regrant restarts") {
        let controller = OverlayWindowController()
        let capture = OverlayCaptureRecorder()
        let magnify = activeState(.magnify)
        for _ in 0..<3 {
            controller.render(
                pointer: pointer,
                state: magnify,
                now: 1,
                capture: capture,
                captureAllowed: false
            )
        }
        check(capture.starts.count == 0, "denied permission should not start: \(capture.starts.count)")
        check(capture.stopCount == 0, "denied permission should not stop: \(capture.stopCount)")

        controller.render(pointer: pointer, state: magnify, now: 1, capture: capture)
        check(capture.starts.count == 1, "granted permission should start: \(capture.starts.count)")
        check(capture.stopCount == 0, "grant should not stop: \(capture.stopCount)")

        for _ in 0..<5 {
            controller.render(
                pointer: pointer,
                state: magnify,
                now: 1,
                capture: capture,
                captureAllowed: false
            )
        }
        check(capture.stopCount == 1, "permission loss should stop in-flight capture once: \(capture.stopCount)")

        controller.render(pointer: pointer, state: magnify, now: 1, capture: capture)
        check(capture.starts.count == 2, "permission regain should restart: \(capture.starts.count)")
        check(capture.stopCount == 1, "restart should not add stops: \(capture.stopCount)")
        controller.retire()
    }

    runTest("overlay close stops once and reopen restarts capture") {
        let controller = OverlayWindowController()
        let capture = OverlayCaptureRecorder()
        var magnify = activeState(.magnify)
        controller.render(pointer: pointer, state: magnify, now: 1, capture: capture)
        capture.hasFrame = true
        magnify.hide()
        for _ in 0..<5 {
            controller.render(pointer: pointer, state: magnify, now: 1, capture: capture)
        }
        check(capture.stopCount == 1, "close should stop once: \(capture.stopCount)")
        let reopened = activeState(.magnify)
        controller.render(pointer: pointer, state: reopened, now: 1, capture: capture)
        check(capture.starts.count == 2, "reopen should restart capture: \(capture.starts.count)")
        check(capture.stopCount == 1, "reopen should not stop: \(capture.stopCount)")
        controller.retire()
    }

    runTest("overlay capture error stops once, suppresses restart and recovers") {
        let controller = OverlayWindowController()
        let capture = OverlayCaptureRecorder()
        let magnify = activeState(.magnify)
        controller.render(pointer: pointer, state: magnify, now: 1, capture: capture)
        capture.error = "capture failed"
        for _ in 0..<5 {
            controller.render(pointer: pointer, state: magnify, now: 1, capture: capture)
        }
        check(capture.stopCount == 1, "error cleanup should stop once: \(capture.stopCount)")
        check(capture.starts.count == 1, "error should suppress restart: \(capture.starts.count)")
        capture.clearError()
        controller.render(pointer: pointer, state: magnify, now: 1, capture: capture)
        check(capture.starts.count == 2, "cleared error should restart: \(capture.starts.count)")
        check(capture.stopCount == 1, "recovery should not add stops: \(capture.stopCount)")
        controller.retire()
    }

    if screens.count >= 2 {
        runTest("overlay capture switches displays without depending on hasFrame") {
            let controller = OverlayWindowController()
            let capture = OverlayCaptureRecorder()
            let magnify = activeState(.magnify)
            let firstPointer = screenCenter(screens[0])
            let secondPointer = screenCenter(screens[1])
            controller.render(pointer: firstPointer, state: magnify, now: 1, capture: capture)
            check(
                capture.starts.last?.displayID == screenDisplayID(screens[0]),
                "first display start: \(String(describing: capture.starts.last?.displayID))"
            )
            for _ in 0..<3 {
                controller.render(pointer: secondPointer, state: magnify, now: 1, capture: capture)
            }
            check(capture.stopCount == 1, "display switch should stop old capture once: \(capture.stopCount)")
            check(
                capture.starts.last?.displayID == screenDisplayID(screens[1]),
                "second display start: \(String(describing: capture.starts.last?.displayID))"
            )
            for _ in 0..<3 {
                controller.render(pointer: firstPointer, state: magnify, now: 1, capture: capture)
            }
            check(capture.stopCount == 2, "switching back should stop once: \(capture.stopCount)")
            check(
                capture.starts.last?.displayID == screenDisplayID(screens[0]),
                "back to first display: \(String(describing: capture.starts.last?.displayID))"
            )
            controller.retire()
        }
    } else {
        print("SKIP overlay display-switch check: need 2 displays")
    }
}