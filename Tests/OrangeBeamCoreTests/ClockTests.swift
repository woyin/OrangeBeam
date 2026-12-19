import OrangeBeamCore

func runClockTests() {
    runTest("clock remembers seconds without changing remote setup") {
        var settings = Settings.parse("countdown_minutes=12\n")
        checkEqual(settings.countdownSeconds, nil)
        settings.countdownSeconds = 150
        let stored = Settings.parse(settings.serialize())
        checkEqual(stored.countdownSeconds, 150)
        checkEqual(stored.countdownMinutes, 12)
        checkEqual(Settings.parse("countdown_seconds=6000").countdownSeconds, nil)
    }

    runTest("clock_pause_resume_and_restart") {
        var clock = Countdown.idle
        clock.restart(seconds: 150, now: 10)
        clock.togglePause(now: 20.25)
        checkEqual(clock.remaining(1000), 140)
        checkEqual(clock.tick(1000), nil)
        check(!clock.wantsPageKeys())
        clock.togglePause(now: 1000)
        checkEqual(clock.tick(1139.74), nil)
        checkEqual(clock.tick(1139.75), .timeUp)
        clock.restart(seconds: 150, now: 1140)
        checkEqual(clock.remaining(1140), 150)
    }

    runTest("clock_running_and_paused_minute_adjustments") {
        var clock = Countdown.running(deadline: 100)
        clock.adjustRemaining(minutes: 1, now: 10)
        checkEqual(clock.remaining(10), 150)
        clock.togglePause(now: 20)
        clock.adjustRemaining(minutes: -1, now: 100)
        checkEqual(clock.remaining(100), 80)
        clock.adjustRemaining(minutes: -1, now: 100)
        checkEqual(clock.remaining(100), 20)
        clock.adjustRemaining(minutes: -1, now: 100)
        checkEqual(clock.tick(100), .timeUp)
        clock.restart(seconds: MAX_MINUTES * 60 + 59, now: 0)
        clock.adjustRemaining(minutes: 1, now: 0)
        checkEqual(clock.remaining(0), 5999)
        clock.adjustRemaining(minutes: -1, now: 5999)
        checkEqual(clock.tick(5999), .timeUp)
    }

    runTest("clock_default_finish_and_optional_overtime") {
        var clock = Countdown.running(deadline: 100)
        clock.togglePause(now: 100)
        checkEqual(clock.tick(100), .timeUp)
        checkEqual(clock.tick(104.99), nil)
        checkEqual(clock.tick(105), .closed)
        clock.restart(seconds: 10, now: 100)
        checkEqual(clock.tick(112.9, countsOvertime: true), .timeUp)
        checkEqual(clock.overtime(112.9), 2)
        checkEqual(clock.tick(200, countsOvertime: true), nil)
        checkEqual(clock.overtime(200), 90)
        clock.restart(seconds: 10, now: 200)
        checkEqual(clock.overtime(200), nil)
        checkEqual(clock.remaining(200), 10)
    }

    runTest("clock_custom_presets") {
        checkEqual(Countdown.parsePresets("1, 02:30， 0：05"), [60, 150, 5])
        for invalid in ["", "5,", "1,0", "5,5:00", "1,2,3,4,5,6,7"] {
            checkEqual(Countdown.parsePresets(invalid), nil, invalid)
        }
    }
}
