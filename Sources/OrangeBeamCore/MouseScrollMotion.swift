import Foundation

/// Smooths pixel deltas along two independent axes using a monotonic clock in seconds.
public struct MouseScrollMotion {
    // Limit catch-up to one 30 Hz frame. Keep the remaining motion for later ticks.
    private static let maximumStep = 1.0 / 30.0

    // Flush the last fraction of a pixel so an impulse finishes in finite time.
    private static let tailThreshold = 0.01

    private struct Impulse {
        var time: Double
        let frameRetention: Double
        var remaining: Double

        mutating func advance(to time: Double) -> Double {
            guard time > self.time else { return 0 }
            let frames = (time - self.time) * 60
            self.time = time
            let next = remaining * pow(frameRetention, frames)
            let retained = next <= MouseScrollMotion.tailThreshold ? 0 : next
            let delivered = remaining - retained
            remaining = retained
            return delivered
        }
    }

    private struct Axis {
        var impulses: [Impulse] = []
        var direction = 0.0
        var residual = 0.0

        mutating func push(_ distance: Double, at time: Double, frameRetention: Double) {
            guard distance.isFinite, distance != 0 else { return }
            let newDirection = distance > 0 ? 1.0 : -1.0
            if direction != newDirection {
                self = Axis()
                direction = newDirection
            }
            impulses.append(Impulse(time: time, frameRetention: frameRetention, remaining: abs(distance)))
        }

        mutating func tick(at time: Double) -> Int {
            guard !impulses.isEmpty else { return 0 }
            var pixels = residual
            var pending = 0
            for index in impulses.indices {
                var impulse = impulses[index]
                pixels += impulse.advance(to: time)
                if impulse.remaining > 0 {
                    impulses[pending] = impulse
                    pending += 1
                }
            }
            impulses.removeLast(impulses.count - pending)

            // Carry rounding error forward, including across completed impulses.
            let wholePixels = max(0, pixels.rounded())
            guard let output = Int(exactly: wholePixels * direction) else {
                residual = 0
                return direction > 0 ? Int.max : Int.min
            }
            residual = pixels - wholePixels
            return output
        }
    }

    private var horizontal = Axis()
    private var vertical = Axis()
    private var lastTick: Double?
    private var motionTime = 0.0

    public init() {}

    public var active: Bool {
        !horizontal.impulses.isEmpty || !vertical.impulses.isEmpty
    }

    /// Adds pre-scaled pixel deltas with a duration setting in 0.1...5.
    public mutating func push(x: Double, y: Double, at time: Double, duration: Double) {
        guard time.isFinite, duration.isFinite,
              (x.isFinite && x != 0) || (y.isFinite && y != 0) else { return }
        if !active {
            lastTick = time
            motionTime = 0
        }
        let start = projectedTime(at: time)
        let clampedDuration = min(5, max(0.1, duration))
        let frameProgress = ((1 - sqrt(clampedDuration / 5.2)) * 1_000).rounded() / 1_000
        let frameRetention = 1 - frameProgress
        horizontal.push(x, at: start, frameRetention: frameRetention)
        vertical.push(y, at: start, frameRetention: frameRetention)
    }

    public mutating func tick(at time: Double) -> (x: Int, y: Int) {
        guard active, let lastTick, time.isFinite, time > lastTick else { return (0, 0) }
        motionTime = projectedTime(at: time)
        self.lastTick = time
        return (horizontal.tick(at: motionTime), vertical.tick(at: motionTime))
    }

    public mutating func reset() {
        self = MouseScrollMotion()
    }

    private func projectedTime(at time: Double) -> Double {
        guard let lastTick else { return motionTime }
        return motionTime + min(Self.maximumStep, max(0, time - lastTick))
    }
}
