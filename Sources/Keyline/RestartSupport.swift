import Darwin
import Foundation

/// Registers before reporting ready: no sleep-based race and no PID-reuse poll.
final class ProcessExitWatcher: Sendable {
    private let fd: Int32
    init(pid: pid_t) throws {
        guard pid > 1, pid != getpid() else { throw RestartError.invalidParent }
        fd = kqueue()
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var event = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC),
            flags: UInt16(EV_ADD | EV_ONESHOT), fflags: UInt32(NOTE_EXIT), data: 0, udata: nil)
        guard kevent(fd, &event, 1, nil, 0, nil) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(fd)
            throw error
        }
    }
    deinit { close(fd) }

    func wait(timeout: TimeInterval) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw RestartError.parentDidNotExit }
            var delay = timespec(tv_sec: Int(remaining), tv_nsec: Int((remaining.truncatingRemainder(dividingBy: 1)) * 1_000_000_000))
            var event = kevent()
            let count = kevent(fd, nil, 0, &event, 1, &delay)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard count == 1 else { throw RestartError.parentDidNotExit }
            guard event.flags & UInt16(EV_ERROR) == 0 else { throw RestartError.helperFailed }
            return
        }
    }
}

enum RestartError: LocalizedError {
    case invalidParent, invalidBundle, helperFailed, parentDidNotExit, launchFailed(Int32)
    var errorDescription: String? {
        switch self {
        case .invalidParent: "无效的重启父进程。"
        case .invalidBundle: "重启目标与当前应用不一致。"
        case .helperFailed: "无法准备重启交接，当前应用不会退出。"
        case .parentDidNotExit: "原应用未在限定时间内退出，已取消重启。"
        case .launchFailed(let status): "系统未能重新打开应用（退出码 \(status)）。"
        }
    }
}

enum RestartSupport {
    static let helperFlag = "--relaunch-after-parent-exit"
    static let ready = Data("READY\n".utf8)

    static func validateHelper(parent: pid_t, bundle: URL, currentBundle: URL) throws {
        guard parent > 1, parent == getppid(), parent != getpid() else { throw RestartError.invalidParent }
        guard bundle.pathExtension == "app",
            bundle.resolvingSymlinksInPath().standardizedFileURL == currentBundle.resolvingSymlinksInPath().standardizedFileURL
        else { throw RestartError.invalidBundle }
    }

    static func resetHelperSignals() {
        // The app ignores SIGTERM and observes it via DispatchSource. Ignored
        // dispositions / masks may survive exec; this early helper has no such
        // source and must remain terminable when preparation times out.
        signal(SIGTERM, SIG_DFL)
        var signals = sigset_t()
        sigemptyset(&signals)
        sigaddset(&signals, SIGTERM)
        _ = pthread_sigmask(SIG_UNBLOCK, &signals, nil)
    }

    /// Runs before the application's instance lock / NSApplication / audio setup.
    static func runHelper(parent: pid_t, bundle: URL, currentBundle: URL) throws {
        resetHelperSignals()
        try validateHelper(parent: parent, bundle: bundle, currentBundle: currentBundle)
        let watcher = try ProcessExitWatcher(pid: parent)
        FileHandle.standardOutput.write(ready)
        try watcher.wait(timeout: 30)
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        launcher.arguments = ["-n", bundle.path]
        try launcher.run()
        launcher.waitUntilExit()
        guard launcher.terminationStatus == 0 else { throw RestartError.launchFailed(launcher.terminationStatus) }
    }

    /// Only terminate the old application after the helper acknowledges that
    /// it is watching the old PID. Failure leaves the old application running.
    static func prepare(bundle: URL, executable: URL, completion: @escaping (Result<Void, Error>) -> Void) {
        let helper = Process(), pipe = Pipe()
        helper.executableURL = executable
        helper.arguments = [helperFlag, String(getpid()), bundle.path]
        helper.standardOutput = pipe
        do { try helper.run() } catch { completion(.failure(error)); return }
        pipe.fileHandleForWriting.closeFile()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { pipe.fileHandleForReading.closeFile() }
            var descriptor = pollfd(fd: pipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let result: Result<Void, Error>
            if poll(&descriptor, 1, 3_000) > 0,
                pipe.fileHandleForReading.readData(ofLength: ready.count) == ready {
                result = .success(())
            } else {
                if helper.isRunning { helper.terminate() }
                result = .failure(RestartError.helperFailed)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }
}
