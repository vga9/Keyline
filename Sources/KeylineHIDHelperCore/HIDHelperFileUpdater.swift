import Darwin
import Foundation
import KeylineHIDProtocol

public struct HIDHelperUpdatePaths: Equatable {
    public let installedHelper: String
    public let daemonPlist: String
    public let versionMarker: String
    public let stagingHelper: String
    public let backupHelper: String
    public let backupVersion: String
    public let pendingMarker: String
    public let versionTemp: String

    public init(installedHelper: String,
                versionMarker: String,
                stagingHelper: String,
                backupHelper: String,
                versionTemp: String,
                daemonPlist: String,
                backupVersion: String,
                pendingMarker: String) {
        self.installedHelper = installedHelper
        self.daemonPlist = daemonPlist
        self.versionMarker = versionMarker
        self.stagingHelper = stagingHelper
        self.backupHelper = backupHelper
        self.backupVersion = backupVersion
        self.pendingMarker = pendingMarker
        self.versionTemp = versionTemp
    }

    public static let system = HIDHelperUpdatePaths(
        installedHelper: HIDHelperConstants.installedHelperPath,
        versionMarker: HIDHelperConstants.installedVersionPath,
        stagingHelper: HIDHelperConstants.updateStagingPath,
        backupHelper: HIDHelperConstants.updateBackupPath,
        versionTemp: HIDHelperConstants.updateVersionTempPath,
        daemonPlist: HIDHelperConstants.installedDaemonPlistPath,
        backupVersion: HIDHelperConstants.updateBackupVersionPath,
        pendingMarker: HIDHelperConstants.updatePendingPath
    )
}

public enum HIDHelperUpdateConfirmation: Equatable {
    case noPendingUpdate
    case confirmed
    /// Pending state was inconsistent with the installed/running helper and
    /// was cleaned up so this helper can continue serving safely.
    case recovered
    case rejected
}

/// Fixed-path root-only updater. Callers can only choose a bounded chunk
/// sequence, a strictly newer numeric version and the candidate's SHA-256;
/// paths are deployment constants (tests inject a temporary directory), and
/// the staged binary must satisfy the helper's own pinned signature identity,
/// embedded version marker, arm64 executable metadata and expected hash before
/// any replacement occurs.
public final class HIDHelperFileUpdater: HIDHelperUpdating {
    public typealias Log = (String) -> Void

    public static let healthConfirmationTimeout: TimeInterval = HIDHelperUpdateTiming.healthConfirmationTimeout

    private let paths: HIDHelperUpdatePaths
    private let currentVersion: String
    private let verifier: HIDHelperCandidateSignatureVerifying
    private let watchdogTimeout: TimeInterval
    private let spawnWatchdog: (HIDHelperUpdatePaths, TimeInterval) -> Bool
    private let log: Log
    private var transaction = HIDHelperUpdateTransaction()
    private var fd: Int32 = -1

    public init(paths: HIDHelperUpdatePaths = .system,
                currentVersion: String = HIDHelperConstants.helperVersion,
                verifier: HIDHelperCandidateSignatureVerifying,
                watchdogTimeout: TimeInterval = HIDHelperFileUpdater.healthConfirmationTimeout,
                spawnWatchdog: @escaping (HIDHelperUpdatePaths, TimeInterval) -> Bool = { _, _ in true },
                log: @escaping Log = { _ in }) {
        self.paths = paths
        self.currentVersion = currentVersion
        self.verifier = verifier
        self.watchdogTimeout = watchdogTimeout
        self.spawnWatchdog = spawnWatchdog
        self.log = log
    }

    deinit {
        closeStagingFD()
        _ = removeFile(paths.stagingHelper)
        _ = removeFile(paths.versionTemp)
    }

    public func begin(sessionID: UInt64, totalBytes: UInt32, version: String, expectedSHA256: String) -> HIDHelperWireFailure? {
        guard transaction.active == nil else { return .busy }
        if let failure = transaction.begin(sessionID: sessionID, totalBytes: totalBytes,
                                           version: version, expectedSHA256: expectedSHA256) {
            return failure
        }
        switch HIDHelperUpdatePolicy.validateVersion(candidate: version, current: currentVersion) {
        case .accepted:
            break
        case .rejected:
            _ = transaction.clear(sessionID: sessionID)
            return .updateVersionRejected
        }
        if HIDHelperPendingUpdateStore.hasPending(paths) {
            _ = transaction.clear(sessionID: sessionID)
            log("[HID-HELPER] update rejected reason=pendingUpdate")
            return .updateWriteFailed
        }
        guard installedPlistIsExpected() else {
            _ = transaction.clear(sessionID: sessionID)
            log("[HID-HELPER] update rejected reason=plist")
            return .updateWriteFailed
        }
        let opened = paths.stagingHelper.withCString {
            open($0, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard opened >= 0 else {
            _ = transaction.clear(sessionID: sessionID)
            return .updateWriteFailed
        }
        fd = opened
        return nil
    }

    public func append(sessionID: UInt64, offset: UInt32, data: Data) -> HIDHelperWireFailure? {
        if let failure = transaction.append(sessionID: sessionID, offset: offset, data: data) {
            if failure == .invalidRequest || failure == .updateTooLarge {
                discardStaging()
                _ = transaction.clear(sessionID: sessionID)
            }
            return failure
        }
        guard fd >= 0 else {
            discardStaging()
            _ = transaction.clear(sessionID: sessionID)
            return .updateWriteFailed
        }
        let ok = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            var written = 0
            while written < data.count {
                let result = pwrite(fd, base + written, data.count - written, off_t(offset) + off_t(written))
                if result < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if result == 0 { return false }
                written += result
            }
            return true
        }
        guard ok else {
            discardStaging()
            _ = transaction.clear(sessionID: sessionID)
            return .updateWriteFailed
        }
        return nil
    }

    public func commit(sessionID: UInt64) -> Result<Void, HIDHelperWireFailure> {
        guard let active = transaction.active, active.sessionID == sessionID else {
            return .failure(.sessionMismatch)
        }
        if let failure = transaction.finish(sessionID: sessionID) {
            discardStaging()
            _ = transaction.clear(sessionID: sessionID)
            return .failure(failure)
        }
        guard closeStagingFD() else {
            discardStaging()
            _ = transaction.clear(sessionID: sessionID)
            return .failure(.updateWriteFailed)
        }
        guard let inspection = HIDHelperBinaryIdentity.inspect(path: paths.stagingHelper) else {
            discardStaging()
            _ = transaction.clear(sessionID: sessionID)
            log("[HID-HELPER] update rejected reason=binaryInspection")
            return .failure(.updateWriteFailed)
        }
        guard inspection.sha256.lowercased() == active.expectedSHA256.lowercased() else {
            discardStaging()
            _ = transaction.clear(sessionID: sessionID)
            log("[HID-HELPER] update rejected reason=hash")
            return .failure(.updateHashRejected)
        }
        guard inspection.markerVersion == active.version else {
            discardStaging()
            _ = transaction.clear(sessionID: sessionID)
            log("[HID-HELPER] update rejected reason=binaryVersion")
            return .failure(.updateVersionRejected)
        }
        guard inspection.isARM64Executable else {
            discardStaging()
            _ = transaction.clear(sessionID: sessionID)
            log("[HID-HELPER] update rejected reason=architecture")
            return .failure(.updateArchitectureRejected)
        }
        guard verifier.verifyCandidate(atPath: paths.stagingHelper) else {
            discardStaging()
            _ = transaction.clear(sessionID: sessionID)
            log("[HID-HELPER] update rejected reason=signature")
            return .failure(.updateSignatureRejected)
        }
        guard installedPlistIsExpected() else {
            discardStaging()
            _ = transaction.clear(sessionID: sessionID)
            log("[HID-HELPER] update rejected reason=plist")
            return .failure(.updateWriteFailed)
        }
        guard setPermissions(paths.stagingHelper, 0o755), fsyncFile(paths.stagingHelper) else {
            discardStaging()
            _ = transaction.clear(sessionID: sessionID)
            return .failure(.updateWriteFailed)
        }

        // Crash-consistent commit order: persist the old version marker and
        // old helper backup FIRST, then atomically publish the pending journal,
        // spawn the detached watchdog, and only then replace the installed
        // helper. Every crash window therefore leaves either the untouched old
        // helper with no pending journal, or a pending journal with a valid old
        // backup and a running/startable watchdog. The process replacing the
        // helper never removes the last usable copy.
        guard saveOldVersionForRollback() else {
            discardStaging()
            _ = transaction.clear(sessionID: sessionID)
            return .failure(.updateWriteFailed)
        }
        guard backupInstalledHelperForRollback() else {
            _ = removeFile(paths.backupVersion)
            discardStaging()
            _ = transaction.clear(sessionID: sessionID)
            log("[HID-HELPER] update rejected reason=backup")
            return .failure(.updateWriteFailed)
        }
        guard HIDHelperPendingUpdateStore.writeJournal(paths, version: active.version,
                                                sha256: active.expectedSHA256) else {
            _ = removeFile(paths.backupHelper)
            _ = removeFile(paths.backupVersion)
            discardStaging()
            _ = transaction.clear(sessionID: sessionID)
            log("[HID-HELPER] update rejected reason=pendingWrite")
            return .failure(.updateWriteFailed)
        }
        guard spawnWatchdog(paths, watchdogTimeout) else {
            _ = HIDHelperPendingUpdateStore.rollback(paths)
            discardStaging()
            _ = transaction.clear(sessionID: sessionID)
            log("[HID-HELPER] update rolled back reason=watchdog")
            return .failure(.updateWriteFailed)
        }
        guard moveFile(paths.stagingHelper, to: paths.installedHelper) else {
            _ = HIDHelperPendingUpdateStore.rollback(paths)
            discardStaging()
            _ = transaction.clear(sessionID: sessionID)
            log("[HID-HELPER] update rolled back reason=replace")
            return .failure(.updateWriteFailed)
        }
        _ = fsyncDirectory(parent(of: paths.installedHelper))
        let version = active.version
        _ = transaction.clear(sessionID: sessionID)
        // The final version marker is written only after the new helper starts
        // and passes its self-check; leaving the old marker allows watchdog
        // rollback to remain a pure file restore.
        log("[HID-HELPER] update staged version=\(version)")
        return .success(())
    }

    public func abort(sessionID: UInt64) {
        discardStaging()
        _ = transaction.clear(sessionID: sessionID)
    }

    /// Called by a freshly started helper before serving XPC. A pending update
    /// is confirmed only when the installed file's hash, embedded version,
    /// architecture and pinned signature all match this running helper.
    /// Inconsistent crash windows (pending target never replaced the old
    /// installed helper, a corrupt journal, or an old helper running with a
    /// target on disk) are recovered explicitly instead of exiting in a loop.
    public func confirmPendingUpdateIfHealthy() -> HIDHelperUpdateConfirmation {
        guard let result = HIDHelperPendingUpdateStore.withExclusiveLock(paths, {
            confirmPendingUpdateLocked()
        }) else {
            log("[HID-HELPER] update health rejected")
            return .rejected
        }
        return result
    }

    private func confirmPendingUpdateLocked() -> HIDHelperUpdateConfirmation {
        guard HIDHelperPendingUpdateStore.hasPending(paths) else {
            cleanupStaleArtifactsWithNoPending()
            return .noPendingUpdate
        }
        guard let pending = HIDHelperPendingUpdateStore.read(paths) else {
            // Corrupt journal: never delete the sole installed helper; clean
            // the journal and keep serving the running version.
            let markerOK = writeVersionMarker(currentVersion)
            _ = HIDHelperPendingUpdateStore.remove(paths)
            cleanupRollbackArtifacts()
            _ = fsyncDirectory(parent(of: paths.installedHelper))
            if markerOK {
                log("[HID-HELPER] update recovered reason=invalidPending")
                return .recovered
            }
            log("[HID-HELPER] update health rejected")
            return .rejected
        }
        if pending.version == currentVersion {
            if isHealthyCandidate(pending: pending) {
                guard writeVersionMarker(currentVersion) else {
                    log("[HID-HELPER] update confirm failed reason=versionMarker")
                    return .rejected
                }
                _ = HIDHelperPendingUpdateStore.remove(paths)
                cleanupConfirmedArtifacts()
                _ = fsyncDirectory(parent(of: paths.installedHelper))
                log("[HID-HELPER] update confirmed version=\(currentVersion)")
                return .confirmed
            }
            log("[HID-HELPER] update health rejected")
            // Best-effort recovery of the verified old backup; if it is
            // missing/invalid keep the unique installed helper untouched and
            // leave the pending journal for the watchdog to resolve.
            if restoreBackupForRollback() {
                _ = HIDHelperPendingUpdateStore.remove(paths)
                cleanupRollbackArtifacts()
                _ = fsyncDirectory(parent(of: paths.installedHelper))
                log("[HID-HELPER] update rolled back reason=healthRejected")
            }
            return .rejected
        }
        // Running helper version differs from the pending target. If the
        // installed binary is our running old version, the replacement never
        // happened (crash after journal/backup before rename): clear the
        // journal and keep serving the old helper.
        if let installed = HIDHelperBinaryIdentity.inspect(path: paths.installedHelper),
           installed.markerVersion == currentVersion {
            guard writeVersionMarker(currentVersion) else {
                log("[HID-HELPER] update health rejected")
                return .rejected
            }
            _ = HIDHelperPendingUpdateStore.remove(paths)
            cleanupRollbackArtifacts()
            _ = fsyncDirectory(parent(of: paths.installedHelper))
            log("[HID-HELPER] update recovered reason=installedOld")
            return .recovered
        }
        // Inconsistent state where disk holds the target while this process
        // runs an older version: prefer a verified old backup, otherwise keep
        // the unique installed helper and clear the pending journal.
        if restoreBackupForRollback() {
            _ = writeVersionMarker(currentVersion)
            _ = HIDHelperPendingUpdateStore.remove(paths)
            cleanupRollbackArtifacts()
            _ = fsyncDirectory(parent(of: paths.installedHelper))
            log("[HID-HELPER] update recovered reason=backupRestored")
            return .recovered
        }
        if let installed = HIDHelperBinaryIdentity.inspect(path: paths.installedHelper),
           let marker = installed.markerVersion, HIDHelperVersion.isValid(marker) {
            _ = writeVersionMarker(marker)
            _ = HIDHelperPendingUpdateStore.remove(paths)
            cleanupRollbackArtifacts()
            _ = fsyncDirectory(parent(of: paths.installedHelper))
            log("[HID-HELPER] update recovered reason=keptInstalled")
            return .recovered
        }
        guard writeVersionMarker(currentVersion) else {
            log("[HID-HELPER] update health rejected")
            return .rejected
        }
        _ = HIDHelperPendingUpdateStore.remove(paths)
        cleanupRollbackArtifacts()
        _ = fsyncDirectory(parent(of: paths.installedHelper))
        log("[HID-HELPER] update recovered reason=installedMissing")
        return .recovered
    }

    private func isHealthyCandidate(pending: HIDHelperPendingUpdate) -> Bool {
        guard let inspection = HIDHelperBinaryIdentity.inspect(path: paths.installedHelper),
              inspection.sha256.lowercased() == pending.sha256.lowercased(),
              inspection.markerVersion == currentVersion,
              inspection.isARM64Executable,
              verifier.verifyCandidate(atPath: paths.installedHelper),
              installedPlistIsExpected() else { return false }
        return true
    }

    /// Restores a verified old backup over the installed helper. Never deletes
    /// the installed helper when the backup is missing or invalid.
    private func restoreBackupForRollback() -> Bool {
        guard let inspection = HIDHelperBinaryIdentity.inspect(path: paths.backupHelper),
              inspection.markerVersion.map(HIDHelperVersion.isValid) == true,
              inspection.isARM64Executable,
              verifier.verifyCandidate(atPath: paths.backupHelper) else { return false }
        guard moveFile(paths.backupHelper, to: paths.installedHelper) else { return false }
        _ = fsyncDirectory(parent(of: paths.installedHelper))
        if let backupVersion = readBounded(paths.backupVersion, maxBytes: 128),
           let text = String(data: backupVersion, encoding: .utf8) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if HIDHelperVersion.isValid(trimmed) {
                _ = writeVersionMarker(trimmed)
            } else if let marker = inspection.markerVersion {
                _ = writeVersionMarker(marker)
            }
        } else if let marker = inspection.markerVersion {
            _ = writeVersionMarker(marker)
        }
        _ = removeFile(paths.backupVersion)
        return true
    }

    private func cleanupConfirmedArtifacts() {
        _ = removeFile(paths.backupHelper)
        _ = removeFile(paths.backupVersion)
        _ = removeFile(paths.stagingHelper)
        _ = removeFile(paths.versionTemp)
        _ = removeFile(paths.pendingMarker + ".tmp")
    }

    /// Removes pending/backup/staging artifacts while preserving the installed
    /// helper and the current version marker.
    private func cleanupRollbackArtifacts() {
        _ = HIDHelperPendingUpdateStore.remove(paths)
        _ = removeFile(paths.backupHelper)
        _ = removeFile(paths.backupVersion)
        _ = removeFile(paths.stagingHelper)
        _ = removeFile(paths.versionTemp)
        _ = removeFile(paths.pendingMarker + ".tmp")
        _ = removeFile(paths.versionMarker + ".rollback")
    }

    private func cleanupStaleArtifactsWithNoPending() {
        _ = removeFile(paths.backupHelper)
        _ = removeFile(paths.backupVersion)
        _ = removeFile(paths.stagingHelper)
        _ = removeFile(paths.versionTemp)
        _ = removeFile(paths.pendingMarker + ".tmp")
    }

    public func hasPendingUpdate() -> Bool {
        HIDHelperPendingUpdateStore.hasPending(paths)
    }

    /// Used by the detached rollback watchdog (and tests) when a new helper
    /// fails to confirm within the health timeout.
    public func rollbackUnconfirmedUpdate() -> Bool {
        HIDHelperPendingUpdateStore.rollback(paths)
    }

    private func discardStaging() {
        closeStagingFD()
        _ = removeFile(paths.stagingHelper)
        _ = removeFile(paths.versionTemp)
    }

    @discardableResult
    private func closeStagingFD() -> Bool {
        guard fd >= 0 else { return true }
        let descriptor = fd
        fd = -1
        var ok = fsync(descriptor) == 0
        if close(descriptor) != 0 { ok = false }
        return ok
    }

    private func saveOldVersionForRollback() -> Bool {
        _ = removeFile(paths.backupVersion)
        if let data = readBounded(paths.versionMarker, maxBytes: HIDHelperConstants.maxVersionStringBytes + 2),
           let text = String(data: data, encoding: .utf8) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if HIDHelperVersion.isValid(trimmed) {
                return writeFile(paths.backupVersion, data: data, mode: 0o644)
            }
        }
        return writeFile(paths.backupVersion, data: Data((currentVersion + "\n").utf8), mode: 0o644)
    }

    private func backupInstalledHelperForRollback() -> Bool {
        _ = removeFile(paths.backupHelper)
        guard pathExists(paths.installedHelper) else { return true }
        guard copyFile(paths.installedHelper, to: paths.backupHelper, mode: 0o755),
              fsyncFile(paths.backupHelper),
              fsyncDirectory(parent(of: paths.backupHelper)) else {
            _ = removeFile(paths.backupHelper)
            return false
        }
        return true
    }

    private func installedPlistIsExpected() -> Bool {
        guard let data = readBounded(paths.daemonPlist, maxBytes: 64 * 1024) else { return false }
        return HIDHelperPlistPolicy.validateExpectedBytes(data)
    }

    private func writeVersionMarker(_ version: String) -> Bool {
        let data = Data((version + "\n").utf8)
        _ = removeFile(paths.versionTemp)
        guard writeFile(paths.versionTemp, data: data, mode: 0o644) else { return false }
        guard moveFile(paths.versionTemp, to: paths.versionMarker) else {
            _ = removeFile(paths.versionTemp)
            return false
        }
        return fsyncDirectory(parent(of: paths.versionMarker))
    }

    private func readBounded(_ path: String, maxBytes: Int) -> Data? {
        var info = stat()
        guard path.withCString({ lstat($0, &info) }) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0, info.st_size <= off_t(maxBytes) else { return nil }
        let fd = path.withCString { open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                read(fd, raw.baseAddress, raw.count)
            }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { break }
            if data.count + count > maxBytes { return nil }
            data.append(buffer, count: count)
        }
        return data
    }

    private func writeFile(_ path: String, data: Data, mode: mode_t) -> Bool {
        let fd = path.withCString { open($0, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, mode) }
        guard fd >= 0 else { return false }
        var ok = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return data.isEmpty }
            var offset = 0
            while offset < data.count {
                let result = write(fd, base + offset, data.count - offset)
                if result < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if result == 0 { return false }
                offset += result
            }
            return true
        }
        if ok { ok = fchmod(fd, mode) == 0 }
        if ok { ok = fsync(fd) == 0 }
        if close(fd) != 0 { ok = false }
        if !ok { _ = removeFile(path) }
        return ok
    }

    private func copyFile(_ source: String, to destination: String, mode: mode_t) -> Bool {
        guard let data = readBounded(source, maxBytes: HIDHelperConstants.maxHelperBinaryBytes) else { return false }
        return writeFile(destination, data: data, mode: mode)
    }

    private func fsyncFile(_ path: String) -> Bool {
        let fd = path.withCString { open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let result = fsync(fd)
        return result == 0 || errno == EINVAL || errno == ENOTSUP
    }

    private func fsyncDirectory(_ path: String) -> Bool {
        let fd = path.withCString { open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let result = fsync(fd)
        return result == 0 || errno == EINVAL || errno == ENOTSUP
    }

    private func parent(of path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }

    private func setPermissions(_ path: String, _ mode: mode_t) -> Bool {
        path.withCString { chmod($0, mode) } == 0
    }

    private func pathExists(_ path: String) -> Bool {
        var info = stat()
        return path.withCString { lstat($0, &info) } == 0
    }

    private func removeFile(_ path: String) -> Bool {
        if path.withCString({ unlink($0) }) == 0 { return true }
        return errno == ENOENT
    }

    private func moveFile(_ source: String, to destination: String) -> Bool {
        source.withCString { from in
            destination.withCString { to in
                rename(from, to) == 0
            }
        }
    }
}

/// Small pending-update journal used across the helper restart boundary.
public struct HIDHelperPendingUpdate: Equatable {
    public let version: String
    public let sha256: String
}

public enum HIDHelperPendingUpdateStore {
    private static func writeFile(_ path: String, data: Data) -> Bool {
        let fd = path.withCString { open($0, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600) }
        guard fd >= 0 else { return false }
        var ok = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return data.isEmpty }
            var offset = 0
            while offset < data.count {
                let result = write(fd, base + offset, data.count - offset)
                if result < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if result == 0 { return false }
                offset += result
            }
            return true
        }
        if ok { ok = fchmod(fd, 0o600) == 0 }
        if ok { ok = fsync(fd) == 0 }
        if close(fd) != 0 { ok = false }
        if !ok { _ = unlink(path) }
        return ok
    }

    public static func writeJournal(_ paths: HIDHelperUpdatePaths, version: String, sha256: String) -> Bool {
        let data = Data("version=\(version)\nsha256=\(sha256.lowercased())\n".utf8)
        let temporary = paths.pendingMarker + ".tmp"
        _ = unlink(temporary)
        guard writeFile(temporary, data: data) else { return false }
        let moved = temporary.withCString { from in
            paths.pendingMarker.withCString { to in rename(from, to) == 0 }
        }
        if !moved { _ = unlink(temporary); return false }
        _ = fsyncDirectory(parentPath(of: paths.pendingMarker))
        return true
    }

    public static func read(_ paths: HIDHelperUpdatePaths) -> HIDHelperPendingUpdate? {
        var info = stat()
        guard paths.pendingMarker.withCString({ lstat($0, &info) }) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size <= 256 else { return nil }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: paths.pendingMarker)),
              data.count <= 256, let text = String(data: data, encoding: .utf8) else { return nil }
        var version: String?
        var sha: String?
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if line.hasPrefix("version=") { version = String(line.dropFirst(8)) }
            if line.hasPrefix("sha256=") { sha = String(line.dropFirst(7)) }
        }
        guard let version, HIDHelperVersion.isValid(version),
              let sha, HIDHelperBinaryIdentity.validSHA256(sha) else { return nil }
        return HIDHelperPendingUpdate(version: version, sha256: sha.lowercased())
    }

    public static func hasPending(_ paths: HIDHelperUpdatePaths) -> Bool {
        var info = stat()
        return paths.pendingMarker.withCString({ lstat($0, &info) }) == 0
    }

    public static func remove(_ paths: HIDHelperUpdatePaths) -> Bool {
        if paths.pendingMarker.withCString({ unlink($0) }) == 0 { return true }
        return errno == ENOENT
    }

    /// Serializes confirm/rollback across the helper restart boundary. Uses an
    /// advisory flock on the fixed deployment directory so no extra lock file
    /// needs cleanup; tests inject a temporary directory.
    static func withExclusiveLock<T>(_ paths: HIDHelperUpdatePaths, _ body: () -> T) -> T? {
        let directory = parentPath(of: paths.pendingMarker)
        let fd = directory.withCString { open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard fd >= 0 else { return nil }
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            return nil
        }
        return body()
    }

    private static func parentPath(of path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }

    private static func isRegularFile(_ path: String) -> Bool {
        var info = stat()
        guard path.withCString({ lstat($0, &info) }) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0,
              info.st_size <= off_t(HIDHelperConstants.maxHelperBinaryBytes) else { return false }
        return true
    }

    private static func fsyncDirectory(_ path: String) -> Bool {
        let fd = path.withCString { open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let result = fsync(fd)
        return result == 0 || errno == EINVAL || errno == ENOTSUP
    }

    /// Restores the backed-up helper and version marker after an unconfirmed
    /// update. Idempotent: returns false when no pending update exists/rollback
    /// cannot complete. A missing/invalid backup NEVER deletes the installed
    /// helper (which may be the only usable copy).
    public static func rollback(_ paths: HIDHelperUpdatePaths) -> Bool {
        guard let result = withExclusiveLock(paths, { () -> Bool in
            guard hasPending(paths) else { return false }
            if isRegularFile(paths.backupHelper) {
                if paths.backupHelper.withCString({ from in
                    paths.installedHelper.withCString { to in rename(from, to) }
                }) != 0 {
                    if errno != ENOENT { return false }
                } else {
                    _ = fsyncDirectory(parentPath(of: paths.installedHelper))
                }
            }
            var restoredVersion = false
            if access(paths.backupVersion, F_OK) == 0 {
                let temp = paths.versionMarker + ".rollback"
                _ = unlink(temp)
                if copyRaw(paths.backupVersion, temp, mode: 0o644),
                   rename(temp, paths.versionMarker) == 0 {
                    _ = fsyncDirectory(parentPath(of: paths.versionMarker))
                    _ = paths.backupVersion.withCString { unlink($0) }
                    restoredVersion = true
                } else {
                    _ = unlink(temp)
                    return false
                }
            }
            if !restoredVersion {
                // Derive the marker from the helper actually present after
                // rollback (old installed helper or, when backup was missing,
                // the preserved unique installed helper).
                if let inspection = HIDHelperBinaryIdentity.inspect(path: paths.installedHelper),
                   let marker = inspection.markerVersion, HIDHelperVersion.isValid(marker) {
                    let temp = paths.versionMarker + ".rollback"
                    _ = unlink(temp)
                    if writeRaw(Data((marker + "\n").utf8), to: temp, mode: 0o644),
                       rename(temp, paths.versionMarker) == 0 {
                        _ = fsyncDirectory(parentPath(of: paths.versionMarker))
                    } else {
                        _ = unlink(temp)
                    }
                }
            }
            _ = remove(paths)
            _ = paths.stagingHelper.withCString { unlink($0) }
            _ = paths.versionTemp.withCString { unlink($0) }
            _ = paths.backupHelper.withCString { unlink($0) }
            _ = paths.backupVersion.withCString { unlink($0) }
            _ = (paths.pendingMarker + ".tmp").withCString { unlink($0) }
            _ = fsyncDirectory(parentPath(of: paths.installedHelper))
            return true
        }) else { return false }
        return result
    }

    private static func copyRaw(_ source: String, _ destination: String, mode: mode_t) -> Bool {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: source)), data.count <= 128 else { return false }
        return writeRaw(data, to: destination, mode: mode)
    }

    private static func writeRaw(_ data: Data, to destination: String, mode: mode_t) -> Bool {
        let fd = destination.withCString { open($0, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, mode) }
        guard fd >= 0 else { return false }
        var ok = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return data.isEmpty }
            var offset = 0
            while offset < data.count {
                let result = write(fd, base + offset, data.count - offset)
                if result < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if result == 0 { return false }
                offset += result
            }
            return true
        }
        if ok { ok = fchmod(fd, mode) == 0 }
        if ok { ok = fsync(fd) == 0 }
        if close(fd) != 0 { ok = false }
        return ok
    }
}

/// Detached watchdog policy: waits for the new helper to remove the pending
/// marker (confirmation); if the deadline passes with the marker still there,
/// restores the backed-up helper and version marker.
public enum HIDHelperRollbackWatchdog {
    public static func run(paths: HIDHelperUpdatePaths = .system,
                           timeout: TimeInterval = HIDHelperUpdateTiming.healthConfirmationTimeout,
                           pollInterval: TimeInterval = HIDHelperUpdateTiming.rollbackWatchdogPollInterval,
                           now: () -> TimeInterval = { Date().timeIntervalSince1970 },
                           sleep: (TimeInterval) -> Void = { usleep(useconds_t($0 * 1_000_000)) },
                           log: (String) -> Void = { _ in }) {
        let deadline = now() + timeout
        while HIDHelperPendingUpdateStore.hasPending(paths) {
            if now() >= deadline {
                if HIDHelperPendingUpdateStore.rollback(paths) {
                    log("[HID-HELPER] update rolled back reason=healthTimeout")
                } else if HIDHelperPendingUpdateStore.hasPending(paths) {
                    log("[HID-HELPER] update rollback failed")
                } else {
                    log("[HID-HELPER] update watchdog confirmed")
                }
                return
            }
            sleep(pollInterval)
        }
        log("[HID-HELPER] update watchdog confirmed")
    }
}
