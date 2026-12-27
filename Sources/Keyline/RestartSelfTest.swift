#if DEBUG
import Darwin
import Foundation

enum RestartSelfTest {
    static let holderFlag = "--restart-test-lock-holder"
    static let signalFlag = "--restart-test-signal-reset"

    static func holdLock(at url: URL) throws {
        let lock = try SingleInstanceLock(url: url)
        withExtendedLifetime(lock) {
            FileHandle.standardOutput.write(Data("LOCKED\n".utf8))
            _ = FileHandle.standardInput.readData(ofLength: 1)
        }
    }

    static func run() -> Bool {
        var count = 0, failures = 0
        func check(_ value: @autoclosure () -> Bool, _ label: String) {
            count += 1
            if !value() {
                failures += 1
                FileHandle.standardError.write(Data(("[RESTART-TEST] FAIL " + label + "\n").utf8))
            }
        }
        func rejects(_ action: () throws -> Void) -> Bool {
            do { try action(); return false } catch { return true }
        }
        check(rejects { _ = try ProcessExitWatcher(pid: 0) }, "reject zero PID")
        check(rejects { _ = try ProcessExitWatcher(pid: 1) }, "reject init PID")
        check(rejects { _ = try ProcessExitWatcher(pid: getpid()) }, "reject self watch")
        let fixture = URL(fileURLWithPath: "/tmp/Restart Test.app")
        check(rejects { try RestartSupport.validateHelper(parent: getpid(), bundle: fixture, currentBundle: fixture) },
            "helper rejects wrong parent")
        check(rejects { try RestartSupport.validateHelper(parent: getppid(),
            bundle: fixture, currentBundle: URL(fileURLWithPath: "/tmp/Other.app")) }, "helper cannot launch another bundle")
        check(rejects { try RestartSupport.validateHelper(parent: getppid(),
            bundle: URL(fileURLWithPath: "/tmp/not-an-app"), currentBundle: URL(fileURLWithPath: "/tmp/not-an-app")) },
            "helper rejects non-app target")
        check(!rejects { try RestartSupport.validateHelper(parent: getppid(), bundle: fixture, currentBundle: fixture) },
            "helper accepts actual parent and same app path with spaces")
        do {
            let child = Process(), input = Pipe(), output = Pipe()
            child.executableURL = URL(fileURLWithPath: "/bin/sh")
            child.arguments = ["-c", "trap '' TERM; exec \"$1\" \"$2\"", "signal-probe",
                URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path, signalFlag]
            child.standardInput = input
            child.standardOutput = output
            try child.run()
            defer {
                input.fileHandleForWriting.closeFile()
                output.fileHandleForReading.closeFile()
                if child.isRunning { kill(child.processIdentifier, SIGKILL) }
                child.waitUntilExit()
            }
            output.fileHandleForWriting.closeFile()
            input.fileHandleForReading.closeFile()
            var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 5_000) > 0,
                output.fileHandleForReading.readData(ofLength: 6) == Data("RESET\n".utf8) else {
                throw RestartError.helperFailed
            }
            child.terminate()
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            while child.isRunning && ProcessInfo.processInfo.systemUptime < deadline { Thread.sleep(forTimeInterval: 0.01) }
            check(!child.isRunning, "helper remains terminable after inherited SIGTERM ignore")
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            child.waitUntilExit()
            check(child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGTERM,
                "helper cancellation uses normal SIGTERM")
        } catch {
            failures += 1
            FileHandle.standardError.write(Data(("[RESTART-TEST] FAIL signal inheritance " + error.localizedDescription + "\n").utf8))
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("keyline-restart-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let path = directory.appendingPathComponent("instance.lock")
            let input = Pipe(), output = Pipe(), child = Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
            child.arguments = [holderFlag, path.path]
            child.standardInput = input
            child.standardOutput = output
            try child.run()
            defer {
                input.fileHandleForWriting.closeFile()
                output.fileHandleForReading.closeFile()
                if child.isRunning { child.terminate() }
                child.waitUntilExit()
            }
            output.fileHandleForWriting.closeFile()
            input.fileHandleForReading.closeFile()
            var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 5_000) > 0,
                output.fileHandleForReading.readData(ofLength: 7) == Data("LOCKED\n".utf8) else {
                throw RestartError.helperFailed
            }
            check(child.isRunning, "old process alive and holding isolated lock")
            check(rejects { _ = try SingleInstanceLock(url: path) }, "original premature startup reproduces conflict")
            let watcher = try ProcessExitWatcher(pid: child.processIdentifier)
            check(rejects { try watcher.wait(timeout: 0.02) }, "bounded wait cannot launch while parent alive")
            check(child.isRunning, "timeout does not terminate existing instance")
            input.fileHandleForWriting.write(Data([1]))
            try watcher.wait(timeout: 5)
            child.waitUntilExit()
            check(child.terminationStatus == 0, "old process exits normally")
            var acquired: SingleInstanceLock? = try SingleInstanceLock(url: path)
            withExtendedLifetime(acquired) {
                check(rejects { _ = try SingleInstanceLock(url: path) }, "single-instance protection retained after handoff")
            }
            check(true, "new instance acquires lock only after observed old process exit")
            acquired = nil
            let reopened = try SingleInstanceLock(url: path)
            withExtendedLifetime(reopened) { check(true, "lock releases normally after new instance exits") }
        } catch {
            failures += 1
            FileHandle.standardError.write(Data(("[RESTART-TEST] FAIL integration " + error.localizedDescription + "\n").utf8))
        }
        FileHandle.standardError.write(Data("[RESTART-TEST] completed checks=\(count) failures=\(failures)\n".utf8))
        return failures == 0
    }
}
#endif
