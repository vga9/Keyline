import Darwin
import Foundation
import KeylineHIDProtocol
import Security
import KeylineHIDHelperCore

public enum HIDHelperLaunchctlAction: Equatable {
    case bootout
    case bootstrap
    case kickstart
}

public enum HIDHelperPrivilegedInstallError: String, Equatable {
    case invalidArguments
    case appSignatureRejected
    case directoryUnsafe
    case stagingFailed
    case helperCopyFailed
    case helperHashMismatch
    case helperVersionMismatch
    case helperArchitectureRejected
    case helperSignatureRejected
    case plistInvalid
    case backupFailed
    case replaceFailed
    case finalVerificationFailed
    case bootstrapFailed
    case rollbackFailed
    case uninstallFailed
    case updateInProgress
    case protectionFailed
}

public struct HIDHelperPrivilegedDirectories: Equatable {
    public let helperDirectory: String
    public let daemonDirectory: String

    public init(helperDirectory: String, daemonDirectory: String) {
        self.helperDirectory = helperDirectory
        self.daemonDirectory = daemonDirectory
    }

    public static let system = HIDHelperPrivilegedDirectories(
        helperDirectory: "/Library/PrivilegedHelperTools",
        daemonDirectory: "/Library/LaunchDaemons"
    )

    public static func testRoot(_ root: String) -> HIDHelperPrivilegedDirectories {
        HIDHelperPrivilegedDirectories(
            helperDirectory: root + "/PrivilegedHelperTools",
            daemonDirectory: root + "/LaunchDaemons"
        )
    }

    public var helperPath: String { helperDirectory + "/" + HIDHelperConstants.machServiceName }
    public var plistPath: String { daemonDirectory + "/" + HIDHelperConstants.daemonPlistName }
    public var versionPath: String { helperDirectory + "/" + HIDHelperConstants.machServiceName + ".version" }
    public var backupDirectory: String { helperDirectory + "/.keyline-hid-helper-install-backup" }
    public var backupHelperPath: String { backupDirectory + "/helper" }
    public var backupPlistPath: String { backupDirectory + "/plist" }
    public var backupVersionPath: String { backupDirectory + "/version" }
    public var updateStagingPath: String { helperDirectory + "/.local.keyline.mac.hid-helper.update" }
    public var updateBackupPath: String { helperDirectory + "/.local.keyline.mac.hid-helper.backup" }
    public var updateBackupVersionPath: String { helperDirectory + "/.local.keyline.mac.hid-helper.backup.version" }
    public var updatePendingPath: String { helperDirectory + "/.local.keyline.mac.hid-helper.pending" }
    public var updateVersionTempPath: String { helperDirectory + "/.local.keyline.mac.hid-helper.version.tmp" }
}

public struct HIDHelperPrivilegedEnvironment {
    public var expectedOwnerUID: uid_t
    public var expectedOwnerGID: gid_t
    public var verifyCode: (String, String) -> Bool
    public var runLaunchctl: (HIDHelperLaunchctlAction, String) -> Int32
    public var spawnWatchdog: (String) -> Bool
    public var log: (String) -> Void

    public init(expectedOwnerUID: uid_t,
                expectedOwnerGID: gid_t,
                verifyCode: @escaping (String, String) -> Bool,
                runLaunchctl: @escaping (HIDHelperLaunchctlAction, String) -> Int32,
                spawnWatchdog: @escaping (String) -> Bool,
                log: @escaping (String) -> Void = { _ in }) {
        self.expectedOwnerUID = expectedOwnerUID
        self.expectedOwnerGID = expectedOwnerGID
        self.verifyCode = verifyCode
        self.runLaunchctl = runLaunchctl
        self.spawnWatchdog = spawnWatchdog
        self.log = log
    }

    public static func live() -> HIDHelperPrivilegedEnvironment {
        HIDHelperPrivilegedEnvironment(
            expectedOwnerUID: 0,
            expectedOwnerGID: 0,
            verifyCode: HIDHelperPrivilegedInstaller.verifyCodeSignature,
            runLaunchctl: HIDHelperPrivilegedInstaller.runLaunchctl,
            spawnWatchdog: { HIDHelperWatchdogProcess.spawn(executablePath: $0) }
        )
    }

    public static func test(root: String, verifyCode: @escaping (String, String) -> Bool,
                            runLaunchctl: @escaping (HIDHelperLaunchctlAction, String) -> Int32)
        -> (HIDHelperPrivilegedDirectories, HIDHelperPrivilegedEnvironment) {
        (HIDHelperPrivilegedDirectories.testRoot(root), HIDHelperPrivilegedEnvironment(
            expectedOwnerUID: geteuid(),
            expectedOwnerGID: getegid(),
            verifyCode: verifyCode,
            runLaunchctl: runLaunchctl,
            spawnWatchdog: { _ in true }
        ))
    }
}

/// Root-side privileged installer. Every input is copied into a root-owned
/// 0700 staging area and re-verified there; the daemon plist is generated from
/// the fixed expected bytes; replacements are atomic with backups and rollback;
/// the final installed files are re-verified before `launchctl bootstrap`.
public struct HIDHelperPrivilegedInstaller {
    public let directories: HIDHelperPrivilegedDirectories
    public let environment: HIDHelperPrivilegedEnvironment

    public init(directories: HIDHelperPrivilegedDirectories = .system,
                environment: HIDHelperPrivilegedEnvironment = .live()) {
        self.directories = directories
        self.environment = environment
    }

    // MARK: Public operations

    public func install(appPath: String,
                        certificateSHA1: String,
                        expectedVersion: String,
                        expectedHelperSHA256: String) -> HIDHelperPrivilegedInstallError? {
        guard validateAbsolute(appPath), appPath.hasSuffix(".app"),
              HIDHelperCodeSignatureRequirement.validLeafSHA1(certificateSHA1),
              HIDHelperVersion.isValid(expectedVersion),
              HIDHelperBinaryIdentity.validSHA256(expectedHelperSHA256) else {
            log("install rejected reason=invalidArguments")
            return .invalidArguments
        }
        let cert = certificateSHA1.uppercased()
        let sha = expectedHelperSHA256.lowercased()

        guard realDirectory(appPath) else {
            log("install rejected reason=appPath")
            return .invalidArguments
        }
        let appRequirement = HIDHelperCodeSignatureRequirement.trustRequirement(
            identifier: HIDHelperConstants.clientBundleIdentifier,
            identity: HIDHelperSigningIdentity(leafCertificateSHA1: cert)
        )
        guard let appRequirement, environment.verifyCode(appPath, appRequirement) else {
            log("install rejected reason=appSignature")
            return .appSignatureRejected
        }
        guard ensureDirectory(directories.helperDirectory),
              ensureDirectory(directories.daemonDirectory) else {
            log("install rejected reason=directory")
            return .directoryUnsafe
        }
        guard let lockFD = acquireDirectoryLock(directories.helperDirectory) else {
            log("install rejected reason=lock")
            return .protectionFailed
        }
        defer { releaseDirectoryLock(lockFD) }
        if HIDHelperPendingUpdateStore.hasPending(updatePaths) {
            log("install rejected reason=pendingUpdate")
            return .updateInProgress
        }

        guard var staging = makeStagingDirectory() else {
            log("install rejected reason=staging")
            return .stagingFailed
        }
        defer { cleanupStaging(staging) }

        let stagedHelper = staging.path + "/helper"
        let appHelper = appPath + "/Contents/MacOS/KeylineHIDHelper"
        guard copyRegularFile(source: appHelper, destination: stagedHelper, mode: 0o755) else {
            log("install rejected reason=helperCopy")
            return .helperCopyFailed
        }
        guard let inspection = HIDHelperBinaryIdentity.inspect(path: stagedHelper) else {
            log("install rejected reason=helperInspect")
            return .helperCopyFailed
        }
        guard inspection.sha256.lowercased() == sha else {
            log("install rejected reason=helperHash")
            return .helperHashMismatch
        }
        guard inspection.markerVersion == expectedVersion else {
            log("install rejected reason=helperVersion")
            return .helperVersionMismatch
        }
        guard inspection.isARM64Executable else {
            log("install rejected reason=helperArchitecture")
            return .helperArchitectureRejected
        }
        let helperRequirement = HIDHelperCodeSignatureRequirement.trustRequirement(
            identifier: HIDHelperConstants.helperBundleIdentifier,
            identity: HIDHelperSigningIdentity(leafCertificateSHA1: cert)
        )
        guard let helperRequirement, environment.verifyCode(stagedHelper, helperRequirement) else {
            log("install rejected reason=helperSignature")
            return .helperSignatureRejected
        }

        // Verify the bundled plist in the root-owned read path and reject any
        // extra launchd key. The installed copy is generated from fixed bytes.
        let bundledPlist = appPath + "/Contents/Library/LaunchDaemons/" + HIDHelperConstants.daemonPlistName
        guard let bundledPlistData = readRegularFile(path: bundledPlist, maxBytes: 64 * 1024),
              HIDHelperPlistPolicy.validateExpectedBytes(bundledPlistData) else {
            log("install rejected reason=plist")
            return .plistInvalid
        }
        let plistData = Data(HIDHelperConstants.expectedDaemonPlistXML.utf8)
        guard let tempPlist = writeTemporaryFile(directory: directories.daemonDirectory,
                                                 prefix: ".keyline-plist-",
                                                 data: plistData, mode: 0o644) else {
            log("install rejected reason=plistWrite")
            return .stagingFailed
        }
        staging.tempPlist = tempPlist

        let versionData = Data((expectedVersion + "\n").utf8)
        let stagedVersion = staging.path + "/version"
        guard writeExclusiveFile(path: stagedVersion, data: versionData, mode: 0o644) else {
            log("install rejected reason=versionWrite")
            return .stagingFailed
        }

        // Preserve any existing installation in a root-only backup directory.
        guard prepareBackupDirectory() else {
            log("install rejected reason=backupDir")
            return .backupFailed
        }
        let hadOldHelper: Bool
        let hadOldPlist: Bool
        let hadOldVersion: Bool
        switch backupExisting(directories.helperPath, directories.backupHelperPath) {
        case .failed: log("install rejected reason=backupHelper"); return .backupFailed
        case .absent: hadOldHelper = false
        case .copied: hadOldHelper = true
        }
        switch backupExisting(directories.plistPath, directories.backupPlistPath) {
        case .failed: log("install rejected reason=backupPlist"); return .backupFailed
        case .absent: hadOldPlist = false
        case .copied: hadOldPlist = true
        }
        switch backupExisting(directories.versionPath, directories.backupVersionPath) {
        case .failed: log("install rejected reason=backupVersion"); return .backupFailed
        case .absent: hadOldVersion = false
        case .copied: hadOldVersion = true
        }

        let protectableOldVersion: String? = hadOldHelper && hadOldPlist && hadOldVersion
            ? verifiedOldHelperVersion(helperRequirement: helperRequirement)
            : nil
        var protectedUpdate = false
        cleanupUpdaterLeftovers()
        if let oldVersion = protectableOldVersion {
            guard prepareProtectedUpdate(oldVersion: oldVersion,
                                         helperRequirement: helperRequirement,
                                         expectedVersion: expectedVersion,
                                         expectedSHA256: sha) else {
                log("install rejected reason=protection")
                return .protectionFailed
            }
            protectedUpdate = true
        }

        _ = environment.runLaunchctl(.bootout, "system/" + HIDHelperConstants.machServiceName)

        var replacedHelper = false
        var replacedPlist = false
        var replacedVersion = false
        let rollback = {
            _ = environment.runLaunchctl(.bootout, "system/" + HIDHelperConstants.machServiceName)
            var ok = true
            ok = restoreOrRemove(backup: directories.backupHelperPath, destination: directories.helperPath,
                                 existed: hadOldHelper, mode: 0o755) && ok
            ok = restoreOrRemove(backup: directories.backupPlistPath, destination: directories.plistPath,
                                 existed: hadOldPlist, mode: 0o644) && ok
            ok = restoreOrRemove(backup: directories.backupVersionPath, destination: directories.versionPath,
                                 existed: hadOldVersion, mode: 0o644) && ok
            _ = fsyncDirectory(directories.helperDirectory)
            _ = fsyncDirectory(directories.daemonDirectory)
            if hadOldHelper && hadOldPlist {
                _ = environment.runLaunchctl(.bootstrap, directories.plistPath)
                _ = environment.runLaunchctl(.kickstart, "system/" + HIDHelperConstants.machServiceName)
            }
            if ok {
                if protectedUpdate { cleanupUpdaterLeftovers() }
                _ = removeBackupDirectory()
            }
            return ok
        }

        guard renamePath(stagedHelper, to: directories.helperPath) else {
            _ = rollback(); log("install failed reason=replaceHelper")
            return replacedHelper || replacedPlist || replacedVersion ? .rollbackFailed : .replaceFailed
        }
        replacedHelper = true
        guard renamePath(staging.tempPlist!, to: directories.plistPath) else {
            let ok = rollback(); log("install failed reason=replacePlist")
            return ok ? .replaceFailed : .rollbackFailed
        }
        staging.tempPlist = nil
        replacedPlist = true
        guard renamePath(stagedVersion, to: directories.versionPath) else {
            let ok = rollback(); log("install failed reason=replaceVersion")
            return ok ? .replaceFailed : .rollbackFailed
        }
        replacedVersion = true
        _ = fsyncDirectory(directories.helperDirectory)
        _ = fsyncDirectory(directories.daemonDirectory)

        // Re-verify the final installed files before asking launchd to load it.
        guard verifyInstalled(certificate: cert, expectedVersion: expectedVersion, expectedSHA256: sha) else {
            let ok = rollback(); log("install failed reason=finalVerification")
            return ok ? .finalVerificationFailed : .rollbackFailed
        }
        guard environment.runLaunchctl(.bootstrap, directories.plistPath) == 0 else {
            let ok = rollback(); log("install failed reason=bootstrap")
            return ok ? .bootstrapFailed : .rollbackFailed
        }
        guard environment.runLaunchctl(.kickstart, "system/" + HIDHelperConstants.machServiceName) == 0 else {
            let ok = rollback(); log("install failed reason=kickstart")
            return ok ? .bootstrapFailed : .rollbackFailed
        }

        if protectedUpdate {
            // The new helper confirms the pending journal and cleans these
            // artifacts after its own startup health check. If it never
            // starts, the detached watchdog restores the old helper.
            _ = removeBackupDirectory()
            log("install completed protected")
        } else {
            cleanupUpdaterLeftovers()
            _ = removeBackupDirectory()
            log("install completed")
        }
        return nil
    }

    public func uninstall() -> HIDHelperPrivilegedInstallError? {
        guard realDirectory(directories.helperDirectory) || !pathExists(directories.helperDirectory),
              realDirectory(directories.daemonDirectory) || !pathExists(directories.daemonDirectory) else {
            log("uninstall rejected reason=directory")
            return .directoryUnsafe
        }
        if pathExists(directories.helperDirectory) && !verifyDirectory(directories.helperDirectory) {
            log("uninstall rejected reason=helperDirectoryOwner")
            return .directoryUnsafe
        }
        if pathExists(directories.daemonDirectory) && !verifyDirectory(directories.daemonDirectory) {
            log("uninstall rejected reason=daemonDirectoryOwner")
            return .directoryUnsafe
        }
        let helperDirectoryExists = pathExists(directories.helperDirectory)
        let lockFD = helperDirectoryExists ? acquireDirectoryLock(directories.helperDirectory) : nil
        if helperDirectoryExists && lockFD == nil {
            log("uninstall rejected reason=lock")
            return .uninstallFailed
        }
        defer { if let lockFD { releaseDirectoryLock(lockFD) } }
        _ = environment.runLaunchctl(.bootout, "system/" + HIDHelperConstants.machServiceName)
        var ok = true
        for path in [
            directories.helperPath, directories.plistPath, directories.versionPath,
            directories.updateStagingPath, directories.updateBackupPath,
            directories.updateBackupVersionPath, directories.updatePendingPath,
            directories.updateVersionTempPath,
            directories.backupHelperPath, directories.backupPlistPath, directories.backupVersionPath
        ] {
            if pathExists(path) && !removePath(path) { ok = false }
        }
        if pathExists(directories.backupDirectory) && !removeEmptyDirectory(directories.backupDirectory) { ok = false }
        _ = fsyncDirectory(directories.helperDirectory)
        _ = fsyncDirectory(directories.daemonDirectory)
        guard ok else {
            log("uninstall failed reason=remove")
            return .uninstallFailed
        }
        log("uninstall completed")
        return nil
    }

    // MARK: Staging model

    private struct Staging {
        let path: String
        var tempPlist: String?
    }

    private var updatePaths: HIDHelperUpdatePaths {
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

    private func acquireDirectoryLock(_ path: String) -> Int32? {
        let fd = path.withCString { open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard fd >= 0 else { return nil }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            close(fd)
            return nil
        }
        return fd
    }

    private func releaseDirectoryLock(_ fd: Int32) {
        _ = flock(fd, LOCK_UN)
        close(fd)
    }

    /// The old helper may only be used as the rollback watchdog when it is a
    /// root-owned fixed-location executable that still satisfies the helper's
    /// pinned signing identity and self-describes a valid build marker.
    private func verifiedOldHelperVersion(helperRequirement: String) -> String? {
        guard let helperInfo = regularInfo(directories.helperPath),
              helperInfo.uid == environment.expectedOwnerUID,
              helperInfo.gid == environment.expectedOwnerGID,
              helperInfo.mode == 0o755,
              let plistInfo = regularInfo(directories.plistPath),
              plistInfo.uid == environment.expectedOwnerUID,
              plistInfo.gid == environment.expectedOwnerGID,
              plistInfo.mode == 0o644,
              let versionInfo = regularInfo(directories.versionPath),
              versionInfo.uid == environment.expectedOwnerUID,
              versionInfo.gid == environment.expectedOwnerGID,
              versionInfo.mode == 0o644,
              let plistData = readRegularFile(path: directories.plistPath, maxBytes: 64 * 1024),
              HIDHelperPlistPolicy.validateExpectedBytes(plistData),
              let versionData = readRegularFile(path: directories.versionPath, maxBytes: 128),
              let versionText = String(data: versionData, encoding: .utf8) else { return nil }
        let version = versionText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard HIDHelperVersion.isValid(version),
              HIDHelperVersion.isAtLeast(version, "12510"),
              let inspection = HIDHelperBinaryIdentity.inspect(path: directories.helperPath),
              inspection.markerVersion == version,
              inspection.isARM64Executable,
              environment.verifyCode(directories.helperPath, helperRequirement) else { return nil }
        return version
    }

    private func prepareProtectedUpdate(oldVersion: String,
                                        helperRequirement: String,
                                        expectedVersion: String,
                                        expectedSHA256: String) -> Bool {
        // Caller holds the helper directory lock and has checked no pending
        // journal exists.
        guard copyRegularFile(source: directories.helperPath,
                              destination: directories.updateBackupPath,
                              mode: 0o755),
              let backupInfo = regularInfo(directories.updateBackupPath),
              backupInfo.uid == environment.expectedOwnerUID,
              backupInfo.gid == environment.expectedOwnerGID,
              backupInfo.mode == 0o755,
              let backupInspection = HIDHelperBinaryIdentity.inspect(path: directories.updateBackupPath),
              backupInspection.markerVersion == oldVersion,
              backupInspection.isARM64Executable,
              environment.verifyCode(directories.updateBackupPath, helperRequirement),
              writeExclusiveFile(path: directories.updateBackupVersionPath,
                                 data: Data((oldVersion + "\n").utf8),
                                 mode: 0o644),
              fsyncDirectory(directories.helperDirectory),
              HIDHelperPendingUpdateStore.writeJournal(updatePaths,
                                                       version: expectedVersion,
                                                       sha256: expectedSHA256),
              environment.spawnWatchdog(directories.updateBackupPath) else {
            cleanupUpdaterLeftovers()
            return false
        }
        return true
    }

    // MARK: Verification

    private func verifyInstalled(certificate: String, expectedVersion: String, expectedSHA256: String) -> Bool {
        guard let helperInfo = regularInfo(directories.helperPath),
              helperInfo.uid == environment.expectedOwnerUID,
              helperInfo.gid == environment.expectedOwnerGID,
              helperInfo.mode == 0o755 else { return false }
        guard let inspection = HIDHelperBinaryIdentity.inspect(path: directories.helperPath),
              inspection.sha256.lowercased() == expectedSHA256.lowercased(),
              inspection.markerVersion == expectedVersion,
              inspection.isARM64Executable else { return false }
        let requirement = HIDHelperCodeSignatureRequirement.trustRequirement(
            identifier: HIDHelperConstants.helperBundleIdentifier,
            identity: HIDHelperSigningIdentity(leafCertificateSHA1: certificate)
        )
        guard let requirement, environment.verifyCode(directories.helperPath, requirement) else { return false }
        guard let plistInfo = regularInfo(directories.plistPath),
              plistInfo.uid == environment.expectedOwnerUID,
              plistInfo.gid == environment.expectedOwnerGID,
              plistInfo.mode == 0o644,
              let plistData = readRegularFile(path: directories.plistPath, maxBytes: 64 * 1024),
              HIDHelperPlistPolicy.validateExpectedBytes(plistData) else { return false }
        guard let versionInfo = regularInfo(directories.versionPath),
              versionInfo.uid == environment.expectedOwnerUID,
              versionInfo.gid == environment.expectedOwnerGID,
              versionInfo.mode == 0o644,
              let versionData = readRegularFile(path: directories.versionPath, maxBytes: 128),
              String(data: versionData, encoding: .utf8) == expectedVersion + "\n" else { return false }
        return verifyDirectory(directories.helperDirectory) && verifyDirectory(directories.daemonDirectory)
    }

    // MARK: Directory helpers

    private func ensureDirectory(_ path: String) -> Bool {
        if pathExists(path) { return verifyDirectory(path) }
        guard !pathExists(path), mkdir(path, 0o755) == 0 else { return false }
        _ = chmod(path, 0o755)
        if environment.expectedOwnerUID != geteuid() || environment.expectedOwnerGID != getegid() {
            guard chown(path, environment.expectedOwnerUID, environment.expectedOwnerGID) == 0 else { return false }
        }
        _ = fsyncDirectory(path)
        return verifyDirectory(path)
    }

    private func verifyDirectory(_ path: String) -> Bool {
        var info = stat()
        guard path.withCString({ lstat($0, &info) }) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == environment.expectedOwnerUID,
              info.st_gid == environment.expectedOwnerGID,
              (info.st_mode & 0o022) == 0 else { return false }
        return true
    }

    private func makeStagingDirectory() -> Staging? {
        let template = directories.helperDirectory + "/.keyline-install.XXXXXX"
        var buffer = Array(template.utf8CString)
        let created: String? = buffer.withUnsafeMutableBufferPointer { pointer in
            guard let base = pointer.baseAddress, let result = mkdtemp(base) else { return nil }
            return String(cString: result)
        }
        guard let created else { return nil }
        _ = chmod(created, 0o700)
        if environment.expectedOwnerUID != geteuid() || environment.expectedOwnerGID != getegid() {
            _ = chown(created, environment.expectedOwnerUID, environment.expectedOwnerGID)
        }
        guard verifyDirectoryMode(created, mode: 0o700) else {
            _ = rmdir(created)
            return nil
        }
        return Staging(path: created, tempPlist: nil)
    }

    private func verifyDirectoryMode(_ path: String, mode: mode_t) -> Bool {
        var info = stat()
        guard path.withCString({ lstat($0, &info) }) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == environment.expectedOwnerUID,
              info.st_gid == environment.expectedOwnerGID,
              (info.st_mode & 0o777) == mode else { return false }
        return true
    }

    private func cleanupStaging(_ staging: Staging) {
        if let temp = staging.tempPlist { _ = unlinkPath(temp) }
        _ = unlinkPath(staging.path + "/helper")
        _ = unlinkPath(staging.path + "/version")
        _ = rmdir(staging.path)
    }

    private func prepareBackupDirectory() -> Bool {
        if pathExists(directories.backupDirectory) {
            guard verifyDirectoryMode(directories.backupDirectory, mode: 0o700) else { return false }
            _ = unlinkPath(directories.backupHelperPath)
            _ = unlinkPath(directories.backupPlistPath)
            _ = unlinkPath(directories.backupVersionPath)
            return true
        }
        guard mkdir(directories.backupDirectory, 0o700) == 0 else { return false }
        _ = chmod(directories.backupDirectory, 0o700)
        if environment.expectedOwnerUID != geteuid() || environment.expectedOwnerGID != getegid() {
            guard chown(directories.backupDirectory, environment.expectedOwnerUID,
                        environment.expectedOwnerGID) == 0 else { return false }
        }
        return true
    }

    private func removeBackupDirectory() -> Bool {
        _ = unlinkPath(directories.backupHelperPath)
        _ = unlinkPath(directories.backupPlistPath)
        _ = unlinkPath(directories.backupVersionPath)
        if pathExists(directories.backupDirectory) {
            return removeEmptyDirectory(directories.backupDirectory)
        }
        return true
    }

    private func cleanupUpdaterLeftovers() {
        for path in [directories.updateStagingPath, directories.updateBackupPath,
                     directories.updateBackupVersionPath, directories.updatePendingPath,
                     directories.updateVersionTempPath] {
            _ = unlinkPath(path)
        }
    }

    // MARK: Backup / restore

    private enum BackupResult { case copied, absent, failed }

    private func backupExisting(_ source: String, _ destination: String) -> BackupResult {
        var info = stat()
        if source.withCString({ lstat($0, &info) }) != 0 {
            return errno == ENOENT ? .absent : .failed
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return .failed }
        return copyRegularFile(source: source, destination: destination, mode: 0o600) ? .copied : .failed
    }

    private func restoreOrRemove(backup: String, destination: String, existed: Bool, mode: mode_t) -> Bool {
        if existed {
            let temporary = destination + ".restore.\(UUID().uuidString)"
            guard copyRegularFile(source: backup, destination: temporary, mode: mode) else {
                _ = unlinkPath(temporary)
                return false
            }
            guard renamePath(temporary, to: destination) else {
                _ = unlinkPath(temporary)
                return false
            }
            return true
        }
        return unlinkPath(destination)
    }

    // MARK: POSIX file helpers

    private func regularInfo(_ path: String) -> (uid: uid_t, gid: gid_t, mode: mode_t)? {
        var info = stat()
        guard path.withCString({ lstat($0, &info) }) == 0,
              (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return (info.st_uid, info.st_gid, info.st_mode & 0o7777)
    }

    private func copyRegularFile(source: String, destination: String, mode: mode_t) -> Bool {
        var sourceInfo = stat()
        guard source.withCString({ lstat($0, &sourceInfo) }) == 0,
              (sourceInfo.st_mode & S_IFMT) == S_IFREG,
              sourceInfo.st_size > 0,
              sourceInfo.st_size <= off_t(HIDHelperConstants.maxHelperBinaryBytes) else { return false }
        let input = source.withCString { open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard input >= 0 else { return false }
        defer { close(input) }
        var info = stat()
        guard fstat(input, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return false }
        let output = destination.withCString {
            open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        }
        guard output >= 0 else { return false }
        var ok = true
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var total: Int64 = 0
        while true {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                read(input, raw.baseAddress, raw.count)
            }
            if count < 0 {
                if errno == EINTR { continue }
                ok = false; break
            }
            if count == 0 { break }
            total += Int64(count)
            if total > Int64(HIDHelperConstants.maxHelperBinaryBytes) { ok = false; break }
            var offset = 0
            while offset < count {
                let written = buffer.withUnsafeBytes { raw -> Int in
                    write(output, raw.baseAddress!.advanced(by: offset), count - offset)
                }
                if written < 0 {
                    if errno == EINTR { continue }
                    ok = false; break
                }
                if written == 0 { ok = false; break }
                offset += written
            }
            if !ok { break }
        }
        if ok { ok = fchmod(output, mode) == 0 }
        if ok && (environment.expectedOwnerUID != geteuid() || environment.expectedOwnerGID != getegid()) {
            ok = fchown(output, environment.expectedOwnerUID, environment.expectedOwnerGID) == 0
        }
        if ok { ok = fsync(output) == 0 }
        if close(output) != 0 { ok = false }
        if !ok { _ = unlinkPath(destination) }
        return ok
    }

    private func writeExclusiveFile(path: String, data: Data, mode: mode_t) -> Bool {
        let fd = path.withCString { open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode) }
        guard fd >= 0 else { return false }
        var ok = true
        ok = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return data.isEmpty }
            var offset = 0
            while offset < data.count {
                let written = write(fd, base + offset, data.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if written == 0 { return false }
                offset += written
            }
            return true
        }
        if ok { ok = fchmod(fd, mode) == 0 }
        if ok && (environment.expectedOwnerUID != getuid() || environment.expectedOwnerGID != getgid()) {
            ok = fchown(fd, environment.expectedOwnerUID, environment.expectedOwnerGID) == 0
        }
        if ok { ok = fsync(fd) == 0 }
        if close(fd) != 0 { ok = false }
        if !ok { _ = unlinkPath(path) }
        return ok
    }

    private func writeTemporaryFile(directory: String, prefix: String, data: Data, mode: mode_t) -> String? {
        for _ in 0..<8 {
            let path = directory + "/" + prefix + UUID().uuidString
            if pathExists(path) { continue }
            if writeExclusiveFile(path: path, data: data, mode: mode) { return path }
        }
        return nil
    }

    private func readRegularFile(path: String, maxBytes: Int) -> Data? {
        var info = stat()
        guard path.withCString({ lstat($0, &info) }) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0, info.st_size <= off_t(maxBytes) else { return nil }
        let fd = path.withCString { open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let size = Int(info.st_size)
        var data = Data()
        data.reserveCapacity(size)
        var buffer = [UInt8](repeating: 0, count: min(64 * 1024, max(size, 1)))
        while data.count < size {
            let remaining = min(buffer.count, size - data.count)
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                read(fd, raw.baseAddress, remaining)
            }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { break }
            data.append(buffer, count: count)
        }
        guard data.count == size else { return nil }
        return data
    }

    private func pathExists(_ path: String) -> Bool {
        var info = stat()
        return path.withCString { lstat($0, &info) } == 0
    }

    private func realDirectory(_ path: String) -> Bool {
        var info = stat()
        return path.withCString { lstat($0, &info) } == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    private func renamePath(_ source: String, to destination: String) -> Bool {
        source.withCString { from in
            destination.withCString { to in rename(from, to) == 0 }
        }
    }

    private func unlinkPath(_ path: String) -> Bool {
        if path.withCString({ unlink($0) }) == 0 { return true }
        return errno == ENOENT
    }

    private func removePath(_ path: String) -> Bool {
        unlinkPath(path)
    }

    private func removeEmptyDirectory(_ path: String) -> Bool {
        path.withCString { rmdir($0) } == 0 || errno == ENOENT
    }

    @discardableResult
    private func fsyncDirectory(_ path: String) -> Bool {
        let fd = path.withCString { open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let result = fsync(fd)
        return result == 0 || errno == EINVAL || errno == ENOTSUP
    }

    private func validateAbsolute(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.isEmpty, path.utf8.count <= 1024 else { return false }
        return !path.unicodeScalars.contains { $0.value == 0 || $0.value < 0x20 || $0.value == 0x7F }
    }

    private func log(_ message: String) {
        environment.log("[KEYLINE-INSTALL] \(message)")
    }

    // MARK: Production signature / launchctl

    public static func verifyCodeSignature(path: String, requirement: String) -> Bool {
        var requirementRef: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &requirementRef) == errSecSuccess,
              let requirementRef else { return false }
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else { return false }
        return SecStaticCodeCheckValidity(staticCode, [], requirementRef) == errSecSuccess
    }

    public static func runLaunchctl(_ action: HIDHelperLaunchctlAction, _ argument: String) -> Int32 {
        let launchctl = "/bin/launchctl"
        var arguments: [String]
        switch action {
        case .bootout: arguments = ["bootout", argument]
        case .bootstrap: arguments = ["bootstrap", "system", argument]
        case .kickstart: arguments = ["kickstart", "-k", argument]
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchctl)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            return -1
        }
    }
}
