import Darwin
import Foundation

/// Single running instance. Two copies would both read the remote, draw
/// different effects at once and interleave HID++ requests. An exclusive flock
/// on a file in the support directory prevents that; the kernel drops the lock
/// when the process exits for any reason, so a crash never blocks startup.
public final class InstanceLock {
    private var descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    /// A lock when this is the only instance, nil when another holds it.
    public static func acquire(_ path: URL) throws -> InstanceLock? {
        try FileManager.default.createDirectory(
            at: path.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let handle = open(path.path, O_WRONLY | O_CREAT | O_CLOEXEC, 0o644)
        if handle < 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if flock(handle, LOCK_EX | LOCK_NB) == 0 {
            return InstanceLock(descriptor: handle)
        }
        let code = errno
        close(handle)
        if code == EWOULDBLOCK || code == EAGAIN {
            return nil
        }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    /// Releases the lock early; the deinitializer does the same implicitly.
    public func release() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    deinit {
        if descriptor >= 0 {
            flock(descriptor, LOCK_UN)
            close(descriptor)
        }
    }
}
