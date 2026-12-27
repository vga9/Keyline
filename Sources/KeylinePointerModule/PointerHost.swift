import AppKit
import Foundation

public enum PointerHostAvailability: Equatable {
    case missing, moveToApplications(URL?), reopenFromApplications(URL), installed
}

/// Module-scoped bootstrap. Never enables generic IPC or changes host preferences.
/// Only explicit setup may request a bounded, graceful reopen of the verified host.
enum PointerHost {
    enum LoadError: LocalizedError {
        case noCommandChannel(pid: pid_t)
        case hostChanged, quitRefused, quitTimedOut
        var errorDescription: String? {
            switch self {
            case .noCommandChannel: "Hammerspoon does not have an available module-loading channel."
            case .hostChanged: "The Hammerspoon instance changed or is ambiguous. Try again."
            case .quitRefused: "Hammerspoon declined to quit. It was not forcibly stopped."
            case .quitTimedOut: "Hammerspoon did not quit on time. It was not forcibly stopped."
            }
        }
    }

    static let installStagingDirectoryName = "Keyline-Hammerspoon.noindex"
    private static let bundleID = "org.hammerspoon.Hammerspoon"
    private static var installationRoots: [URL] {
        [URL(fileURLWithPath: "/Applications", isDirectory: true),
         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)]
    }

    static func applicationURL() -> URL? { detect().app }
    static func availability() -> PointerHostAvailability { detect().availability }

    private static func detect() -> (availability: PointerHostAvailability, app: URL?) {
        let registered = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { !$0.isTerminated }.map(\.bundleURL)
        return resolve(registered: registered, running: running, applications: installationRoots)
    }

    static func resolve(registered: URL?, running: [URL?], applications: [URL])
        -> (availability: PointerHostAvailability, app: URL?) {
        let insideApplications: (URL) -> Bool = { url in
            let path = url.resolvingSymlinksInPath().standardizedFileURL.path
            return applications.contains { path.hasPrefix($0.resolvingSymlinksInPath().standardizedFileURL.path + "/") }
        }
        let candidates = running.compactMap { $0 } + [registered].compactMap { $0 }
            + applications.map { $0.appendingPathComponent("Hammerspoon.app", isDirectory: true) }
        let installed = candidates.first { insideApplications($0) && isBundlePresent($0) }
        let runningOutside = running.contains { url in
            // A vanished Applications bundle is an uninstall, not a downloaded copy.
            url.map { !insideApplications($0) && !isDiscarded($0) } ?? true
        }
        if runningOutside, let installed { return (.reopenFromApplications(installed), nil) }
        if let installed { return (.installed, installed) }
        if runningOutside || registered.map({ isBundlePresent($0) && !isStage($0) && !isDiscarded($0) }) == true {
            let reveal = ([registered] + running).compactMap { $0 }.first {
                !insideApplications($0) && !isDiscarded($0) && !$0.pathComponents.contains("AppTranslocation") && isBundlePresent($0)
            }
            return (.moveToApplications(reveal), nil)
        }
        return (.missing, nil)
    }

    private static func isStage(_ url: URL) -> Bool {
        url.resolvingSymlinksInPath().pathComponents.contains(installStagingDirectoryName)
    }

    private static func isDiscarded(_ url: URL) -> Bool {
        url.resolvingSymlinksInPath().pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" }
    }

    private static func isBundlePresent(_ url: URL) -> Bool {
        // Bundle metadata can outlive a folder that was just removed.
        FileManager.default.fileExists(atPath: url.appendingPathComponent("Contents/Info.plist").path)
            && Bundle(url: url)?.bundleIdentifier == bundleID
    }

    static func load(root: URL) throws {
        guard let app = applicationURL() else {
            throw PointerModuleError.unsafe("Hammerspoon is not installed.")
        }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "org.hammerspoon.Hammerspoon")
            .filter { !$0.isTerminated }
        if running.isEmpty {
            try launch(app)
            return // The owned init block loads only this module during host startup.
        }
        guard running.count == 1, let host = running.first, matchesHost(host.processIdentifier, app) else {
            throw LoadError.hostChanged
        }
        let cli = app.appendingPathComponent("Contents/Frameworks/hs/hs")
        guard FileManager.default.isExecutableFile(atPath: cli.path) else {
            throw LoadError.noCommandChannel(pid: host.processIdentifier)
        }
        // `-a` exits if the host disappears, rather than presenting the CLI's launch alert.
        // Only EX_UNAVAILABLE permits an automatic reopen; a Lua error or timeout does not.
        do {
            try run(cli, ["-a", "-t", "1", "-q", "-c", loadingCommand(root: root)], timeout: 3)
        } catch CommandError.exitStatus(69) { // EX_UNAVAILABLE, Hammerspoon's IPC registration failure
            throw LoadError.noCommandChannel(pid: host.processIdentifier)
        }
    }

    static func matchesHost(_ pid: pid_t, _ expected: URL) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
              app.bundleIdentifier == "org.hammerspoon.Hammerspoon", let actual = app.bundleURL else { return false }
        return actual.resolvingSymlinksInPath().standardizedFileURL == expected.resolvingSymlinksInPath().standardizedFileURL
    }

    static func reopen(_ app: URL, expectedPID: pid_t, isCancelled: () -> Bool) throws {
        guard !isCancelled() else { throw CancellationError() }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "org.hammerspoon.Hammerspoon")
            .filter { !$0.isTerminated }
        guard running.count == 1, let host = running.first,
              expectedPID == host.processIdentifier, matchesHost(host.processIdentifier, app) else {
            throw LoadError.hostChanged
        }
        let finished = DispatchSemaphore(value: 0)
        let exit = DispatchSource.makeProcessSource(identifier: host.processIdentifier, eventMask: .exit,
                                                    queue: .global(qos: .userInitiated))
        exit.setEventHandler { finished.signal() }
        exit.activate()
        defer { exit.cancel() }
        guard !isCancelled() else { throw CancellationError() }
        guard host.terminate() else { throw LoadError.quitRefused }
        guard finished.wait(timeout: .now() + 8) == .success || host.isTerminated else { throw LoadError.quitTimedOut }
        // Once quit was accepted, restore the host even if the user cancels setup meanwhile.
        try launch(app)
        guard !isCancelled() else { throw CancellationError() }
    }

    private static func launch(_ app: URL) throws {
        try run(URL(fileURLWithPath: "/usr/bin/open"), ["-g", app.path], timeout: 3)
    }

    private enum CommandError: LocalizedError {
        case timedOut, exitStatus(Int32)
        var errorDescription: String? {
            switch self {
            case .timedOut: "The Hammerspoon operation timed out."
            case .exitStatus: "Hammerspoon did not complete the module operation. Try again."
            }
        }
    }

    static func loadingCommand(root: URL) -> String {
        let script = root.appendingPathComponent("keyline-pointer/module.lua").path
        let escaped = script.utf8.map { String(format: "\\x%02x", $0) }.joined()
        return "if KeylinePointer then if KeylinePointer.shutdown then KeylinePointer.shutdown() elseif KeylinePointer.stop then KeylinePointer.stop() end end; KeylinePointer=dofile(\"\(escaped)\")"
    }

    private static func run(_ executable: URL, _ arguments: [String], timeout: TimeInterval) throws {
        let process = Process(); process.executableURL = executable; process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline { Thread.sleep(forTimeInterval: 0.02) }
        if process.isRunning {
            process.terminate()
            throw CommandError.timedOut
        }
        guard process.terminationStatus == 0 else { throw CommandError.exitStatus(process.terminationStatus) }
    }
}
