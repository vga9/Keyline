import Darwin
import Foundation
import XCTest
import KeylineHIDProtocol
import KeylineHIDHelperInstall
import KeylineHIDHelperCore

private final class FakeAdminRunner: HIDHelperAdminCommandRunning {
    var outcome: HIDHelperAdminOutcome = .success
    var commands: [HIDHelperAdminCommand] = []
    func run(_ command: HIDHelperAdminCommand, completion: @escaping (HIDHelperAdminOutcome) -> Void) {
        commands.append(command)
        completion(outcome)
    }
}

private func installerFixtureBinary(version: String, payload: String = "helper-payload") -> Data {
    var data = Data()
    var magic: UInt32 = 0xFEEDFACF
    var cpuType: UInt32 = 0x0100000C
    var fileType: UInt32 = 2
    withUnsafeBytes(of: &magic) { data.append(contentsOf: $0) }
    withUnsafeBytes(of: &cpuType) { data.append(contentsOf: $0) }
    data.append(Data(repeating: 0, count: 4))
    withUnsafeBytes(of: &fileType) { data.append(contentsOf: $0) }
    data.append(Data(repeating: 0, count: 16))
    data.append(Data(("KEYLINE_HID_HELPER_VERSION=\(version)\0" + payload).utf8))
    return data
}

final class HIDHelperInstallTests: XCTestCase {
    private func makeTempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("keyline-install-test-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func locations(root: URL) -> HIDHelperInstallLocations {
        HIDHelperInstallLocations(
            helper: root.appendingPathComponent("KeylineHIDHelper").path,
            plist: root.appendingPathComponent("local.keyline.mac.hid-helper.plist").path,
            version: root.appendingPathComponent("version").path,
            expectedLabel: HIDHelperConstants.machServiceName,
            expectedProgram: HIDHelperConstants.installedHelperPath,
            expectedMachService: HIDHelperConstants.machServiceName
        )
    }

    private func writePlist(at path: String, program: String = HIDHelperConstants.installedHelperPath) throws {
        let plist: [String: Any] = [
            "Label": HIDHelperConstants.machServiceName,
            "Program": program,
            "MachServices": [HIDHelperConstants.machServiceName: true]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: URL(fileURLWithPath: path))
    }

    func testInstallPolicyCoversAllDetectionStates() {
        XCTAssertEqual(HIDHelperInstallPolicy.evaluate(
            helperExists: false, plistExists: false, plistMatches: false,
            signatureValid: false, installedVersion: nil, expectedVersion: "12509"
        ), .notInstalled)
        XCTAssertEqual(HIDHelperInstallPolicy.evaluate(
            helperExists: true, plistExists: false, plistMatches: false,
            signatureValid: true, installedVersion: "12509", expectedVersion: "12509"
        ), .incomplete)
        XCTAssertEqual(HIDHelperInstallPolicy.evaluate(
            helperExists: true, plistExists: true, plistMatches: false,
            signatureValid: true, installedVersion: "12509", expectedVersion: "12509"
        ), .incomplete)
        XCTAssertEqual(HIDHelperInstallPolicy.evaluate(
            helperExists: true, plistExists: true, plistMatches: true,
            signatureValid: false, installedVersion: "12509", expectedVersion: "12509"
        ), .invalidSignature)
        XCTAssertEqual(HIDHelperInstallPolicy.evaluate(
            helperExists: true, plistExists: true, plistMatches: true,
            signatureValid: true, installedVersion: nil, expectedVersion: "12509"
        ), .outdated(installed: nil, expected: "12509"))
        XCTAssertEqual(HIDHelperInstallPolicy.evaluate(
            helperExists: true, plistExists: true, plistMatches: true,
            signatureValid: true, installedVersion: "12509", expectedVersion: HIDHelperConstants.helperVersion
        ), .outdated(installed: "12509", expected: HIDHelperConstants.helperVersion))
        XCTAssertEqual(HIDHelperInstallPolicy.evaluate(
            helperExists: true, plistExists: true, plistMatches: true,
            signatureValid: true, installedVersion: "12510", expectedVersion: HIDHelperConstants.helperVersion
        ), .outdated(installed: "12510", expected: HIDHelperConstants.helperVersion))
        XCTAssertEqual(HIDHelperInstallPolicy.evaluate(
            helperExists: true, plistExists: true, plistMatches: true,
            signatureValid: true, installedVersion: "12509", expectedVersion: "12509"
        ), .current(version: "12509"))
        XCTAssertEqual(HIDHelperInstallPolicy.evaluate(
            helperExists: true, plistExists: true, plistMatches: true,
            signatureValid: true, installedVersion: HIDHelperConstants.helperVersion, expectedVersion: "12509"
        ), .current(version: HIDHelperConstants.helperVersion))
        XCTAssertTrue(HIDHelperInstallationStatus.current(version: "12509").isCurrent)
        XCTAssertEqual(HIDHelperInstallationStatus.outdated(installed: "12509", expected: HIDHelperConstants.helperVersion).installedVersion, "12509")
        XCTAssertEqual(HIDHelperInstallationStatus.outdated(installed: "12510", expected: HIDHelperConstants.helperVersion),
                       .outdated(installed: "12510", expected: HIDHelperConstants.helperVersion))
        XCTAssertFalse(HIDHelperInstallationStatus.outdated(installed: "12510", expected: HIDHelperConstants.helperVersion).isCurrent)
    }

    func testInstallProbeReadsOnlyFixedTempLocationsAndRejectsSymlinksAndExtraPlistKeys() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let loc = locations(root: root)
        var verified: [String] = []
        var validSignature = true
        let probe = HIDHelperInstallProbe(locations: loc) { path in
            verified.append(path)
            return validSignature
        }
        XCTAssertEqual(probe.status(expectedVersion: "12509"), .notInstalled)
        XCTAssertTrue(verified.isEmpty)

        try Data("helper".utf8).write(to: URL(fileURLWithPath: loc.helper))
        try writePlist(at: loc.plist)
        try Data("12509\n".utf8).write(to: URL(fileURLWithPath: loc.version))
        XCTAssertEqual(probe.status(expectedVersion: "12509"), .current(version: "12509"))
        XCTAssertEqual(verified, [loc.helper])
        XCTAssertEqual(probe.status(expectedVersion: HIDHelperConstants.helperVersion), .outdated(installed: "12509", expected: HIDHelperConstants.helperVersion))
        try Data("12510\n".utf8).write(to: URL(fileURLWithPath: loc.version))
        XCTAssertEqual(probe.status(expectedVersion: HIDHelperConstants.helperVersion), .outdated(installed: "12510", expected: HIDHelperConstants.helperVersion))
        try Data("12509\n".utf8).write(to: URL(fileURLWithPath: loc.version))

        validSignature = false
        XCTAssertEqual(probe.status(expectedVersion: "12509"), .invalidSignature)
        validSignature = true

        try writePlist(at: loc.plist, program: "/tmp/evil")
        XCTAssertEqual(probe.status(expectedVersion: "12509"), .incomplete)
        try writePlist(at: loc.plist)

        for key in ["ProgramArguments", "EnvironmentVariables", "UserName", "KeepAlive", "RunAtLoad",
                    "StandardOutPath", "StandardErrorPath"] {
            var plist: [String: Any] = [
                "Label": HIDHelperConstants.machServiceName,
                "Program": HIDHelperConstants.installedHelperPath,
                "MachServices": [HIDHelperConstants.machServiceName: true]
            ]
            plist[key] = key == "UserName" ? "root" : true
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: URL(fileURLWithPath: loc.plist))
            XCTAssertEqual(probe.status(expectedVersion: "12509"), .incomplete, key)
        }
        try writePlist(at: loc.plist)

        try Data("not-a-version".utf8).write(to: URL(fileURLWithPath: loc.version))
        XCTAssertEqual(probe.status(expectedVersion: "12509"),
                       .outdated(installed: nil, expected: "12509"))
        try Data("12509\n".utf8).write(to: URL(fileURLWithPath: loc.version))

        try FileManager.default.removeItem(atPath: loc.helper)
        let target = root.appendingPathComponent("target")
        try Data("helper".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: URL(fileURLWithPath: loc.helper), withDestinationURL: target)
        XCTAssertEqual(probe.status(expectedVersion: "12509"), .incomplete)
    }

    func testAdminCommandBuilderQuotesPathsRejectsInjectionAndNeverExecutesMutableScript() throws {
        let app = "/Applications/Keyline.app"
        let fingerprint = String(repeating: "A", count: 40)
        let hash = String(repeating: "b", count: 64)
        let command = try HIDHelperAdminCommandBuilder.install(
            appPath: app,
            certificateSHA1: fingerprint.lowercased(),
            version: HIDHelperConstants.helperVersion,
            helperSHA256: hash.uppercased()
        )
        XCTAssertEqual(command.arguments, [
            "install", app, fingerprint, HIDHelperConstants.helperVersion, hash
        ])
        XCTAssertTrue(command.appleScriptSource.hasPrefix("do shell script \""))
        XCTAssertTrue(command.appleScriptSource.hasSuffix("\" with administrator privileges"))
        XCTAssertTrue(command.shellCommand.contains("'/bin/zsh'"))
        XCTAssertTrue(command.shellCommand.contains("'install'"))
        XCTAssertTrue(HIDHelperAdminCommandBuilder.bootstrapBody.contains("HELPER_DIR=\"/Library/PrivilegedHelperTools\""))
        XCTAssertTrue(HIDHelperAdminCommandBuilder.bootstrapBody.contains("req_installer=\"identifier"))
        XCTAssertTrue(HIDHelperAdminCommandBuilder.bootstrapBody.contains("mktemp -d \"$HELPER_DIR/.keyline-bootstrap.XXXXXXXX\""))
        XCTAssertTrue(HIDHelperAdminCommandBuilder.bootstrapBody.contains("codesign --verify --strict -R \"=$req_installer\" \"$stage/KeylineHIDHelperInstall\""))
        XCTAssertTrue(HIDHelperAdminCommandBuilder.bootstrapBody.contains("\"$stage/KeylineHIDHelperInstall\" \"$mode\""))
        XCTAssertFalse(HIDHelperAdminCommandBuilder.bootstrapBody.contains("Contents/Resources/keyline-hid-helper-install.sh"))
        XCTAssertFalse(HIDHelperAdminCommandBuilder.bootstrapBody.contains("do shell script"))
        XCTAssertTrue(HIDHelperAdminCommandBuilder.bootstrapBody.contains("(0|[1-9][0-9]{0,8})"))

        // The generated shell command must parse under zsh without executing anything.
        let syntax = Process()
        syntax.executableURL = URL(fileURLWithPath: "/bin/zsh")
        syntax.arguments = ["-n", "-c", command.shellCommand]
        try syntax.run()
        syntax.waitUntilExit()
        XCTAssertEqual(syntax.terminationStatus, 0)

        let hostile = "/tmp/it's; $(touch /tmp/pwned) \"quoted\"/Keyline.app"
        let quoted = try HIDHelperAdminCommandBuilder.install(
            appPath: hostile,
            certificateSHA1: fingerprint,
            version: HIDHelperConstants.helperVersion,
            helperSHA256: hash
        )
        XCTAssertTrue(quoted.shellCommand.contains("'\\''"))
        XCTAssertTrue(quoted.shellCommand.contains("it'\\''s; $(touch /tmp/pwned) \"quoted\"/Keyline.app'"))
        XCTAssertTrue(quoted.appleScriptSource.contains("\\\"quoted\\\""))
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/tmp/pwned"))

        XCTAssertThrowsError(try HIDHelperAdminCommandBuilder.install(
            appPath: "/tmp/other", certificateSHA1: fingerprint, version: HIDHelperConstants.helperVersion, helperSHA256: hash
        )) { XCTAssertEqual($0 as? HIDHelperAdminCommandError, .invalidAppPath) }
        XCTAssertThrowsError(try HIDHelperAdminCommandBuilder.install(
            appPath: "relative/Keyline.app", certificateSHA1: fingerprint, version: HIDHelperConstants.helperVersion, helperSHA256: hash
        )) { XCTAssertEqual($0 as? HIDHelperAdminCommandError, .invalidPath) }
        XCTAssertThrowsError(try HIDHelperAdminCommandBuilder.install(
            appPath: "/tmp/a\nKeyline.app", certificateSHA1: fingerprint, version: HIDHelperConstants.helperVersion, helperSHA256: hash
        )) { XCTAssertEqual($0 as? HIDHelperAdminCommandError, .invalidPath) }
        XCTAssertThrowsError(try HIDHelperAdminCommandBuilder.install(
            appPath: app, certificateSHA1: String(repeating: "Z", count: 40), version: HIDHelperConstants.helperVersion, helperSHA256: hash
        )) { XCTAssertEqual($0 as? HIDHelperAdminCommandError, .invalidCertificateFingerprint) }
        XCTAssertThrowsError(try HIDHelperAdminCommandBuilder.install(
            appPath: app, certificateSHA1: fingerprint, version: "01", helperSHA256: hash
        )) { XCTAssertEqual($0 as? HIDHelperAdminCommandError, .invalidVersion) }
        XCTAssertThrowsError(try HIDHelperAdminCommandBuilder.install(
            appPath: app, certificateSHA1: fingerprint, version: HIDHelperConstants.helperVersion, helperSHA256: "short"
        )) { XCTAssertEqual($0 as? HIDHelperAdminCommandError, .invalidHelperHash) }

        let uninstall = try HIDHelperAdminCommandBuilder.uninstall(appPath: app, certificateSHA1: fingerprint)
        XCTAssertEqual(uninstall.arguments, ["uninstall", app, fingerprint, "", ""])
        XCTAssertTrue(uninstall.appleScriptSource.contains("with administrator privileges"))
        XCTAssertTrue(HIDHelperAdminCommandBuilder.bootstrapBody.contains("\"$stage/KeylineHIDHelperInstall\" \"$mode\""))
        // Uninstall passes empty version/sha; strict version validation is
        // install-only and uninstall requires those two fields to be empty.
        XCTAssertTrue(HIDHelperAdminCommandBuilder.bootstrapBody.contains(
            "if [[ \"$mode\" == \"install\" ]]; then [[ \"$version\" =~ ^(0|[1-9][0-9]{0,8})(\\.(0|[1-9][0-9]{0,8})){0,2}$ ]] || exit 64;"
        ))
        XCTAssertTrue(HIDHelperAdminCommandBuilder.bootstrapBody.contains(
            "else [[ -z \"$version\" && -z \"$sha\" ]] || exit 64; fi;"
        ))
    }

    func testAdminOutcomeClassificationAndFakeRunnerHook() {
        XCTAssertEqual(HIDHelperAdminOutcomeClassifier.classify(terminationStatus: 0, standardError: ""), .success)
        XCTAssertEqual(HIDHelperAdminOutcomeClassifier.classify(
            terminationStatus: 1, standardError: "execution error: User canceled. (-128)"
        ), .cancelled)
        XCTAssertEqual(HIDHelperAdminOutcomeClassifier.classify(
            terminationStatus: 1, standardError: "AuthorizationCanceled"
        ), .cancelled)
        XCTAssertEqual(HIDHelperAdminOutcomeClassifier.classify(
            terminationStatus: 1, standardError: "errSecUserCanceled"
        ), .cancelled)
        XCTAssertEqual(HIDHelperAdminOutcomeClassifier.classify(
            terminationStatus: 1, standardError: "execution error: Not authorized"
        ), .failed(code: 1))
        let runner = FakeAdminRunner()
        var outcomes: [HIDHelperAdminOutcome] = []
        let command = try! HIDHelperAdminCommandBuilder.uninstall(
            appPath: "/Applications/Keyline.app",
            certificateSHA1: String(repeating: "A", count: 40)
        )
        runner.outcome = .cancelled
        runner.run(command) { outcomes.append($0) }
        XCTAssertEqual(runner.commands, [command])
        XCTAssertEqual(outcomes, [.cancelled])
    }

    // MARK: Privileged installer simulation (temp root, no elevation)

    private struct InstallFixture {
        let root: URL
        let app: URL
        let directories: HIDHelperPrivilegedDirectories
        let environment: HIDHelperPrivilegedEnvironment
        let cert: String
        let version: String
        let helperData: Data
        let hash: String
    }

    private func makeInstallFixture(runLaunchctl: @escaping (HIDHelperLaunchctlAction, String) -> Int32 = { _, _ in 0 },
                                    spawnWatchdog: @escaping (String) -> Bool = { _ in true })
        throws -> InstallFixture {
        let root = try makeTempRoot()
        let app = root.appendingPathComponent("Keyline.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Library/LaunchDaemons"), withIntermediateDirectories: true)
        let version = HIDHelperConstants.helperVersion
        let data = installerFixtureBinary(version: version)
        try data.write(to: app.appendingPathComponent("Contents/MacOS/KeylineHIDHelper"))
        try Data(HIDHelperConstants.expectedDaemonPlistXML.utf8)
            .write(to: app.appendingPathComponent("Contents/Library/LaunchDaemons/\(HIDHelperConstants.daemonPlistName)"))
        let directories = HIDHelperPrivilegedDirectories.testRoot(root.path)
        let env = HIDHelperPrivilegedEnvironment(
            expectedOwnerUID: geteuid(),
            expectedOwnerGID: getegid(),
            verifyCode: { path, requirement in
                !path.isEmpty && requirement.contains("identifier") && requirement.contains("certificate leaf = H\"")
            },
            runLaunchctl: runLaunchctl,
            spawnWatchdog: spawnWatchdog
        )
        return InstallFixture(root: root, app: app, directories: directories, environment: env,
                              cert: String(repeating: "A", count: 40), version: version,
                              helperData: data, hash: HIDHelperBinaryIdentity.sha256Hex(data))
    }

    private func precreateOldInstall(_ fixture: InstallFixture) throws {
        try FileManager.default.createDirectory(atPath: fixture.directories.helperDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: fixture.directories.daemonDirectory, withIntermediateDirectories: true)
        try installerFixtureBinary(version: "12511", payload: "old-helper")
            .write(to: URL(fileURLWithPath: fixture.directories.helperPath))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.directories.helperPath)
        try Data(HIDHelperConstants.expectedDaemonPlistXML.utf8).write(to: URL(fileURLWithPath: fixture.directories.plistPath))
        try Data("12511\n".utf8).write(to: URL(fileURLWithPath: fixture.directories.versionPath))
    }

    func testPrivilegedInstallerInstallsVerifiedRootCopiesAndCleansUp() throws {
        let fixture = try makeInstallFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let installer = HIDHelperPrivilegedInstaller(directories: fixture.directories, environment: fixture.environment)
        let error = installer.install(appPath: fixture.app.path, certificateSHA1: fixture.cert,
                                      expectedVersion: fixture.version, expectedHelperSHA256: fixture.hash)
        XCTAssertNil(error)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: fixture.directories.helperPath)), fixture.helperData)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: fixture.directories.plistPath)),
                       Data(HIDHelperConstants.expectedDaemonPlistXML.utf8))
        XCTAssertEqual(try String(contentsOfFile: fixture.directories.versionPath, encoding: .utf8), HIDHelperConstants.helperVersion + "\n")
        let helperMode = try FileManager.default.attributesOfItem(atPath: fixture.directories.helperPath)[.posixPermissions] as? NSNumber
        XCTAssertEqual(helperMode?.intValue, 0o755)
        let plistMode = try FileManager.default.attributesOfItem(atPath: fixture.directories.plistPath)[.posixPermissions] as? NSNumber
        XCTAssertEqual(plistMode?.intValue, 0o644)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directories.backupDirectory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directories.updatePendingPath))
    }

    func testPrivilegedInstallerRejectsTamperedHelperPlistVersionAndSymlink() throws {
        do {
            let fixture = try makeInstallFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let installer = HIDHelperPrivilegedInstaller(directories: fixture.directories, environment: fixture.environment)
            XCTAssertEqual(installer.install(appPath: fixture.app.path, certificateSHA1: fixture.cert,
                                             expectedVersion: fixture.version,
                                             expectedHelperSHA256: String(repeating: "f", count: 64)),
                           .helperHashMismatch)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directories.helperPath))
        }
        do {
            let fixture = try makeInstallFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            var plist: [String: Any] = [
                "Label": HIDHelperConstants.machServiceName,
                "Program": HIDHelperConstants.installedHelperPath,
                "MachServices": [HIDHelperConstants.machServiceName: true]
            ]
            plist["ProgramArguments"] = ["/bin/evil"]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: fixture.app.appendingPathComponent(
                "Contents/Library/LaunchDaemons/\(HIDHelperConstants.daemonPlistName)"))
            let installer = HIDHelperPrivilegedInstaller(directories: fixture.directories, environment: fixture.environment)
            XCTAssertEqual(installer.install(appPath: fixture.app.path, certificateSHA1: fixture.cert,
                                             expectedVersion: fixture.version, expectedHelperSHA256: fixture.hash),
                           .plistInvalid)
        }
        do {
            let fixture = try makeInstallFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let installer = HIDHelperPrivilegedInstaller(directories: fixture.directories, environment: fixture.environment)
            XCTAssertEqual(installer.install(appPath: fixture.app.path, certificateSHA1: fixture.cert,
                                             expectedVersion: "12509.9", expectedHelperSHA256: fixture.hash),
                           .helperVersionMismatch)
            XCTAssertEqual(installer.install(appPath: fixture.app.path, certificateSHA1: fixture.cert,
                                             expectedVersion: "01", expectedHelperSHA256: fixture.hash),
                           .invalidArguments)
        }
        do {
            let fixture = try makeInstallFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            try precreateOldInstall(fixture)
            try FileManager.default.removeItem(atPath: fixture.directories.helperPath)
            let target = fixture.root.appendingPathComponent("target")
            try Data("evil".utf8).write(to: target)
            try FileManager.default.createSymbolicLink(at: URL(fileURLWithPath: fixture.directories.helperPath),
                                                       withDestinationURL: target)
            let installer = HIDHelperPrivilegedInstaller(directories: fixture.directories, environment: fixture.environment)
            XCTAssertEqual(installer.install(appPath: fixture.app.path, certificateSHA1: fixture.cert,
                                             expectedVersion: fixture.version, expectedHelperSHA256: fixture.hash),
                           .backupFailed)
            XCTAssertTrue((try? FileManager.default.destinationOfSymbolicLink(atPath: fixture.directories.helperPath)) != nil)
        }
        do {
            let fixture = try makeInstallFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let link = fixture.root.appendingPathComponent("Link.app")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.app)
            let installer = HIDHelperPrivilegedInstaller(directories: fixture.directories, environment: fixture.environment)
            XCTAssertEqual(installer.install(appPath: link.path, certificateSHA1: fixture.cert,
                                             expectedVersion: fixture.version, expectedHelperSHA256: fixture.hash),
                           .invalidArguments)
        }
    }

    func testPrivilegedInstallerRollsBackOnBootstrapFailure() throws {
        var bootstrapCalls = 0
        let fixture = try makeInstallFixture(runLaunchctl: { action, _ in
            switch action {
            case .bootout: return 0
            case .bootstrap:
                bootstrapCalls += 1
                return bootstrapCalls == 1 ? 1 : 0
            case .kickstart: return 0
            }
        })
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try precreateOldInstall(fixture)
        let oldHelper = try Data(contentsOf: URL(fileURLWithPath: fixture.directories.helperPath))
        let oldPlist = try Data(contentsOf: URL(fileURLWithPath: fixture.directories.plistPath))
        let oldVersion = try Data(contentsOf: URL(fileURLWithPath: fixture.directories.versionPath))
        let installer = HIDHelperPrivilegedInstaller(directories: fixture.directories, environment: fixture.environment)
        XCTAssertEqual(installer.install(appPath: fixture.app.path, certificateSHA1: fixture.cert,
                                         expectedVersion: fixture.version, expectedHelperSHA256: fixture.hash),
                       .bootstrapFailed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: fixture.directories.helperPath)), oldHelper)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: fixture.directories.plistPath)), oldPlist)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: fixture.directories.versionPath)), oldVersion)
        XCTAssertGreaterThanOrEqual(bootstrapCalls, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directories.backupDirectory))
    }

    func testPrivilegedUninstallRemovesUpdaterLeftoversAndBackup() throws {
        let fixture = try makeInstallFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try precreateOldInstall(fixture)
        try FileManager.default.createDirectory(atPath: fixture.directories.backupDirectory, withIntermediateDirectories: true)
        for path in [fixture.directories.updateStagingPath,
                     fixture.directories.updateBackupPath,
                     fixture.directories.updateBackupVersionPath,
                     fixture.directories.updatePendingPath,
                     fixture.directories.updateVersionTempPath,
                     fixture.directories.backupHelperPath,
                     fixture.directories.backupPlistPath,
                     fixture.directories.backupVersionPath] {
            try Data("leftover".utf8).write(to: URL(fileURLWithPath: path))
        }
        var actions: [HIDHelperLaunchctlAction] = []
        let environment = HIDHelperPrivilegedEnvironment(
            expectedOwnerUID: geteuid(), expectedOwnerGID: getegid(),
            verifyCode: { _, _ in true },
            runLaunchctl: { action, _ in actions.append(action); return 0 },
            spawnWatchdog: { _ in true }
        )
        let installer = HIDHelperPrivilegedInstaller(directories: fixture.directories, environment: environment)
        XCTAssertNil(installer.uninstall())
        XCTAssertEqual(actions, [.bootout])
        for path in [fixture.directories.helperPath, fixture.directories.plistPath,
                     fixture.directories.versionPath, fixture.directories.updateStagingPath,
                     fixture.directories.updateBackupPath, fixture.directories.updateBackupVersionPath,
                     fixture.directories.updatePendingPath, fixture.directories.updateVersionTempPath,
                     fixture.directories.backupDirectory] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: path), path)
        }
    }

    func testPrivilegedUninstallRemovesNonCurrentIncompleteInvalidHelperAndKeepsIdentityInputs() throws {
        let fixture = try makeInstallFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try FileManager.default.createDirectory(atPath: fixture.directories.helperDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: fixture.directories.daemonDirectory, withIntermediateDirectories: true)
        // Abnormal non-current install: invalid helper payload, tampered plist,
        // wrong version marker, update leftovers and backup.
        try FileManager.default.createDirectory(atPath: fixture.directories.backupDirectory, withIntermediateDirectories: true)
        try Data("not-a-signed-helper".utf8).write(to: URL(fileURLWithPath: fixture.directories.backupHelperPath))
        let target = fixture.root.appendingPathComponent("still-owned-target")
        try Data("target".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(atPath: fixture.directories.helperPath,
                                                   withDestinationPath: target.path)
        try Data("<plist><dict><key>Label</key><string>wrong</string></dict></plist>".utf8)
            .write(to: URL(fileURLWithPath: fixture.directories.plistPath))
        try Data("not-a-version\n".utf8).write(to: URL(fileURLWithPath: fixture.directories.versionPath))
        for path in [fixture.directories.updateStagingPath, fixture.directories.updateBackupPath,
                     fixture.directories.updateBackupVersionPath, fixture.directories.updatePendingPath,
                     fixture.directories.updateVersionTempPath, fixture.directories.backupVersionPath] {
            try Data("leftover".utf8).write(to: URL(fileURLWithPath: path))
        }
        var verified: [(String, String)] = []
        var launchctlCalls: [HIDHelperLaunchctlAction] = []
        let environment = HIDHelperPrivilegedEnvironment(
            expectedOwnerUID: geteuid(), expectedOwnerGID: getegid(),
            verifyCode: { path, requirement in
                verified.append((path, requirement))
                return true
            },
            runLaunchctl: { action, _ in launchctlCalls.append(action); return 0 },
            spawnWatchdog: { _ in true }
        )
        let installer = HIDHelperPrivilegedInstaller(directories: fixture.directories, environment: environment)
        XCTAssertNil(installer.uninstall())
        XCTAssertTrue(verified.isEmpty, "uninstall must not trust or require the abnormal installed helper identity")
        XCTAssertEqual(launchctlCalls, [.bootout])
        for path in [fixture.directories.helperPath, fixture.directories.plistPath,
                     fixture.directories.versionPath, fixture.directories.updateStagingPath,
                     fixture.directories.updateBackupPath, fixture.directories.updateBackupVersionPath,
                     fixture.directories.updatePendingPath, fixture.directories.updateVersionTempPath,
                     fixture.directories.backupHelperPath, fixture.directories.backupPlistPath,
                     fixture.directories.backupVersionPath, fixture.directories.backupDirectory] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: path), path)
        }
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "target",
                       "uninstall only removes the symlink, never the link target")
    }

    private struct InstallerFakeCandidateVerifier: HIDHelperCandidateSignatureVerifying {
        func verifyCandidate(atPath path: String) -> Bool { !path.isEmpty }
    }

    private func updatePaths(_ directories: HIDHelperPrivilegedDirectories) -> HIDHelperUpdatePaths {
        HIDHelperUpdatePaths(
            installedHelper: directories.helperPath,
            versionMarker: directories.versionPath,
            stagingHelper: directories.updateStagingPath,
            backupHelper: directories.updateBackupPath,
            versionTemp: directories.updateVersionTempPath,
            daemonPlist: directories.plistPath,
            backupVersion: directories.updateBackupVersionPath,
            pendingMarker: directories.updatePendingPath
        )
    }

    func testProtectedAdminUpdateLeavesPendingBackupForConfirmationAndCleansUp() throws {
        var spawned: [String] = []
        let fixture = try makeInstallFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try precreateOldInstall(fixture)
        let oldHelper = try Data(contentsOf: URL(fileURLWithPath: fixture.directories.helperPath))
        let environment = HIDHelperPrivilegedEnvironment(
            expectedOwnerUID: geteuid(), expectedOwnerGID: getegid(),
            verifyCode: { path, _ in !path.isEmpty },
            runLaunchctl: { _, _ in 0 },
            spawnWatchdog: { path in spawned.append(path); return true }
        )
        let installer = HIDHelperPrivilegedInstaller(directories: fixture.directories, environment: environment)
        XCTAssertNil(installer.install(appPath: fixture.app.path, certificateSHA1: fixture.cert,
                                       expectedVersion: fixture.version, expectedHelperSHA256: fixture.hash))
        XCTAssertEqual(spawned, [fixture.directories.updateBackupPath])
        let paths = updatePaths(fixture.directories)
        XCTAssertTrue(HIDHelperPendingUpdateStore.hasPending(paths))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.backupHelper)), oldHelper)
        XCTAssertEqual(try String(contentsOfFile: paths.backupVersion, encoding: .utf8), "12511\n")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)), fixture.helperData)
        let updater = HIDHelperFileUpdater(paths: paths, currentVersion: fixture.version,
                                           verifier: InstallerFakeCandidateVerifier())
        XCTAssertEqual(updater.confirmPendingUpdateIfHealthy(), .confirmed)
        XCTAssertFalse(HIDHelperPendingUpdateStore.hasPending(paths))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.backupHelper))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.backupVersion))
        XCTAssertEqual(try String(contentsOfFile: paths.versionMarker, encoding: .utf8),
                       fixture.version + "\n")
    }

    func testProtectedAdminUpdateRollsBackWhenNewHelperNeverStartsAndSerializesRepeats() throws {
        var spawned: [String] = []
        let fixture = try makeInstallFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try precreateOldInstall(fixture)
        let oldHelper = try Data(contentsOf: URL(fileURLWithPath: fixture.directories.helperPath))
        let oldVersion = try Data(contentsOf: URL(fileURLWithPath: fixture.directories.versionPath))
        let environment = HIDHelperPrivilegedEnvironment(
            expectedOwnerUID: geteuid(), expectedOwnerGID: getegid(),
            verifyCode: { path, _ in !path.isEmpty },
            runLaunchctl: { _, _ in 0 },
            spawnWatchdog: { path in spawned.append(path); return true }
        )
        let installer = HIDHelperPrivilegedInstaller(directories: fixture.directories, environment: environment)
        XCTAssertNil(installer.install(appPath: fixture.app.path, certificateSHA1: fixture.cert,
                                       expectedVersion: fixture.version, expectedHelperSHA256: fixture.hash))
        let paths = updatePaths(fixture.directories)
        XCTAssertTrue(HIDHelperPendingUpdateStore.hasPending(paths))
        // Duplicate update while pending is active must be rejected without
        // spawning a second watchdog or replacing the pending backup.
        XCTAssertEqual(installer.install(appPath: fixture.app.path, certificateSHA1: fixture.cert,
                                         expectedVersion: fixture.version, expectedHelperSHA256: fixture.hash),
                       .updateInProgress)
        XCTAssertEqual(spawned.count, 1)
        // New helper cannot start: the detached watchdog's rollback path
        // restores the old helper/version and clears pending artifacts.
        XCTAssertTrue(HIDHelperPendingUpdateStore.rollback(paths))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)), oldHelper)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.versionMarker)), oldVersion)
        XCTAssertFalse(HIDHelperPendingUpdateStore.hasPending(paths))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.backupHelper))
        // Repeated rollback is harmless and does not delete the restored helper.
        XCTAssertFalse(HIDHelperPendingUpdateStore.rollback(paths))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)), oldHelper)
    }

    func testProtectedAdminUpdateAbortsBeforeReplacementWhenWatchdogSpawnFails() throws {
        let fixture = try makeInstallFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try precreateOldInstall(fixture)
        let oldHelper = try Data(contentsOf: URL(fileURLWithPath: fixture.directories.helperPath))
        let oldVersion = try Data(contentsOf: URL(fileURLWithPath: fixture.directories.versionPath))
        var launchctlActions: [HIDHelperLaunchctlAction] = []
        let environment = HIDHelperPrivilegedEnvironment(
            expectedOwnerUID: geteuid(), expectedOwnerGID: getegid(),
            verifyCode: { path, _ in !path.isEmpty },
            runLaunchctl: { action, _ in launchctlActions.append(action); return 0 },
            spawnWatchdog: { _ in false }
        )
        let installer = HIDHelperPrivilegedInstaller(directories: fixture.directories, environment: environment)
        XCTAssertEqual(installer.install(appPath: fixture.app.path, certificateSHA1: fixture.cert,
                                         expectedVersion: fixture.version, expectedHelperSHA256: fixture.hash),
                       .protectionFailed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: fixture.directories.helperPath)), oldHelper)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: fixture.directories.versionPath)), oldVersion)
        XCTAssertTrue(launchctlActions.isEmpty)
        XCTAssertFalse(HIDHelperPendingUpdateStore.hasPending(updatePaths(fixture.directories)))
    }

    func testProtectedAdminUpdateSkipsUntrustedOldHelperBackup() throws {
        let fixture = try makeInstallFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try precreateOldInstall(fixture)
        let oldHelperBytes = try Data(contentsOf: URL(fileURLWithPath: fixture.directories.helperPath))
        var spawnCalls = 0
        let environment = HIDHelperPrivilegedEnvironment(
            expectedOwnerUID: geteuid(), expectedOwnerGID: getegid(),
            verifyCode: { path, _ in
                guard path == fixture.directories.helperPath,
                      let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return true }
                return data != oldHelperBytes
            },
            runLaunchctl: { _, _ in 0 },
            spawnWatchdog: { _ in spawnCalls += 1; return true }
        )
        let installer = HIDHelperPrivilegedInstaller(directories: fixture.directories, environment: environment)
        XCTAssertNil(installer.install(appPath: fixture.app.path, certificateSHA1: fixture.cert,
                                       expectedVersion: fixture.version, expectedHelperSHA256: fixture.hash))
        XCTAssertEqual(spawnCalls, 0)
        XCTAssertFalse(HIDHelperPendingUpdateStore.hasPending(updatePaths(fixture.directories)))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: fixture.directories.helperPath)), fixture.helperData)
    }

    func testProtectedAdminUpdateWatchdogTimeoutRestoresOldHelperAndCleansArtifacts() throws {
        let fixture = try makeInstallFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try precreateOldInstall(fixture)
        let oldHelper = try Data(contentsOf: URL(fileURLWithPath: fixture.directories.helperPath))
        let oldVersion = try Data(contentsOf: URL(fileURLWithPath: fixture.directories.versionPath))
        let installer = HIDHelperPrivilegedInstaller(directories: fixture.directories, environment: fixture.environment)
        XCTAssertNil(installer.install(appPath: fixture.app.path, certificateSHA1: fixture.cert,
                                       expectedVersion: fixture.version, expectedHelperSHA256: fixture.hash))
        let paths = updatePaths(fixture.directories)
        var now: TimeInterval = 0
        var logs: [String] = []
        HIDHelperRollbackWatchdog.run(paths: paths, timeout: 15, pollInterval: 1,
                                      now: { now }, sleep: { now += $0 },
                                      log: { logs.append($0) })
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)), oldHelper)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.versionMarker)), oldVersion)
        XCTAssertFalse(HIDHelperPendingUpdateStore.hasPending(paths))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.backupHelper))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.backupVersion))
        XCTAssertTrue(logs.contains("[HID-HELPER] update rolled back reason=healthTimeout"))
        XCTAssertEqual(now, 15)
    }

    func testProtectedAdminUpdateHealthRejectionRestoresOldHelper() throws {
        let fixture = try makeInstallFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try precreateOldInstall(fixture)
        let oldHelper = try Data(contentsOf: URL(fileURLWithPath: fixture.directories.helperPath))
        let oldVersion = try Data(contentsOf: URL(fileURLWithPath: fixture.directories.versionPath))
        let installer = HIDHelperPrivilegedInstaller(directories: fixture.directories, environment: fixture.environment)
        XCTAssertNil(installer.install(appPath: fixture.app.path, certificateSHA1: fixture.cert,
                                       expectedVersion: fixture.version, expectedHelperSHA256: fixture.hash))
        let paths = updatePaths(fixture.directories)
        // New helper starts but fails its health check before confirmation.
        try Data("tampered-new-helper".utf8).write(to: URL(fileURLWithPath: paths.installedHelper))
        let updater = HIDHelperFileUpdater(paths: paths, currentVersion: fixture.version,
                                           verifier: InstallerFakeCandidateVerifier())
        XCTAssertEqual(updater.confirmPendingUpdateIfHealthy(), .rejected)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)), oldHelper)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.versionMarker)), oldVersion)
        XCTAssertFalse(HIDHelperPendingUpdateStore.hasPending(paths))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.backupHelper))
    }

    func testProtectedAdminUpdateConcurrentRollbackIsSerializedAndIdempotent() throws {
        let fixture = try makeInstallFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try precreateOldInstall(fixture)
        let oldHelper = try Data(contentsOf: URL(fileURLWithPath: fixture.directories.helperPath))
        let installer = HIDHelperPrivilegedInstaller(directories: fixture.directories, environment: fixture.environment)
        XCTAssertNil(installer.install(appPath: fixture.app.path, certificateSHA1: fixture.cert,
                                       expectedVersion: fixture.version, expectedHelperSHA256: fixture.hash))
        let paths = updatePaths(fixture.directories)
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "keyline.install.rollback", attributes: .concurrent)
        let lock = NSLock()
        var results: [Bool] = []
        for _ in 0..<2 {
            queue.async(group: group) {
                let result = HIDHelperPendingUpdateStore.rollback(paths)
                lock.lock(); results.append(result); lock.unlock()
            }
        }
        group.wait()
        XCTAssertEqual(results.filter { $0 }.count, 1)
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)), oldHelper)
        XCTAssertFalse(HIDHelperPendingUpdateStore.hasPending(paths))
    }
}
