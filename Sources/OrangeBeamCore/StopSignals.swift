import Darwin
import Foundation

/// Signal handlers only set this value; restoration runs in the normal HID loop.
private var stopSignalValue: Int32 = 0

private let requestStop: @convention(c) (Int32) -> Void = { received in
    stopSignalValue = received
}

/// Installs SIGINT/SIGTERM/SIGHUP handlers for the lifetime of the value and
/// restores the previous dispositions when it goes away.
public final class StopSignals {
    private var saved: [(signal: Int32, previous: (@convention(c) (Int32) -> Void)?)] = []

    public init() {
        self.saved = []
    }

    public static func install() throws -> StopSignals {
        stopSignalValue = 0
        let guardValue = StopSignals()
        for number in [SIGINT, SIGTERM, SIGHUP] {
            errno = 0
            let previous = signal(number, requestStop)
            if previous == nil && errno != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guardValue.saved.append((signal: number, previous: previous))
        }
        return guardValue
    }

    /// The signal that requested a stop, or 0 while none arrived.
    public func received() -> Int32 {
        stopSignalValue
    }

    deinit {
        for entry in saved.reversed() {
            signal(entry.signal, entry.previous)
        }
    }
}
