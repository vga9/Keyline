import Darwin
import Foundation
import KeylineHIDHelperInstall
import KeylineHIDProtocol

// Signed privileged installer invoked by Keyline's administrator-authorized
// bootstrap. Production runs as root and only touches fixed deployment paths.
// --test-root exists solely so unprivileged automated tests can simulate the
// filesystem without elevation; it is rejected when running as root.
private func usage() -> Never {
    FileHandle.standardError.write(Data("Usage: KeylineHIDHelperInstall [--test-root DIR] install <app> <cert-sha1> <version> <helper-sha256> | uninstall\n".utf8))
    exit(64)
}

var arguments = Array(CommandLine.arguments.dropFirst())
var testRoot: String?
if arguments.first == "--test-root" {
    guard arguments.count >= 3 else { usage() }
    testRoot = arguments[1]
    arguments.removeFirst(2)
}
guard let mode = arguments.first else { usage() }

let directories: HIDHelperPrivilegedDirectories
let environment: HIDHelperPrivilegedEnvironment
if let testRoot {
    guard geteuid() != 0, testRoot.hasPrefix("/"), !testRoot.contains("\0") else {
        FileHandle.standardError.write(Data("[KEYLINE-INSTALL] test root rejected\n".utf8))
        exit(77)
    }
    directories = .testRoot(testRoot)
    environment = HIDHelperPrivilegedEnvironment(
        expectedOwnerUID: geteuid(),
        expectedOwnerGID: getegid(),
        verifyCode: { _, _ in true },
        runLaunchctl: { _, _ in 0 },
        spawnWatchdog: { _ in true },
        log: { message in FileHandle.standardError.write(Data((message + "\n").utf8)) }
    )
} else {
    guard geteuid() == 0 else {
        FileHandle.standardError.write(Data("[KEYLINE-INSTALL] root required\n".utf8))
        exit(77)
    }
    directories = .system
    environment = HIDHelperPrivilegedEnvironment.live()
}
let installer = HIDHelperPrivilegedInstaller(directories: directories, environment: environment)

switch mode {
case "install":
    guard arguments.count == 5 else { usage() }
    let error = installer.install(
        appPath: arguments[1],
        certificateSHA1: arguments[2],
        expectedVersion: arguments[3],
        expectedHelperSHA256: arguments[4]
    )
    if let error {
        FileHandle.standardError.write(Data("[KEYLINE-INSTALL] failed reason=\(error.rawValue)\n".utf8))
        exit(70)
    }
    exit(0)
case "uninstall":
    guard arguments.count == 5 else { usage() }
    if let error = installer.uninstall() {
        FileHandle.standardError.write(Data("[KEYLINE-INSTALL] failed reason=\(error.rawValue)\n".utf8))
        exit(70)
    }
    exit(0)
default:
    usage()
}
