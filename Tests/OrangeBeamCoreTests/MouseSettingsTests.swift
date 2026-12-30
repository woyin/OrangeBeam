import OrangeBeamCore

func runMouseSettingsTests() {
    runTest("mouse scroll settings default for legacy files") {
        let settings = Settings.parse("xiaomi_enabled=false\n")
        checkEqual(settings.mouseScroll, MouseScrollSettings())
        check(!settings.xiaomiEnabled)
        check(!settings.mouseScroll.reverseVertical)
        check(!settings.mouseScroll.reverseHorizontal)
        check(!settings.mouseScroll.smooth)
        checkEqual(settings.mouseScroll.exceptions, ["cc.ffitch.shottr": [.smooth, .reverse]])
        checkEqual(settings.mouseScroll.step, 33.6)
        checkEqual(settings.mouseScroll.speed, 2.70)
        checkEqual(settings.mouseScroll.duration, 4.35)
    }

    runTest("mouse scroll legacy migration retains flags and resets speed and duration") {
        let settings = Settings.parse("""
            mouse_scroll_reverse_vertical=yes
            mouse_scroll_reverse_horizontal=1
            mouse_scroll_smooth=on
            mouse_scroll_shottr_compatibility=off
            mouse_scroll_speed=1.375
            mouse_scroll_duration_ms=215.5
            """)
        check(settings.mouseScroll.reverseVertical)
        check(settings.mouseScroll.reverseHorizontal)
        check(settings.mouseScroll.smooth)
        check(settings.mouseScroll.exceptions.isEmpty)
        checkEqual(settings.mouseScroll.step, 33.6)
        checkEqual(settings.mouseScroll.speed, 2.70)
        checkEqual(settings.mouseScroll.duration, 4.35)
        checkEqual(Settings.parse(settings.serialize()).mouseScroll, settings.mouseScroll)
        checkEqual(Settings.parse("mouse_scroll_speed=1.375").mouseScroll.speed, 2.70)
    }

    runTest("mouse scroll exceptions migrate the legacy toggle and preserve an empty list") {
        let legacyTrue = Settings.parse("mouse_scroll_shottr_compatibility=true")
        checkEqual(legacyTrue.mouseScroll.exceptions, ["cc.ffitch.shottr": [.smooth, .reverse]])
        checkEqual(Settings.parse(legacyTrue.serialize()).mouseScroll, legacyTrue.mouseScroll)
        let legacyFalse = Settings.parse("mouse_scroll_shottr_compatibility=false")
        let explicitEmpty = Settings.parse("""
            mouse_scroll_exceptions_explicit=true
            mouse_scroll_shottr_compatibility=true
            """)
        for settings in [legacyFalse, explicitEmpty] {
            check(settings.mouseScroll.exceptions.isEmpty)
            let serialized = settings.serialize()
            check(serialized.contains("mouse_scroll_exceptions_explicit=true\n"))
            check(!serialized.contains("mouse_scroll_exception."))
            check(!serialized.contains("mouse_scroll_shottr_compatibility="))
            checkEqual(Settings.parse(serialized).mouseScroll, settings.mouseScroll)
        }
    }

    runTest("mouse scroll exceptions override legacy settings and serialize in canonical order") {
        let settings = Settings.parse("""
            mouse_scroll_shottr_compatibility=false
            mouse_scroll_exception. CC.Ffitch.SHOTTR = reverse
            mouse_scroll_exception.org.Example.Z=reverse, smooth
            mouse_scroll_exception.ORG.EXAMPLE.A=reverse
            mouse_scroll_exception.org.example.a=SMOOTH
            mouse_scroll_exception.ORG.example.A=smooth,unknown
            mouse_scroll_shottr_compatibility=true
            """)
        checkEqual(settings.mouseScroll.exceptions, [
            "cc.ffitch.shottr": .reverse,
            "org.example.a": .smooth,
            "org.example.z": [.smooth, .reverse],
        ])
        let serialized = settings.serialize()
        let rules = serialized.split(separator: "\n").filter { $0.hasPrefix("mouse_scroll_exception.") }
        checkEqual(rules.map(String.init), [
            "mouse_scroll_exception.cc.ffitch.shottr=reverse",
            "mouse_scroll_exception.org.example.a=smooth",
            "mouse_scroll_exception.org.example.z=smooth,reverse",
        ])
        checkEqual(Settings.parse(serialized).serialize(), serialized)
        checkEqual(Settings.parse("""
            mouse_scroll_exception.org.example.only=smooth
            mouse_scroll_shottr_compatibility=true
            """).mouseScroll.exceptions, ["org.example.only": .smooth])
    }

    runTest("mouse scroll exceptions ignore malformed identifiers and values") {
        checkEqual(ScrollException.normalizedBundleID("  COM.Example-App.42\n"), "com.example-app.42")
        for key in ["", " ", "com..app", ".com.app", "com.app.", "com.example_app", "com.exämple", "com.ex ample"] {
            checkEqual(ScrollException.normalizedBundleID(key), nil, key)
        }
        let malformed = """
            mouse_scroll_exception.com..bad=reverse
            mouse_scroll_exception.com.example.empty=
            mouse_scroll_exception.com.example.unknown=smooth,unknown
            mouse_scroll_exception.com.example.trailing=reverse,
            """
        checkEqual(Settings.parse(malformed).mouseScroll.exceptions, MouseScrollSettings().exceptions)
        check(Settings.parse("mouse_scroll_exceptions_explicit=true\n" + malformed).mouseScroll.exceptions.isEmpty)
    }

    runTest("mouse scroll settings round trip with new keys") {
        let settings = Settings.parse("""
            mouse_scroll_step=42.5
            mouse_scroll_duration=3.75
            mouse_scroll_speed=1.375
            mouse_scroll_duration_ms=215.5
            """)
        checkEqual(settings.mouseScroll.step, 42.5)
        checkEqual(settings.mouseScroll.speed, 1.375)
        checkEqual(settings.mouseScroll.duration, 3.75)
        let serialized = settings.serialize()
        check(serialized.contains("mouse_scroll_step=42.5\n"))
        check(serialized.contains("mouse_scroll_speed=1.375\n"))
        check(serialized.contains("mouse_scroll_duration=3.75\n"))
        check(!serialized.contains("mouse_scroll_duration_ms="))
        checkEqual(Settings.parse(serialized).mouseScroll, settings.mouseScroll)
    }

    runTest("mouse scroll settings clamp limits and recover from invalid values") {
        let below = Settings.parse("mouse_scroll_step=0\nmouse_scroll_speed=-12\nmouse_scroll_duration=0\n")
        checkEqual(below.mouseScroll.step, 1)
        checkEqual(below.mouseScroll.speed, 0.5)
        checkEqual(below.mouseScroll.duration, 0.1)
        let above = Settings.parse("mouse_scroll_step=101\nmouse_scroll_speed=6\nmouse_scroll_duration=6\n")
        checkEqual(above.mouseScroll.step, 100)
        checkEqual(above.mouseScroll.speed, 5)
        checkEqual(above.mouseScroll.duration, 5)

        for invalid in ["NaN", "inf", "-inf", "invalid", ""] {
            let settings = Settings.parse("""
                mouse_scroll_step=\(invalid)
                mouse_scroll_speed=\(invalid)
                mouse_scroll_duration=\(invalid)
                mouse_scroll_smooth=\(invalid)
                mouse_scroll_shottr_compatibility=\(invalid)
                """)
            checkEqual(settings.mouseScroll, MouseScrollSettings(), invalid)
        }

        var settings = Settings()
        settings.mouseScroll.step = -.infinity
        settings.mouseScroll.speed = .nan
        settings.mouseScroll.duration = .infinity
        checkEqual(settings.mouseScroll, MouseScrollSettings())
        settings.mouseScroll.step = 101
        settings.mouseScroll.speed = 9
        settings.mouseScroll.duration = 0
        checkEqual(settings.mouseScroll.step, 100)
        checkEqual(settings.mouseScroll.speed, 5)
        checkEqual(settings.mouseScroll.duration, 0.1)
        checkEqual(Settings.parse(settings.serialize()).mouseScroll, settings.mouseScroll)
    }
}
