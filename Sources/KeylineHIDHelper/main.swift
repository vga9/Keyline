import Darwin
import Foundation
import KeylineHIDProtocol
import KeylineHIDHelperCore

// Minimal privileged HID helper daemon. No commands, shell, dynamic
// configuration or generic HID APIs are exposed. It starts only on demand via
// launchd MachServices and seizes nothing until an authorized client asks.
// Same-identity updates arrive only over authenticated XPC, are bound to a
// declared version/hash and embedded build marker, and are confirmed or rolled
// back across the process restart boundary.
private func spawnRollbackWatchdog(_ paths: HIDHelperUpdatePaths, _ timeout: TimeInterval) -> Bool {
    guard let argument0 = strdup(paths.backupHelper),
          let argument1 = strdup("--rollback-watchdog") else { return false }
    defer { free(argument0); free(argument1) }
    var argv: [UnsafeMutablePointer<CChar>?] = [argument0, argument1, nil]
    var pid: pid_t = 0
    let result = posix_spawn(&pid, paths.backupHelper, nil, nil, &argv, environ)
    return result == 0 && pid > 0
}

private func retainBuildMarker() -> Int {
    HIDHelperConstants.helperVersionMarker.withCString { Int(strlen($0)) }
}
guard retainBuildMarker() >= 32 else {
    HelperLog.write("[HID-HELPER] build marker missing")
    exit(EXIT_FAILURE)
}

if CommandLine.arguments.count == 2, CommandLine.arguments[1] == "--rollback-watchdog" {
    HIDHelperRollbackWatchdog.run(paths: .system, log: { _ in })
    exit(EXIT_SUCCESS)
}
if CommandLine.arguments.count > 1 {
    HelperLog.write("[HID-HELPER] unsupported invocation")
    exit(EXIT_FAILURE)
}

let authorizer = HIDHelperCodeSignatureAuthorizer()
let updater = HIDHelperFileUpdater(
    currentVersion: HIDHelperConstants.helperVersion,
    verifier: HIDHelperStaticCodeVerifier(),
    spawnWatchdog: spawnRollbackWatchdog(_:_:),
    log: HelperLog.write
)
switch updater.confirmPendingUpdateIfHealthy() {
case .confirmed, .noPendingUpdate, .recovered:
    break
case .rejected:
    exit(EXIT_FAILURE)
}
let daemon = HIDHelperXPCDaemon(
    authorizer: authorizer,
    updater: updater,
    log: HelperLog.write,
    onUpdateCommitted: { exit(EXIT_SUCCESS) }
)
daemon.start()

signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
signal(SIGHUP, SIG_IGN)
let signalQueue = DispatchQueue.main
let sources = [SIGTERM, SIGINT, SIGHUP].map { signalNumber -> DispatchSourceSignal in
    let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: signalQueue)
    source.setEventHandler {
        daemon.shutdown()
        exit(EXIT_SUCCESS)
    }
    source.resume()
    return source
}
withExtendedLifetime(sources) {
    RunLoop.main.run()
}
