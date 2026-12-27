import XCTest
import CryptoKit
import Darwin
@testable import KeylinePointerModule

final class PointerModuleTests: XCTestCase {
    var sandbox: URL!
    var root: URL { sandbox.appendingPathComponent("config") }
    var package: URL { sandbox.appendingPathComponent("package") }
    override func setUpWithError() throws {
        sandbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let data = Data("return {}".utf8)
        try data.write(to: package.appendingPathComponent("module.lua"))
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let sourceInputs = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Companions/Hammerspoon/inputs.json")
        let inputs = try Data(contentsOf: sourceInputs)
        try inputs.write(to: package.appendingPathComponent("inputs.json"))
        let inputDigest = SHA256.hash(data: inputs).map { String(format: "%02x", $0) }.joined()
        let manifest: [String: Any] = ["format": 2, "identifier": PointerModule.identifier, "version": "1.0.0", "sha256": digest, "inputsSHA256": inputDigest]
        try JSONSerialization.data(withJSONObject: manifest).write(to: package.appendingPathComponent("manifest.json"))
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: sandbox) }
    func manager(running: Bool = false) -> PointerModule { PointerModule(root: root, hammerspoonRunning: { running },
            loadRuntime: { _ in throw PointerModuleError.unsafe("test host is unavailable") }, acknowledgementTimeout: 0.15) }
    func seed(_ text: String) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: root.appendingPathComponent("init.lua"))
    }
    func initText() throws -> String { try String(contentsOf: root.appendingPathComponent("init.lua"), encoding: .utf8) }
    func testFinderReadyStageIsNotAnInstalledHost() throws {
        func fixture(in parent: URL, identifier: String) throws -> URL {
            let app = parent.appendingPathComponent("Hammerspoon.app", isDirectory: true)
            let contents = app.appendingPathComponent("Contents", isDirectory: true)
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": identifier, "CFBundlePackageType": "APPL"], format: .xml, options: 0)
            try plist.write(to: contents.appendingPathComponent("Info.plist"))
            return app
        }
        let applications = sandbox.appendingPathComponent("Applications")
        let stage = sandbox.appendingPathComponent(PointerHost.installStagingDirectoryName).appendingPathComponent(UUID().uuidString)
        let prepared = try fixture(in: stage, identifier: "org.hammerspoon.Hammerspoon")
        let downloaded = try fixture(in: sandbox.appendingPathComponent("Downloads"), identifier: "org.hammerspoon.Hammerspoon")
        func resolve(_ registered: URL?, _ running: [URL?] = []) -> PointerHostAvailability {
            PointerHost.resolve(registered: registered, running: running, applications: [applications]).availability
        }
        XCTAssertEqual(resolve(prepared), .missing, "staging discovery alone is not installation")
        XCTAssertEqual(resolve(prepared, [prepared]), .moveToApplications(prepared))
        XCTAssertEqual(resolve(downloaded), .moveToApplications(downloaded))
        XCTAssertEqual(resolve(downloaded, [nil]), .moveToApplications(downloaded))
        let installed = try fixture(in: applications, identifier: "org.hammerspoon.Hammerspoon")
        XCTAssertEqual(resolve(prepared), .installed)
        XCTAssertEqual(resolve(downloaded, [downloaded]), .reopenFromApplications(installed))
        XCTAssertEqual(resolve(installed, [installed]), .installed)
        try FileManager.default.removeItem(at: installed)
        XCTAssertEqual(resolve(installed, [installed]), .missing, "stale running identity cannot hide uninstall")
        let trashed = try fixture(in: sandbox.appendingPathComponent(".Trash"), identifier: "org.hammerspoon.Hammerspoon")
        XCTAssertEqual(resolve(trashed, [trashed]), .missing, "a copy in Trash restores the install action")
    }
    func testCleanInstallAndUninstallWithoutExistingInit() throws {
        let module = manager(); try module.install(from: package)
        XCTAssertTrue(module.installed); XCTAssertFalse(try module.configuration().enabled)
        XCTAssertEqual(try initText(), PointerModule.block)
        try module.uninstall()
        XCTAssertFalse(module.installed)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }
    func testPreservesExistingInitExactlyIncludingMissingNewline() throws {
        for original in ["print('hello')", "-- user config\n", ""] {
            try seed(original)
            let module = manager(); try module.install(from: package)
            try module.uninstall(); XCTAssertEqual(try initText(), original)
        }
    }
    func testPreservesEditsOutsideLoaderAndOtherFiles() throws {
        try seed("-- existing\n")
        let module = manager(); try module.install(from: package)
        let other = root.appendingPathComponent("other.lua"); try Data("user".utf8).write(to: other)
        try Data((try initText() + "-- added later\n").utf8).write(to: root.appendingPathComponent("init.lua"))
        try module.uninstall()
        XCTAssertEqual(try initText(), "-- existing\n-- added later\n")
        XCTAssertEqual(try String(contentsOf: other), "user")
    }
    func testModifiedLoaderRefusesRemovalWithoutDeleting() throws {
        let module = manager(); try module.install(from: package)
        let changed = try initText().replacingOccurrences(of: "local path", with: "local customPath")
        try Data(changed.utf8).write(to: root.appendingPathComponent("init.lua"))
        XCTAssertThrowsError(try module.uninstall()); XCTAssertTrue(module.installed)
        XCTAssertEqual(try initText(), changed)
    }
    func testUnownedFilesRefuseRecursiveDeletion() throws {
        let module = manager(); try module.install(from: package)
        try Data("user".utf8).write(to: module.directory.appendingPathComponent("custom.lua"))
        XCTAssertThrowsError(try module.uninstall()); XCTAssertTrue(module.installed)
    }
    func testModifiedPayloadRefusesUpdateAndRemoval() throws {
        let module = manager(); try module.install(from: package)
        try Data("custom code".utf8).write(to: module.directory.appendingPathComponent("module.lua"))
        XCTAssertThrowsError(try module.install(from: package))
        XCTAssertThrowsError(try module.uninstall()); XCTAssertTrue(module.installed)
    }
    func testChecksumMismatchHasNoInstallationSideEffects() throws {
        try Data("tampered".utf8).write(to: package.appendingPathComponent("module.lua"))
        XCTAssertThrowsError(try manager().install(from: package))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }
    func testSymlinkPayloadRejected() throws {
        let url = package.appendingPathComponent("module.lua")
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: package.appendingPathComponent("manifest.json"))
        XCTAssertThrowsError(try manager().inspect(package))
    }
    func testUnmanagedDirectoryAndSymlinkInitNotOverwritten() throws {
        try FileManager.default.createDirectory(at: manager().directory, withIntermediateDirectories: true)
        XCTAssertThrowsError(try manager().install(from: package))
        try FileManager.default.removeItem(at: manager().directory)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("init.lua"), withDestinationURL: package.appendingPathComponent("module.lua"))
        XCTAssertThrowsError(try manager().install(from: package))
    }
    func testExplicitConfigurationPreservesSignalsSpeedAndRefreshesRevision() throws {
        let module = manager(); try module.install(from: package)
        var config = try module.configuration(); let old = config.revision
        config.enabled = true; config.speed = 800; config.signals = .hyper
        try acknowledgingManager().configure(config)
        let actual = try module.configuration()
        XCTAssertTrue(actual.enabled); XCTAssertEqual(actual.speed, 800); XCTAssertEqual(actual.signals, .hyper)
        XCTAssertNotEqual(actual.revision, old); XCTAssertNotNil(module.state())
    }
    func testInvalidSpeedRejectedWithoutChangingConfig() throws {
        let module = manager(); try module.install(from: package)
        let before = try module.configuration()
        for speed in [0.0, -1.0, .infinity, .nan, 1501] {
            var next = before; next.speed = speed
            XCTAssertThrowsError(try module.configure(next)); XCTAssertEqual(try module.configuration(), before)
        }
    }
    func testUpdateKeepsOneLoaderAndPreferencesButDoesNotAutoEnable() throws {
        let module = manager(); try module.install(from: package)
        var config = try module.configuration(); config.speed = 900; config.signals = .hyper; config.enabled = true
        try acknowledgingManager().configure(config); try module.install(from: package)
        XCTAssertEqual(try initText(), PointerModule.block)
        let updated = try module.configuration()
        XCTAssertEqual(updated.speed, 900); XCTAssertEqual(updated.signals, .hyper); XCTAssertFalse(updated.enabled)
        try module.uninstall()
    }
    func testCannotClaimCleanRemovalWhileLiveModuleIsUnknown() throws {
        let module = manager(); try module.install(from: package)
        XCTAssertThrowsError(try manager(running: true).uninstall())
        XCTAssertTrue(module.installed); XCTAssertEqual(try initText(), PointerModule.block)
    }
    func testRepeatedUninstallFailsClearlyAndReinstallWorks() throws {
        let module = manager(); try module.install(from: package); try module.uninstall()
        XCTAssertNoThrow(try module.uninstall())
        try module.install(from: package); try module.uninstall()
    }
    func testExistingUnmanagedPointerLoaderRejected() throws {
        try seed("KeylinePointer = dofile('my.lua')\n")
        XCTAssertThrowsError(try manager().install(from: package))
        XCTAssertEqual(try initText(), "KeylinePointer = dofile('my.lua')\n")
    }
    func writeState(_ module: PointerModule, revision: String, enabled: Bool = true,
                    timestamp: Double = Date().timeIntervalSince1970, stopped: Bool = false,
                    instance: String = "test-instance", accessibility: Bool = true, keys: Int? = nil,
                    pid: pid_t = getpid(), tap: Bool? = nil) throws {
        var state: [String: Any] = ["timestamp": timestamp, "pid": pid, "revision": revision,
            "enabled": enabled, "stopped": stopped, "tap": tap ?? enabled, "held": enabled ? 1 : 0, "mouse": enabled ? 1 : 0,
            "accessibility": accessibility, "secureInput": false, "excluded": false, "version": "1.0.0", "instance": instance, "controlProtocol": 2]
        if let keys { state["keys"] = keys }
        // Match the Lua host's publication protocol. Foundation's .atomic can
        // create unowned state.json.sb-* siblings during the ownership check.
        let staging = module.directory.appendingPathComponent("state.json.tmp")
        let destination = module.directory.appendingPathComponent("state.json")
        try JSONSerialization.data(withJSONObject: state).write(to: staging)
        if rename(staging.path, destination.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
    func testHostKeyCounterIsOptionalAndReadWithoutInputContents() throws {
        let module = manager(); try module.install(from: package)
        let revision = try module.configuration().revision
        try writeState(module, revision: revision, enabled: false)
        XCTAssertNil(module.snapshot().state?.keys)
        try writeState(module, revision: revision, enabled: false, keys: 0)
        XCTAssertEqual(module.snapshot().state?.keys, 0)
        try writeState(module, revision: revision, keys: 8)
        XCTAssertEqual(module.snapshot().state?.keys, 8)
    }

    func testLiveRemovalRequiresAndWaitsForExactReleaseAcknowledgement() throws {
        let module = manager(); try module.install(from: package)
        try writeState(module, revision: try module.configuration().revision)
        let acknowledged = expectation(description: "live module releases its own inputs")
        DispatchQueue.global().async {
            for _ in 0..<100 {
                if let config = try? module.configuration(), config.uninstall {
                    do { try self.writeState(module, revision: config.revision, enabled: false, stopped: true) }
                    catch { XCTFail("Cannot acknowledge: \(error)") }
                    acknowledged.fulfill(); return
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        try manager(running: true).uninstall()
        wait(for: [acknowledged], timeout: 3)
        XCTAssertFalse(module.installed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("init.lua").path))
    }
    func testStaleStatusNeverClaimsAnActiveModule() throws {
        let module = manager(); try module.install(from: package)
        try writeState(module, revision: try module.configuration().revision, timestamp: Date().timeIntervalSince1970 - 3)
        XCTAssertNil(module.state())
        try writeState(module, revision: try module.configuration().revision)
        XCTAssertNotNil(module.state())
    }
    func testCompatiblePackageUpdateDoesNotRequireHostVersionMatch() throws {
        var manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: package.appendingPathComponent("manifest.json"))) as! [String: Any]
        manifest["version"] = "1.2.3"
        try JSONSerialization.data(withJSONObject: manifest).write(to: package.appendingPathComponent("manifest.json"))
        let module = manager(); try module.install(from: package)
        XCTAssertEqual(module.installedVersion(), "1.2.3")
        try module.uninstall()
    }

    func testStoppedModuleCanBeRemovedAfterHeartbeatExpires() throws {
        let module = manager(); try module.install(from: package)
        try writeState(module, revision: try module.configuration().revision, enabled: false,
                       timestamp: Date().timeIntervalSince1970 - 20, stopped: true)
        try manager(running: true).uninstall()
        XCTAssertFalse(module.installed)
    }

    func testActiveSessionMustPublishIdentityMigrationBeforeConnectSucceeds() throws {
        let module = manager(); try module.install(from: package)
        let host = sandbox.appendingPathComponent("FixtureHost.app")
        var old = try module.configuration()
        old.enabled = true; old.hostInstance = "test-instance"; old.hostBundlePath = host.path
        old.excludedApplications = [PointerIdentityCompatibility.oldSelfIdentifier, "com.example.Editor"]
        let file = module.directory.appendingPathComponent("config.json")
        try JSONEncoder().encode(old).write(to: file)
        try writeState(module, revision: old.revision)
        let oldRevision = old.revision
        let stop = DispatchSemaphore(value: 0), writer = DispatchGroup()
        DispatchQueue.global().async(group: writer) {
            while stop.wait(timeout: .now()) == .timedOut {
                if let bytes = try? Data(contentsOf: file),
                   let saved = try? JSONDecoder().decode(PointerConfiguration.self, from: bytes), saved.revision != oldRevision {
                    XCTAssertEqual(saved.excludedApplications, ["local.keyline.mac", "com.example.Editor"])
                    try? self.writeState(module, revision: saved.revision)
                    return
                }
                Thread.sleep(forTimeInterval: 0.002)
            }
        }
        defer { stop.signal(); writer.wait() }
        let client = PointerModule(root: root, hammerspoonRunning: { true }, loadRuntime: { _ in XCTFail("live host must not reload") },
            acknowledgementTimeout: 0.5, hostApplication: { host }, matchesHost: { pid, url in pid == getpid() && url == host })
        XCTAssertEqual(try client.connectBundled(package: package), .enabled)
        let saved = try JSONDecoder().decode(PointerConfiguration.self, from: Data(contentsOf: file))
        XCTAssertEqual(saved.excludedApplications, ["local.keyline.mac", "com.example.Editor"])
        XCTAssertNotEqual(saved.revision, oldRevision)
        XCTAssertEqual(module.state()?.revision, saved.revision)
    }

    func testIdentityMigrationWithoutAcknowledgementRevokesPendingEnable() throws {
        let module = manager(); try module.install(from: package)
        let host = sandbox.appendingPathComponent("FixtureHost.app")
        var old = try module.configuration()
        old.enabled = true; old.hostInstance = "test-instance"; old.hostBundlePath = host.path
        old.excludedApplications = [PointerIdentityCompatibility.oldSelfIdentifier]
        try JSONEncoder().encode(old).write(to: module.directory.appendingPathComponent("config.json"))
        try writeState(module, revision: old.revision)
        let client = PointerModule(root: root, hammerspoonRunning: { true }, loadRuntime: { _ in XCTFail("live host must not reload") },
            acknowledgementTimeout: 0.04, hostApplication: { host }, matchesHost: { pid, url in pid == getpid() && url == host })
        XCTAssertThrowsError(try client.connectBundled(package: package))
        XCTAssertFalse(try module.configuration().enabled)
    }

    func testIdentityMigrationOnlyReplacesOldSelfExclusion() throws {
        let old = PointerIdentityCompatibility.oldSelfIdentifier
        XCTAssertEqual(PointerIdentityCompatibility.exclusions([]), [])
        XCTAssertEqual(PointerIdentityCompatibility.exclusions(["com.example.Editor"]), ["com.example.Editor"])
        XCTAssertEqual(PointerIdentityCompatibility.exclusions([old, "com.example.Editor", "local.keyline.mac"]),
                       ["local.keyline.mac", "com.example.Editor"])
        let module = manager(); try module.install(from: package)
        var config = try module.configuration()
        config.excludedApplications = [old, "com.example.Editor"]
        let file = module.directory.appendingPathComponent("config.json")
        try JSONEncoder().encode(config).write(to: file)
        let original = try Data(contentsOf: file)
        let migrated = try module.configuration()
        XCTAssertEqual(migrated.excludedApplications, ["local.keyline.mac", "com.example.Editor"])
        XCTAssertEqual(migrated.enabled, config.enabled)
        XCTAssertEqual(migrated.revision, config.revision)
        XCTAssertEqual(try Data(contentsOf: file), original, "reading never starts or reconfigures the host")
    }

    func testExcludedApplicationsAreModuleConfigAndValidated() throws {
        let module = manager(); try module.install(from: package)
        var config = try module.configuration()
        XCTAssertEqual(config.excludedApplications, ["local.keyline.mac"])
        config.excludedApplications = ["com.example.Editor"]
        try module.configure(config)
        XCTAssertEqual(try module.configuration().excludedApplications, ["com.example.Editor"])
        config.excludedApplications = ["../not-an-app"]
        XCTAssertThrowsError(try module.configure(config))
        XCTAssertEqual(try module.configuration().excludedApplications, ["com.example.Editor"])
    }
    func testTemporaryFilesMustNeverBeSymlinksOrDirectories() throws {
        let module = manager(); try module.install(from: package)
        try FileManager.default.createDirectory(at: module.directory.appendingPathComponent("state.json.tmp"), withIntermediateDirectories: false)
        XCTAssertThrowsError(try module.uninstall())
        XCTAssertTrue(module.installed)
    }

    func testEnableMustNotReportSuccessWithoutRuntimeAcknowledgement() throws {
        let module = manager(); try module.install(from: package)
        var value = try module.configuration(); value.enabled = true
        XCTAssertThrowsError(try manager(running: true).configure(value),
                             "Writing enabled=true cannot restart a stopped runtime")
        XCTAssertFalse(try module.configuration().enabled, "Failed startup must not leave a latent enable request")
    }

    func acknowledgingManager() -> PointerModule {
        PointerModule(root: root, hammerspoonRunning: { true }, loadRuntime: { _ in
            let module = self.manager()
            try self.writeState(module, revision: module.configuration().revision)
        }, acknowledgementTimeout: 0.2)
    }
    func testBundledEnableWithNoHostDoesNotTouchConfiguration() throws {
        let client = PointerModule(root: root, loadRuntime: { _ in XCTFail("must not start a missing host") },
                                   hostApplication: { nil })
        XCTAssertThrowsError(try client.setBundledEnabled(true, package: package))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testSettingsFirstSetupStagesWithoutLaunchingAndExposesPermissionBeforeEnable() throws {
        let client = PointerModule(root: root, hammerspoonRunning: { true }, loadRuntime: { _ in
            XCTFail("preparing or enabling from settings must not launch Hammerspoon")
        }, acknowledgementTimeout: 0.5, hostApplication: { self.sandbox.appendingPathComponent("FakeHammerspoon.app") })
        XCTAssertEqual(client.snapshot().setup, .prepare)
        try client.prepareBundled(package: package)
        XCTAssertEqual(client.snapshot().setup, .load)
        XCTAssertThrowsError(try client.setBundledEnabled(true, package: package, allowBootstrap: false))
        let revision = try client.configuration().revision
        try writeState(client, revision: revision, enabled: false, accessibility: false)
        XCTAssertEqual(client.snapshot().setup, .authorize)
        XCTAssertThrowsError(try client.setBundledEnabled(true, package: package, allowBootstrap: false))
        XCTAssertFalse(try client.configuration().enabled)
        XCTAssertEqual(try client.configuration().revision, revision)
        try writeState(client, revision: revision, enabled: false, accessibility: true)
        XCTAssertEqual(client.snapshot().setup, .ready)
        let acknowledged = expectation(description: "the already loaded host acknowledges enable")
        DispatchQueue.global().async {
            defer { acknowledged.fulfill() }
            for _ in 0..<80 {
                if let config = try? client.configuration(), config.enabled {
                    do { try self.writeState(client, revision: config.revision) }
                    catch { XCTFail("Cannot write fake host state: \(error)") }
                    return
                }
                Thread.sleep(forTimeInterval: 0.005)
            }
            XCTFail("Host did not receive an enable request")
        }
        XCTAssertNoThrow(try client.setBundledEnabled(true, package: package, allowBootstrap: false))
        wait(for: [acknowledged], timeout: 1)
        XCTAssertEqual(client.snapshot().condition, .active)
    }

    func testExplicitConnectRestartsRunningHostWithoutChannelAndWaitsForPermission() throws {
        let userConfig = "-- unrelated scripts stay here\n"
        try seed(userConfig)
        let config = manager()
        let host = sandbox.appendingPathComponent("FixtureHost.app")
        var loadCalls = 0, reopens = 0
        let client = PointerModule(root: root, hammerspoonRunning: { true }, loadRuntime: { _ in
            loadCalls += 1
            throw PointerHost.LoadError.noCommandChannel(pid: getppid())
        }, acknowledgementTimeout: 0.08, hostApplication: { host }, reopenRuntime: { target, pid, _ in
            XCTAssertEqual(target, host); XCTAssertEqual(pid, getppid())
            reopens += 1
            try self.writeState(config, revision: config.configuration().revision, enabled: false,
                                instance: "new-session", accessibility: false)
        }, matchesHost: { pid, target in pid == getpid() && target == host })
        XCTAssertEqual(try client.connectBundled(package: package), .awaitingPermission(instance: "new-session"))
        XCTAssertEqual(loadCalls, 1); XCTAssertEqual(reopens, 1)
        XCTAssertFalse(try client.configuration().enabled)
        XCTAssertEqual(try initText(), userConfig + PointerModule.block)
        XCTAssertEqual(try client.connectBundled(package: package), .awaitingPermission(instance: "new-session"))
        XCTAssertEqual(loadCalls, 1); XCTAssertEqual(reopens, 1)
    }

    func testExplicitConnectRequiresNewProcessAfterReopen() throws {
        let storage = manager()
        let host = sandbox.appendingPathComponent("FixtureHost.app")
        let client = PointerModule(root: root, hammerspoonRunning: { true }, loadRuntime: { _ in
            throw PointerHost.LoadError.noCommandChannel(pid: getpid())
        }, acknowledgementTimeout: 0.08, hostApplication: { host }, reopenRuntime: { _, _, _ in
            try self.writeState(storage, revision: storage.configuration().revision, enabled: false, instance: "new-instance-old-process")
        }, matchesHost: { pid, target in pid == getpid() && target == host })
        XCTAssertThrowsError(try client.connectBundled(package: package))
        XCTAssertFalse(try client.configuration().enabled)
    }

    func testExplicitConnectColdLaunchAndIdempotentActiveAcknowledgement() throws {
        let storage = manager()
        let host = sandbox.appendingPathComponent("FixtureHost.app")
        let done = expectation(description: "same host applies enabled revision")
        var launches = 0
        let client = PointerModule(root: root, hammerspoonRunning: { false }, loadRuntime: { _ in
            launches += 1
            try self.writeState(storage, revision: storage.configuration().revision, enabled: false)
            DispatchQueue.global().async {
                defer { done.fulfill() }
                let deadline = ProcessInfo.processInfo.systemUptime + 1
                while ProcessInfo.processInfo.systemUptime < deadline {
                    if let config = try? storage.configuration(), config.enabled {
                        XCTAssertEqual(config.hostInstance, "test-instance")
                        XCTAssertEqual(config.hostBundlePath, host.path)
                        do { try self.writeState(storage, revision: config.revision) }
                        catch { XCTFail("failed writing fixture state: \(error)") }
                        return
                    }
                    Thread.sleep(forTimeInterval: 0.005)
                }
                XCTFail("no enabled revision to acknowledge")
            }
        }, acknowledgementTimeout: 1, hostApplication: { host }, reopenRuntime: { _, _, _ in XCTFail("unexpected reopen") },
           matchesHost: { pid, target in pid == getpid() && target == host })
        XCTAssertEqual(try client.connectBundled(package: package), .enabled)
        wait(for: [done], timeout: 2)
        let activeConfig = try client.configuration()
        XCTAssertEqual(try client.connectBundled(package: package), .enabled)
        XCTAssertEqual(try client.configuration(), activeConfig)
        XCTAssertEqual(launches, 1)
        XCTAssertEqual(client.snapshot().condition, .active)
        try writeState(storage, revision: activeConfig.revision, tap: false)
        XCTAssertThrowsError(try client.connectBundled(package: package))
        XCTAssertFalse(try client.configuration().enabled, "a matching revision alone is not a listener ACK")
    }

    func testExplicitConnectPermissionReturnIsScopedAndDenialRemainsDisabled() throws {
        let storage = manager(); try storage.install(from: package)
        let host = sandbox.appendingPathComponent("FixtureHost.app")
        let config = try storage.configuration()
        try writeState(storage, revision: config.revision, enabled: false, instance: "before-grant", accessibility: false, pid: getppid())
        var reopens = 0
        let client = PointerModule(root: root, hammerspoonRunning: { true }, loadRuntime: { _ in XCTFail("unexpected load") },
           acknowledgementTimeout: 0.2, hostApplication: { host }, reopenRuntime: { target, pid, _ in
            XCTAssertEqual(target, host); XCTAssertEqual(pid, getppid()); reopens += 1
            try self.writeState(storage, revision: config.revision, enabled: false, instance: "after-reopen", accessibility: false)
        }, matchesHost: { pid, target in (pid == getpid() || pid == getppid()) && target == host })
        XCTAssertThrowsError(try client.connectBundled(package: package, permissionReturn: .confirmed(instance: "stale")))
        XCTAssertEqual(try client.connectBundled(package: package, permissionReturn: .observed(instance: "before-grant")),
                       .awaitingPermission(instance: "before-grant"))
        XCTAssertEqual(reopens, 0)
        XCTAssertEqual(try client.connectBundled(package: package, permissionReturn: .confirmed(instance: "before-grant")),
                       .awaitingPermission(instance: "after-reopen"))
        XCTAssertEqual(reopens, 1)
        XCTAssertFalse(try client.configuration().enabled)
    }

    func testExplicitConnectDoesNotRestartAfterAmbiguousLoadError() throws {
        let host = sandbox.appendingPathComponent("FixtureHost.app")
        let client = PointerModule(root: root, hammerspoonRunning: { true }, loadRuntime: { _ in
            throw PointerModuleError.unsafe("Fixture: host lacks a valid acknowledgement after a Lua error")
        }, acknowledgementTimeout: 0.08, hostApplication: { host }, reopenRuntime: { _, _, _ in XCTFail("unexpected reopen") },
           matchesHost: { _, _ in false })
        XCTAssertThrowsError(try client.connectBundled(package: package))
        XCTAssertFalse(try client.configuration().enabled)
    }

    func testExplicitConnectCancellationBeforeStagingHasNoSideEffects() throws {
        let client = PointerModule(root: root, hammerspoonRunning: { false }, loadRuntime: { _ in XCTFail("unexpected launch") },
                                   hostApplication: { XCTFail("unexpected lookup"); return nil })
        XCTAssertThrowsError(try client.connectBundled(package: package, isCancelled: { true })) {
            XCTAssertTrue($0 is CancellationError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testExplicitConnectDoesNotEnableAfterHostRefusesQuit() throws {
        let userConfig = "-- untouched user content\n"
        try seed(userConfig)
        let host = sandbox.appendingPathComponent("FixtureHost.app")
        let client = PointerModule(root: root, hammerspoonRunning: { true }, loadRuntime: { _ in
            throw PointerHost.LoadError.noCommandChannel(pid: getpid())
        }, acknowledgementTimeout: 0.07, hostApplication: { host }, reopenRuntime: { _, _, _ in
            throw PointerHost.LoadError.quitRefused
        }, matchesHost: { _, _ in false })
        XCTAssertThrowsError(try client.connectBundled(package: package)) {
            guard case PointerHost.LoadError.quitRefused = $0 else { return XCTFail("unexpected error: \($0)") }
        }
        XCTAssertFalse(try client.configuration().enabled)
        let stoppedHost = manager()
        try stoppedHost.uninstall()
        XCTAssertEqual(try initText(), userConfig)
    }

    func testExplicitConnectCancellationRevokesOnlyItsEnable() throws {
        let storage = manager(); try storage.install(from: package)
        let host = sandbox.appendingPathComponent("FixtureHost.app")
        let config = try storage.configuration()
        try writeState(storage, revision: config.revision, enabled: false)
        let client = PointerModule(root: root, hammerspoonRunning: { true }, loadRuntime: { _ in XCTFail("unexpected load") },
           hostApplication: { host }, reopenRuntime: { _, _, _ in XCTFail("unexpected reopen") },
           matchesHost: { pid, target in pid == getpid() && target == host })
        XCTAssertThrowsError(try client.connectBundled(package: package, isCancelled: { (try? storage.configuration().enabled) == true })) {
            XCTAssertTrue($0 is CancellationError)
        }
        let after = try client.configuration()
        XCTAssertFalse(after.enabled); XCTAssertNotEqual(after.revision, config.revision)
        XCTAssertEqual(after.signals, config.signals); XCTAssertEqual(after.speed, config.speed)
    }

    func testFirstBundledEnableInstallsOnlyOwnedFilesAndBindsToAcknowledgingHost() throws {
        try checkFirstBundledEnable(loaderReportsError: false)
    }

    func testFirstBundledEnableAcceptsHostThatLoadedDespiteUnavailableLoadingChannel() throws {
        try checkFirstBundledEnable(loaderReportsError: true)
    }

    func testFirstBundledEnableStillReportsLoadingFailureWithoutHostAcknowledgement() throws {
        let client = PointerModule(root: root, hammerspoonRunning: { true }, loadRuntime: { _ in
            throw PointerModuleError.unsafe("Fixture: local loading channel unavailable")
        }, acknowledgementTimeout: 0.1, hostApplication: { self.sandbox.appendingPathComponent("FakeHammerspoon.app") })
        XCTAssertThrowsError(try client.setBundledEnabled(true, package: package)) {
            XCTAssertEqual($0.localizedDescription, "Fixture: local loading channel unavailable")
        }
        XCTAssertFalse(try client.configuration().enabled)
    }

    private func checkFirstBundledEnable(loaderReportsError: Bool) throws {
        let module = manager()
        let host = sandbox.appendingPathComponent("FakeHammerspoon.app")
        try seed("-- unrelated scripts stay here\n")
        let acknowledged = expectation(description: "host acknowledges session-bound enable")
        let client = PointerModule(root: root, hammerspoonRunning: { true }, loadRuntime: { _ in
            let disabled = try module.configuration()
            XCTAssertFalse(disabled.enabled, "staging is not enabling")
            try self.writeState(module, revision: disabled.revision, enabled: false)
            DispatchQueue.global().async {
                for _ in 0..<100 {
                    if let config = try? module.configuration(), config.enabled {
                        try? self.writeState(module, revision: config.revision)
                        acknowledged.fulfill(); return
                    }
                    Thread.sleep(forTimeInterval: 0.005)
                }
            }
            if loaderReportsError { throw PointerModuleError.unsafe("Fixture: local loading channel unavailable") }
        }, acknowledgementTimeout: 0.5, hostApplication: { host })
        try client.setBundledEnabled(true, package: package)
        wait(for: [acknowledged], timeout: 1)
        let config = try module.configuration()
        XCTAssertEqual(config.hostInstance, "test-instance")
        XCTAssertEqual(config.hostBundlePath, host.path)
        XCTAssertEqual(module.snapshot().condition, .active)
        XCTAssertEqual(try initText(), "-- unrelated scripts stay here\n" + PointerModule.block)
        try writeState(module, revision: config.revision, enabled: false, instance: "restarted-host")
        XCTAssertEqual(module.snapshot().condition, .disabled)
    }

    func testEnableOfFullyStoppedRuntimeLoadsAndAcknowledgesNewInstance() throws {
        let module = manager(); try module.install(from: package)
        try writeState(module, revision: module.configuration().revision, enabled: false, stopped: true)
        let result = try acknowledgingManager().setEnabled(true)
        XCTAssertEqual(result.condition, .active)
        XCTAssertEqual(result.state?.revision, try module.configuration().revision)
    }
    func testDisableWaitsForReleasedInputsAndKeepsManagementAlive() throws {
        let module = manager(); try module.install(from: package)
        _ = try acknowledgingManager().setEnabled(true)
        let ack = expectation(description: "disabled converter with live management")
        DispatchQueue.global().async {
            for _ in 0..<100 {
                if let config = try? module.configuration(), !config.enabled {
                    try? self.writeState(module, revision: config.revision, enabled: false)
                    ack.fulfill(); return
                }
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        let result = try manager(running: true).setEnabled(false)
        wait(for: [ack], timeout: 1)
        XCTAssertEqual(result.condition, .disabled)
        XCTAssertFalse(result.state!.stopped)
    }
    func testMismatchedAcknowledgementCannotReportEnabledAndIsRevoked() throws {
        let module = manager(); try module.install(from: package)
        let client = PointerModule(root: root, hammerspoonRunning: { true }, loadRuntime: { _ in
            try self.writeState(module, revision: "old-request")
        }, acknowledgementTimeout: 0.05)
        XCTAssertThrowsError(try client.setEnabled(true))
        XCTAssertFalse(try module.configuration().enabled)
        XCTAssertNotEqual(module.snapshot().condition, .active)
    }
    func testUnknownProtocolCannotBeUsedAsRunningEvidence() throws {
        let module = manager(); try module.install(from: package)
        let client = PointerModule(root: root, hammerspoonRunning: { true }, loadRuntime: { _ in
            try self.writeState(module, revision: module.configuration().revision)
            let path = module.directory.appendingPathComponent("state.json")
            var state = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as! [String: Any]
            state["controlProtocol"] = 99
            try JSONSerialization.data(withJSONObject: state).write(to: path)
        }, acknowledgementTimeout: 0.05)
        XCTAssertThrowsError(try client.setEnabled(true))
        XCTAssertFalse(try module.configuration().enabled)
    }
    func testCapabilitiesAreOwnedDataNotUIHardcoding() throws {
        let module = manager(); try module.install(from: package)
        XCTAssertEqual(try module.inputGroups().count, 2)
        XCTAssertEqual(try module.inputGroups()[0].inputs[0].keyCode, 105)
        try Data("[]".utf8).write(to: module.directory.appendingPathComponent("inputs.json"))
        XCTAssertThrowsError(try module.inputGroups())
        XCTAssertThrowsError(try module.uninstall())
    }
    func testExpiredStoppedProofStillWorksAfterConfigurationRevisionChanges() throws {
        let module = manager(); try module.install(from: package)
        try writeState(module, revision: "older-request", enabled: false,
                       timestamp: Date().timeIntervalSince1970 - 20, stopped: true)
        try manager(running: true).uninstall()
        XCTAssertFalse(module.installed)
    }

    func testTwoClientsSerializeEnableThenDisableWithoutOldReplyWinning() throws {
        let module = manager(); try module.install(from: package)
        try writeState(module, revision: module.configuration().revision, enabled: false)
        // This fixture intentionally delays the first reply and uses two background
        // clients plus a writer. Leave scheduling headroom on shared CI runners;
        // the production timeout and revision/serialization assertions stay intact.
        func client() -> PointerModule {
            PointerModule(root: root, hammerspoonRunning: { true },
                          loadRuntime: { _ in throw PointerModuleError.unsafe("test host is unavailable") },
                          acknowledgementTimeout: 1)
        }
        let enableClient = client(), disableClient = client()
        let stop = DispatchSemaphore(value: 0)
        let enabled = expectation(description: "enable result")
        let disabled = expectation(description: "disable result")
        let requestObserved = DispatchSemaphore(value: 0)
        let writer = DispatchGroup()
        DispatchQueue.global().async(group: writer) {
            var seen = ""
            while stop.wait(timeout: .now()) == .timedOut {
                if let config = try? module.configuration(), config.revision != seen {
                    seen = config.revision
                    if config.enabled { requestObserved.signal(); Thread.sleep(forTimeInterval: 0.03) }
                    do { try self.writeState(module, revision: config.revision, enabled: config.enabled) }
                    catch { XCTFail("fixture state publication failed: \(error)"); return }
                }
                Thread.sleep(forTimeInterval: 0.002)
            }
        }
        defer { stop.signal(); writer.wait() }
        DispatchQueue.global().async {
            do {
                let result = try enableClient.setEnabled(true)
                XCTAssertEqual(result.condition, .active)
            } catch { XCTFail("enable failed: \(error)") }
            enabled.fulfill()
        }
        XCTAssertEqual(requestObserved.wait(timeout: .now() + 2), .success)
        DispatchQueue.global().async {
            do {
                let result = try disableClient.setEnabled(false)
                XCTAssertEqual(result.condition, .disabled)
            } catch { XCTFail("disable failed: \(error)") }
            disabled.fulfill()
        }
        wait(for: [enabled, disabled], timeout: 5)
        XCTAssertFalse(try module.configuration().enabled)
        XCTAssertEqual(module.snapshot().condition, .disabled)
        XCTAssertEqual(module.state()?.mouse, 0)
    }
    func testPermissionBlockedIsNotReportedAsActiveConversion() throws {
        let module = manager(); try module.install(from: package)
        let client = PointerModule(root: root, hammerspoonRunning: { true }, loadRuntime: { _ in
            try self.writeState(module, revision: module.configuration().revision, enabled: false)
            let path = module.directory.appendingPathComponent("state.json")
            var state = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as! [String: Any]
            state["accessibility"] = false
            try JSONSerialization.data(withJSONObject: state).write(to: path)
        }, acknowledgementTimeout: 0.1)
        let result = try client.setEnabled(true)
        XCTAssertEqual(result.condition, .permission)
        XCTAssertEqual(result.configuration?.enabled, true)
        XCTAssertEqual(result.state?.enabled, false)
    }

    func testSettingsChangePreservesLatestEnableChoiceAndOtherFields() throws {
        let module = manager(); try module.install(from: package)
        _ = try module.setSignals(.hyper)
        _ = try module.setSpeed(800)
        _ = try module.setExcludedApplications(["com.example.Editor"])
        let config = try module.configuration()
        XCTAssertFalse(config.enabled)
        XCTAssertEqual(config.signals, .hyper)
        XCTAssertEqual(config.speed, 800)
        XCTAssertEqual(config.excludedApplications, ["com.example.Editor"])
    }

    func testLoadingCommandOnlyLoadsOwnedModuleAndHasNoSideEffects() throws {
        let module = manager()
        XCTAssertThrowsError(try module.loadingCommand())
        try module.install(from: package)
        let before = try Data(contentsOf: module.directory.appendingPathComponent("config.json"))
        let command = try module.loadingCommand()
        XCTAssertTrue(command.hasPrefix("if KeylinePointer then"))
        XCTAssertTrue(command.contains("KeylinePointer=dofile("))
        XCTAssertFalse(command.contains("hs.reload"))
        XCTAssertFalse(command.contains("hs.ipc"))
        XCTAssertFalse(command.contains("os.execute"))
        XCTAssertEqual(before, try Data(contentsOf: module.directory.appendingPathComponent("config.json")))
        let escaped = module.directory.appendingPathComponent("module.lua").path.utf8.map { String(format: "\\x%02x", $0) }.joined()
        XCTAssertTrue(command.hasSuffix("dofile(\"\(escaped)\")"))
    }

}
