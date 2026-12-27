import Darwin
import Foundation

/// Process-scoped advisory lock; kernel releases it even after a crash.
final class SingleInstanceLock {
    enum LockError: LocalizedError {
        case alreadyRunning
        var errorDescription: String? { L10n.text("另一份 Keyline 正在运行，请先退出。", "Another copy of Keyline is running. Quit it first.") }
    }
    private let fd: Int32
    init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            if code == EWOULDBLOCK || code == EAGAIN { throw LockError.alreadyRunning }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
    deinit { close(fd) }
}
