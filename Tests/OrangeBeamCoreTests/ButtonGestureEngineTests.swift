import Foundation
import OrangeBeamCore

func runButtonGestureEngineTests() {
    let single = RemoteAction(kind: .escape)
    let double = RemoteAction(kind: .returnKey)
    let long = RemoteAction(kind: .deleteBackward)
    let timing = GestureTiming(doubleClick: 0.3, longPress: 0.55, repeatInterval: 0.1)

    runTest("gesture_once_no_double_no_long") {
        var engine = ButtonGestureEngine()
        let binding = ButtonBinding(single: single, holdMode: .once)
        checkEqual(engine.press(.ok, at: 0, binding: binding, timing: timing), [.fire(.ok, .singleClick)])
        check(!engine.isIdle)
        checkEqual(engine.nextDeadline, nil)
        checkEqual(engine.release(.ok, at: 0.05, binding: binding, timing: timing), [])
        check(engine.isIdle)
        checkEqual(engine.tick(at: 1.0), [])
    }

    runTest("gesture_once_with_long") {
        var engine = ButtonGestureEngine()
        let binding = ButtonBinding(single: single, long: long, holdMode: .once)
        checkEqual(engine.press(.ok, at: 0, binding: binding, timing: timing), [])
        checkEqual(engine.nextDeadline, 0.55)
        checkEqual(engine.tick(at: 0.549), [])
        checkEqual(engine.tick(at: 0.55), [.fire(.ok, .longPress)])
        checkEqual(engine.release(.ok, at: 0.6, binding: binding, timing: timing), [])
        check(engine.isIdle)
        checkEqual(engine.tick(at: 1.0), [])
    }

    runTest("gesture_once_with_double") {
        var engine = ButtonGestureEngine()
        let binding = ButtonBinding(single: single, double: double, holdMode: .once)

        checkEqual(engine.press(.ok, at: 0, binding: binding, timing: timing), [])
        checkEqual(engine.release(.ok, at: 0.05, binding: binding, timing: timing), [])
        checkEqual(engine.nextDeadline, 0.35)
        checkEqual(engine.tick(at: 0.349), [])
        checkEqual(engine.tick(at: 0.35), [.fire(.ok, .singleClick)])
        check(engine.isIdle)

        checkEqual(engine.press(.ok, at: 1.0, binding: binding, timing: timing), [])
        checkEqual(engine.release(.ok, at: 1.05, binding: binding, timing: timing), [])
        checkEqual(engine.press(.ok, at: 1.1, binding: binding, timing: timing), [])
        checkEqual(engine.release(.ok, at: 1.15, binding: binding, timing: timing), [.fire(.ok, .doubleClick)])
        check(engine.isIdle)
        checkEqual(engine.tick(at: 2.0), [])
    }

    runTest("gesture_repeat_single_without_double") {
        var engine = ButtonGestureEngine()
        let binding = ButtonBinding(single: single, holdMode: .repeatSingle)
        checkEqual(engine.press(.ok, at: 0, binding: binding, timing: timing), [.fire(.ok, .singleClick)])
        checkEqual(engine.nextDeadline, 0.35)
        checkEqual(engine.tick(at: 0.349), [])
        checkEqual(engine.tick(at: 0.35), [.fire(.ok, .singleClick)])
        checkEqual(engine.tick(at: 0.45), [.fire(.ok, .singleClick)])
        checkEqual(engine.release(.ok, at: 0.46, binding: binding, timing: timing), [])
        check(engine.isIdle)
        checkEqual(engine.tick(at: 1.0), [])
    }

    runTest("gesture_repeat_single_with_double") {
        var engine = ButtonGestureEngine()
        let binding = ButtonBinding(single: single, double: double, holdMode: .repeatSingle)

        checkEqual(engine.press(.ok, at: 0, binding: binding, timing: timing), [])
        checkEqual(engine.nextDeadline, 0.3)
        checkEqual(engine.tick(at: 0.299), [])
        checkEqual(engine.tick(at: 0.3), [.fire(.ok, .singleClick)])
        checkEqual(engine.tick(at: 0.4), [.fire(.ok, .singleClick)])
        checkEqual(engine.release(.ok, at: 0.41, binding: binding, timing: timing), [])
        check(engine.isIdle)

        checkEqual(engine.press(.ok, at: 1.0, binding: binding, timing: timing), [])
        checkEqual(engine.release(.ok, at: 1.05, binding: binding, timing: timing), [])
        checkEqual(engine.press(.ok, at: 1.1, binding: binding, timing: timing), [])
        checkEqual(engine.release(.ok, at: 1.15, binding: binding, timing: timing), [.fire(.ok, .doubleClick)])
        check(engine.isIdle)
    }

    runTest("gesture_repeat_long") {
        var engine = ButtonGestureEngine()
        let binding = ButtonBinding(single: single, long: long, holdMode: .repeatLong)
        checkEqual(engine.press(.ok, at: 0, binding: binding, timing: timing), [])
        checkEqual(engine.tick(at: 0.549), [])
        checkEqual(engine.tick(at: 0.55), [.fire(.ok, .longPress)])
        checkEqual(engine.nextDeadline, 0.65)
        checkEqual(engine.tick(at: 0.65), [.fire(.ok, .longPress)])
        checkEqual(engine.tick(at: 0.75), [.fire(.ok, .longPress)])
        checkEqual(engine.release(.ok, at: 0.76, binding: binding, timing: timing), [])
        check(engine.isIdle)
    }

    runTest("gesture_single_hold") {
        var engine = ButtonGestureEngine()
        let binding = ButtonBinding(single: single, holdMode: .singleHold)
        checkEqual(engine.press(.ok, at: 0, binding: binding, timing: timing), [.holdStart(.ok, .singleClick)])
        checkEqual(engine.release(.ok, at: 0.1, binding: binding, timing: timing), [.holdEnd(.ok)])
        check(engine.isIdle)
    }

    runTest("gesture_single_hold_with_double") {
        var engine = ButtonGestureEngine()
        let binding = ButtonBinding(single: single, double: double, holdMode: .singleHold)

        checkEqual(engine.press(.ok, at: 0, binding: binding, timing: timing), [])
        checkEqual(engine.nextDeadline, 0.3)
        checkEqual(engine.tick(at: 0.299), [])
        checkEqual(engine.tick(at: 0.3), [.holdStart(.ok, .singleClick)])
        checkEqual(engine.release(.ok, at: 0.4, binding: binding, timing: timing), [.holdEnd(.ok)])
        check(engine.isIdle)

        checkEqual(engine.press(.ok, at: 1.0, binding: binding, timing: timing), [])
        checkEqual(engine.release(.ok, at: 1.05, binding: binding, timing: timing), [])
        checkEqual(engine.press(.ok, at: 1.1, binding: binding, timing: timing), [])
        checkEqual(engine.release(.ok, at: 1.15, binding: binding, timing: timing), [.fire(.ok, .doubleClick)])
        check(engine.isIdle)
    }

    runTest("gesture_long_hold") {
        var engine = ButtonGestureEngine()
        let binding = ButtonBinding(single: single, long: long, holdMode: .longHold)
        checkEqual(engine.press(.ok, at: 0, binding: binding, timing: timing), [])
        checkEqual(engine.tick(at: 0.549), [])
        checkEqual(engine.tick(at: 0.55), [.holdStart(.ok, .longPress)])
        checkEqual(engine.release(.ok, at: 0.7, binding: binding, timing: timing), [.holdEnd(.ok)])
        check(engine.isIdle)
    }

    runTest("gesture_once_with_double_and_long") {
        var engine = ButtonGestureEngine()
        let binding = ButtonBinding(single: single, double: double, long: long, holdMode: .once)

        checkEqual(engine.press(.ok, at: 0, binding: binding, timing: timing), [])
        checkEqual(engine.release(.ok, at: 0.05, binding: binding, timing: timing), [])
        checkEqual(engine.press(.ok, at: 0.1, binding: binding, timing: timing), [])
        checkEqual(engine.release(.ok, at: 0.15, binding: binding, timing: timing), [.fire(.ok, .doubleClick)])
        check(engine.isIdle)

        checkEqual(engine.press(.ok, at: 1.0, binding: binding, timing: timing), [])
        checkEqual(engine.tick(at: 1.549), [])
        checkEqual(engine.tick(at: 1.55), [.fire(.ok, .longPress)])
        checkEqual(engine.release(.ok, at: 1.6, binding: binding, timing: timing), [])
        check(engine.isIdle)
    }

    runTest("gesture_repeat_single_with_long") {
        var engine = ButtonGestureEngine()
        let binding = ButtonBinding(single: single, long: long, holdMode: .repeatSingle)

        checkEqual(engine.press(.ok, at: 0, binding: binding, timing: timing), [])
        checkEqual(engine.nextDeadline, 0.55)
        checkEqual(engine.tick(at: 0.549), [])
        checkEqual(engine.tick(at: 0.55), [.fire(.ok, .longPress)])
        checkEqual(engine.release(.ok, at: 0.6, binding: binding, timing: timing), [])
        check(engine.isIdle)

        checkEqual(engine.press(.ok, at: 1.0, binding: binding, timing: timing), [])
        checkEqual(engine.release(.ok, at: 1.05, binding: binding, timing: timing), [.fire(.ok, .singleClick)])
        check(engine.isIdle)
    }

    runTest("gesture_repeat_single_with_double_and_long") {
        var engine = ButtonGestureEngine()
        let binding = ButtonBinding(single: single, double: double, long: long, holdMode: .repeatSingle)

        checkEqual(engine.press(.ok, at: 0, binding: binding, timing: timing), [])
        checkEqual(engine.release(.ok, at: 0.05, binding: binding, timing: timing), [])
        checkEqual(engine.press(.ok, at: 0.1, binding: binding, timing: timing), [])
        checkEqual(engine.release(.ok, at: 0.15, binding: binding, timing: timing), [.fire(.ok, .doubleClick)])
        check(engine.isIdle)

        checkEqual(engine.press(.ok, at: 1.0, binding: binding, timing: timing), [])
        checkEqual(engine.tick(at: 1.549), [])
        checkEqual(engine.tick(at: 1.55), [.fire(.ok, .longPress)])
        checkEqual(engine.release(.ok, at: 1.6, binding: binding, timing: timing), [])
        check(engine.isIdle)
    }

    runTest("gesture_reset_hold_active") {
        var engine = ButtonGestureEngine()
        let binding = ButtonBinding(single: single, holdMode: .singleHold)
        checkEqual(engine.press(.ok, at: 0, binding: binding, timing: timing), [.holdStart(.ok, .singleClick)])
        checkEqual(engine.reset(), [.holdEnd(.ok)])
        check(engine.isIdle)
        checkEqual(engine.reset(), [])
    }

    runTest("gesture_multi_button_independent") {
        var engine = ButtonGestureEngine()
        let onceBinding = ButtonBinding(single: single, holdMode: .once)
        let holdBinding = ButtonBinding(single: single, holdMode: .singleHold)

        checkEqual(engine.press(.up, at: 0, binding: onceBinding, timing: timing), [.fire(.up, .singleClick)])
        checkEqual(engine.press(.ok, at: 0.01, binding: holdBinding, timing: timing), [.holdStart(.ok, .singleClick)])
        checkEqual(engine.press(.down, at: 0.02, binding: onceBinding, timing: timing), [.fire(.down, .singleClick)])
        checkEqual(engine.release(.up, at: 0.05, binding: onceBinding, timing: timing), [])
        checkEqual(engine.reset(), [.holdEnd(.ok)])
        check(engine.isIdle)
    }
}
