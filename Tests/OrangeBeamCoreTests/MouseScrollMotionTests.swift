import OrangeBeamCore

func runMouseScrollMotionTests() {
    runTest("mouse_scroll_default_first_frame_and_100ms_displacement") {
        var motion = MouseScrollMotion()
        motion.push(x: 90.72, y: -90.72, at: 0, duration: 4.35)

        let first = motion.tick(at: 1.0 / 60.0)
        checkEqual(first.x, 8)
        checkEqual(first.y, -8)

        var x = first.x
        var y = first.y
        for frame in 2...6 {
            let delta = motion.tick(at: Double(frame) / 60)
            x += delta.x
            y += delta.y
        }
        checkEqual(x, 37)
        checkEqual(y, -37)
        check(motion.active)
    }

    runTest("mouse_scroll_same_displacement_at_60_and_120_hz") {
        func simulate(hz: Int) -> (midpoint: Int, x: Int, y: Int) {
            var motion = MouseScrollMotion()
            motion.push(x: 120, y: -80, at: 0, duration: 4.35)
            var x = 0
            var y = 0
            var midpoint = 0
            for frame in 1...(hz * 2) {
                let time = Double(frame) / Double(hz)
                if frame == hz / 20 {
                    motion.push(x: 40, y: -20, at: time, duration: 3.2)
                }
                let delta = motion.tick(at: time)
                x += delta.x
                y += delta.y
                if frame == hz / 10 { midpoint = x }
            }
            check(!motion.active)
            return (midpoint, x, y)
        }

        let at60 = simulate(hz: 60)
        let at120 = simulate(hz: 120)
        checkEqual(at60.midpoint, 70)
        checkEqual(at60.midpoint, at120.midpoint)
        for result in [at60, at120] {
            checkEqual(result.x, 160)
            checkEqual(result.y, -100)
        }
    }

    runTest("mouse_scroll_reversal_cancels_only_its_axis") {
        var motion = MouseScrollMotion()
        motion.push(x: 100, y: 100, at: 0, duration: 4.35)
        let initial = motion.tick(at: 1.0 / 60.0)
        check(initial.x > 0)
        motion.push(x: -30, y: 0, at: 0.02, duration: 4.35)
        var x = 0
        var y = initial.y
        for frame in 2...120 {
            let delta = motion.tick(at: Double(frame) / 60)
            check(delta.x <= 0)
            check(delta.y >= 0)
            x += delta.x
            y += delta.y
        }
        checkEqual(x, -30)
        checkEqual(y, 100)
        check(!motion.active)
    }

    runTest("mouse_scroll_pause_limits_catchup_and_preserves_distance") {
        var motion = MouseScrollMotion()
        var reference = MouseScrollMotion()
        motion.push(x: 100, y: 0, at: 0, duration: 0.2)
        reference.push(x: 100, y: 0, at: 0, duration: 0.2)
        let resumed = motion.tick(at: 10).x
        checkEqual(resumed, reference.tick(at: 1.0 / 30.0).x)
        check(resumed > 0 && resumed < 100)
        check(motion.active)
        checkEqual(motion.tick(at: 10).x, 0)
        checkEqual(motion.tick(at: 9).x, 0)
        var x = resumed
        for frame in 1...14 {
            x += motion.tick(at: 10 + Double(frame) / 60).x
        }
        checkEqual(x, 100)
        check(!motion.active)
    }

    runTest("mouse_scroll_fractional_distance_carries_and_reset_clears_it") {
        var motion = MouseScrollMotion()
        motion.push(x: 0.4, y: -0.4, at: 0, duration: 0.1)
        checkEqual(motion.tick(at: 1.0 / 30).x, 0)
        check(!motion.active)
        motion.push(x: 0.4, y: -0.4, at: 1, duration: 0.1)
        let combined = motion.tick(at: 1 + 1.0 / 30)
        checkEqual(combined.x, 1)
        checkEqual(combined.y, -1)
        motion.push(x: 100, y: 0, at: 2, duration: 0.2)
        motion.reset()
        checkEqual(motion.tick(at: 2.02).x, 0)
        check(!motion.active)
    }
}
