import Foundation

public enum GestureEvent: Equatable {
    case fire(XiaomiButton, RemoteButtonTrigger)
    case holdStart(XiaomiButton, RemoteButtonTrigger)
    case holdEnd(XiaomiButton)
}

public struct GestureTiming: Equatable {
    public var doubleClick: Double
    public var longPress: Double
    public var repeatInterval: Double
    /// Delay after the initial single-click before hold-to-repeat starts.
    /// Matches the old remote-mic-app 350 ms threshold so a normal short tap
    /// does not move twice.
    public var repeatStart: Double

    public init(doubleClick: Double = 0.3, longPress: Double = 0.55, repeatInterval: Double = 0.1, repeatStart: Double = 0.35) {
        self.doubleClick = doubleClick
        self.longPress = longPress
        self.repeatInterval = repeatInterval
        self.repeatStart = repeatStart
    }
}

public struct ButtonGestureEngine {
    private struct ButtonState {
        var pressed = false
        var waitingForDouble = false
        var secondPress = false
        var longFired = false
        var holdActive = false
        var repeating = false
        var firedSingle = false
        var holdMode: ButtonHoldMode = .once
        var repeatInterval: Double = 0.1
        var longDeadline: Double?
        var singleStartDeadline: Double?
        var doubleDeadline: Double?
        var nextRepeatAt: Double?
    }

    private var states: [XiaomiButton: ButtonState] = [:]

    public init() {}

    public var nextDeadline: Double? {
        var earliest: Double?
        for state in states.values {
            for candidate in [state.longDeadline, state.singleStartDeadline, state.doubleDeadline, state.nextRepeatAt] {
                guard let value = candidate else { continue }
                if earliest == nil || value < earliest! {
                    earliest = value
                }
            }
        }
        return earliest
    }

    public var isIdle: Bool {
        states.isEmpty
    }

    public mutating func press(_ button: XiaomiButton, at time: Double, binding: ButtonBinding, timing: GestureTiming) -> [GestureEvent] {
        if var state = states[button] {
            if state.pressed && !state.waitingForDouble {
                return []
            }
            if state.waitingForDouble {
                state.doubleDeadline = nil
                state.waitingForDouble = false
                state.secondPress = true
                state.pressed = true
                state.longFired = false
                state.holdActive = false
                state.repeating = false
                state.firedSingle = false
                state.holdMode = binding.holdMode
                state.repeatInterval = timing.repeatInterval
                state.singleStartDeadline = nil
                state.nextRepeatAt = nil
                if binding.recognizesLong {
                    state.longDeadline = time + timing.longPress
                } else {
                    state.longDeadline = nil
                }
                states[button] = state
                return []
            }
        }

        var state = ButtonState()
        state.pressed = true
        state.holdMode = binding.holdMode
        state.repeatInterval = timing.repeatInterval

        switch binding.holdMode {
        case .singleHold:
            if binding.recognizesDouble {
                state.singleStartDeadline = time + timing.doubleClick
            } else {
                state.holdActive = true
                states[button] = state
                return [.holdStart(button, .singleClick)]
            }
        case .repeatSingle:
            // A configured long press takes precedence over hold-to-repeat.
            // Without this, repeatSingle never arms longDeadline and holding
            // the button just keeps emitting single clicks.
            if binding.recognizesLong {
                return applyOncePressRule(
                    button: button,
                    binding: binding,
                    state: &state,
                    at: time,
                    timing: timing
                )
            }
            if binding.recognizesDouble {
                state.singleStartDeadline = time + timing.doubleClick
            } else {
                state.repeating = true
                state.nextRepeatAt = time + timing.repeatStart
                states[button] = state
                return [.fire(button, .singleClick)]
            }
        case .repeatLong:
            if binding.recognizesLong {
                state.longDeadline = time + timing.longPress
            } else {
                states[button] = state
                return applyOncePressRule(button: button, binding: binding, state: &state, at: time, timing: timing)
            }
        case .longHold:
            if binding.recognizesLong {
                state.longDeadline = time + timing.longPress
            } else {
                states[button] = state
                return applyOncePressRule(button: button, binding: binding, state: &state, at: time, timing: timing)
            }
        case .once:
            states[button] = state
            return applyOncePressRule(button: button, binding: binding, state: &state, at: time, timing: timing)
        }

        states[button] = state
        return []
    }

    private mutating func applyOncePressRule(button: XiaomiButton, binding: ButtonBinding, state: inout ButtonState, at time: Double, timing: GestureTiming) -> [GestureEvent] {
        if binding.recognizesLong {
            state.longDeadline = time + timing.longPress
            states[button] = state
            return []
        }
        if !binding.recognizesDouble {
            state.firedSingle = true
            states[button] = state
            return [.fire(button, .singleClick)]
        }
        states[button] = state
        return []
    }

    public mutating func release(_ button: XiaomiButton, at time: Double, binding: ButtonBinding, timing: GestureTiming) -> [GestureEvent] {
        guard var state = states[button], state.pressed else {
            return []
        }
        state.pressed = false
        state.longDeadline = nil
        state.singleStartDeadline = nil
        state.repeatInterval = timing.repeatInterval

        if state.holdActive {
            state.holdActive = false
            states.removeValue(forKey: button)
            return [.holdEnd(button)]
        }
        if state.longFired {
            states.removeValue(forKey: button)
            return []
        }
        if state.secondPress {
            states.removeValue(forKey: button)
            return [.fire(button, .doubleClick)]
        }
        if state.repeating {
            states.removeValue(forKey: button)
            return []
        }
        if state.firedSingle {
            states.removeValue(forKey: button)
            return []
        }
        if binding.recognizesDouble {
            state.waitingForDouble = true
            state.doubleDeadline = time + timing.doubleClick
            state.nextRepeatAt = nil
            states[button] = state
            return []
        }
        states.removeValue(forKey: button)
        return [.fire(button, .singleClick)]
    }

    public mutating func tick(at time: Double) -> [GestureEvent] {
        var events: [GestureEvent] = []

        for button in XiaomiButton.allCases {
            guard var state = states[button] else { continue }
            var removed = false

            if let deadline = state.longDeadline, deadline <= time {
                state.longDeadline = nil
                switch state.holdMode {
                case .longHold:
                    state.holdActive = true
                    events.append(.holdStart(button, .longPress))
                case .repeatLong:
                    state.longFired = true
                    events.append(.fire(button, .longPress))
                    state.repeating = true
                    state.nextRepeatAt = time + state.repeatInterval
                case .once, .singleHold, .repeatSingle:
                    state.longFired = true
                    events.append(.fire(button, .longPress))
                }
            }

            if let deadline = state.singleStartDeadline, deadline <= time {
                state.singleStartDeadline = nil
                if state.holdMode == .singleHold {
                    if state.pressed {
                        state.holdActive = true
                        events.append(.holdStart(button, .singleClick))
                    } else {
                        states.removeValue(forKey: button)
                        removed = true
                    }
                } else {
                    events.append(.fire(button, .singleClick))
                    if state.pressed {
                        state.repeating = true
                        state.nextRepeatAt = time + state.repeatInterval
                    } else {
                        states.removeValue(forKey: button)
                        removed = true
                    }
                }
            }

            if !removed, state.repeating, state.pressed {
                var count = 0
                while count < 100, let next = state.nextRepeatAt, next <= time {
                    let trigger: RemoteButtonTrigger = state.holdMode == .repeatLong ? .longPress : .singleClick
                    events.append(.fire(button, trigger))
                    state.nextRepeatAt = next + state.repeatInterval
                    count += 1
                }
            }

            if !removed, let deadline = state.doubleDeadline, deadline <= time, state.waitingForDouble, !state.pressed {
                states.removeValue(forKey: button)
                removed = true
                events.append(.fire(button, .singleClick))
            }

            if !removed {
                states[button] = state
            }
        }

        return events
    }

    public mutating func reset() -> [GestureEvent] {
        var events: [GestureEvent] = []
        for button in XiaomiButton.allCases {
            if let state = states[button], state.holdActive {
                events.append(.holdEnd(button))
            }
        }
        states.removeAll()
        return events
    }
}
