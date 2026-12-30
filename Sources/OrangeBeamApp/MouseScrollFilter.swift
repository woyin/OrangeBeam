import CoreGraphics

enum MouseScrollFilter {
    private static let sourceMarker: Int64 = 0x4F42_5343_524F_4C4C // OBSCROLL
    private static let fallbackPixelsPerLine = 10.0

    private struct Axis {
        let line: CGEventField
        let fixed: CGEventField
        let point: CGEventField
        let raw: CGEventField
        let accelerated: CGEventField

        func reverse(_ event: CGEvent) {
            let lines = event.getIntegerValueField(line)
            let fixedDelta = event.getDoubleValueField(fixed)
            let points = event.getIntegerValueField(point)
            let rawDelta = event.getDoubleValueField(raw)
            let acceleratedDelta = event.getDoubleValueField(accelerated)

            event.setIntegerValueField(line, value: 0 &- lines)
            event.setDoubleValueField(fixed, value: -fixedDelta)
            event.setIntegerValueField(point, value: 0 &- points)
            event.setDoubleValueField(raw, value: -rawDelta)
            event.setDoubleValueField(accelerated, value: -acceleratedDelta)
        }

        func pixels(_ event: CGEvent) -> Double {
            let points = event.getIntegerValueField(point)
            if points != 0 { return Double(points) }

            let fixedLines = event.getDoubleValueField(fixed)
            if fixedLines != 0 { return fixedLines * MouseScrollFilter.fallbackPixelsPerLine }
            return Double(event.getIntegerValueField(line)) * MouseScrollFilter.fallbackPixelsPerLine
        }
    }

    private static let verticalAxis = Axis(
        line: .scrollWheelEventDeltaAxis1,
        fixed: .scrollWheelEventFixedPtDeltaAxis1,
        point: .scrollWheelEventPointDeltaAxis1,
        raw: .scrollWheelEventRawDeltaAxis1,
        accelerated: .scrollWheelEventAcceleratedDeltaAxis1
    )
    private static let horizontalAxis = Axis(
        line: .scrollWheelEventDeltaAxis2,
        fixed: .scrollWheelEventFixedPtDeltaAxis2,
        point: .scrollWheelEventPointDeltaAxis2,
        raw: .scrollWheelEventRawDeltaAxis2,
        accelerated: .scrollWheelEventAcceleratedDeltaAxis2
    )

    static func accepts(_ event: CGEvent) -> Bool {
        // Touch surfaces report continuous or phased scrolling. App-posted events carry a PID.
        guard event.type == .scrollWheel,
              event.getIntegerValueField(.eventSourceUserData) != sourceMarker,
              event.getIntegerValueField(.eventSourceUnixProcessID) == 0,
              event.getIntegerValueField(.scrollWheelEventIsContinuous) == 0,
              event.getIntegerValueField(.scrollWheelEventScrollPhase) == 0,
              event.getIntegerValueField(.scrollWheelEventMomentumPhase) == 0,
              event.getIntegerValueField(.scrollWheelEventMomentumOptionPhase) == 0 else {
            return false
        }
        let delta = pixels(event)
        return delta.x != 0 || delta.y != 0
    }

    static func mark(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: sourceMarker)
    }

    static func reverse(_ event: CGEvent, vertical: Bool, horizontal: Bool) {
        if vertical { verticalAxis.reverse(event) }
        if horizontal { horizontalAxis.reverse(event) }
    }

    // Read before reverse(_:vertical:horizontal:) to capture the original direction.
    static func pixels(_ event: CGEvent) -> (x: Double, y: Double) {
        (x: horizontalAxis.pixels(event), y: verticalAxis.pixels(event))
    }
}
