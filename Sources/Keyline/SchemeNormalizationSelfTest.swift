#if DEBUG
import Foundation
import CoreGraphics

/// Exercises the real codec/repository using isolated preferences and injected I/O.
/// No AppController, HAL, Bluetooth or event posting is started.
@MainActor
enum SchemeNormalizationSelfTest {
    static func run() -> Bool {
        var checks = 0, failures = 0
        func check(_ value: @autoclosure () -> Bool, _ label: String) {
            checks += 1
            if !value() { failures += 1; FileHandle.standardError.write(Data("[NORMALIZATION-TEST] FAIL \(label)\n".utf8)) }
        }
        let suite = "local.keyline.normalization-test.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let seed = RemoteSchemeStore(defaults: defaults)
        let originalSchemes = seed.schemes
        let globalID = seed.global!.id
        let appID = originalSchemes.first { !$0.isGlobal }!.id
        let modifier = ShortcutRecordingSupport.make(keyCode: KeyboardModifier.rightOption.keyCode, flags: [])
        let arrow = ShortcutRecordingSupport.make(keyCode: 125, flags: [])
        func object<T: Encodable>(_ value: T) throws -> Any {
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
        }
        func fixture(version: Int = 3, sleep: Bool = true) throws -> Data {
            var schemes = try object(originalSchemes) as! [[String: Any]]
            for index in schemes.indices {
                schemes[index]["name"] = index == 0 ? "保留名称 — 全局" : "保留名称 \(index)"
                schemes[index]["bindings"] = ["chromecast": [
                    "voice": ["voice": ["_0": try object(modifier), "_1": "hold"]],
                    "0C": ["system": ["_0": "volumeUp"]],
                    "0A": ["system": ["_0": "showDesktop"]],
                    "03": ["shortcut": ["_0": try object(arrow)]],
                    "07": sleep ? ["system": ["_0": "sleep"]] : ["disabled": [:]]
                ]]
                if version == 3 { schemes[index]["microphone"] = ["chromecast": ["enabled": true, "mode": "toggle"]] }
            }
            return try JSONSerialization.data(withJSONObject: ["version": version, "schemes": schemes], options: [.sortedKeys])
        }
        func assertRejected(_ data: Data, _ label: String) {
            switch Result(catching: { try RemoteSchemeStore.previewImport(data) }) {
            case .success: check(false, label)
            case .failure: check(true, label)
            }
        }
        do {
            let oldData = try fixture()
            defaults.set(oldData, forKey: RemoteSchemeStore.storageKey)
            defaults.set(false, forKey: "keyline.audioEnabled")
            defaults.set("system-input-sentinel", forKey: "test.defaultInput")
            var backupBytes: Data?, backupCalls = 0, writes = 0
            let normalized = RemoteSchemeStore(defaults: defaults, persist: { data in
                check(backupBytes == oldData, "backup precedes the first replacement")
                writes += 1; defaults.set(data, forKey: RemoteSchemeStore.storageKey)
            }, backup: { data in backupCalls += 1; backupBytes = data })
            check(normalized.error == nil && normalized.schemes.count == originalSchemes.count, "all schemes remain readable")
            check(backupBytes == oldData && backupCalls == 1 && writes == 1, "exact original bytes backed up once before rewrite")
            for (before, after) in zip(originalSchemes, normalized.schemes) {
                check(before.id == after.id && before.scope == after.scope && before.enabled == after.enabled && before.preset == after.preset,
                      "identity/scope/enabled/preset survive normalization")
            }
            check(normalized.global?.name == "保留名称 — 全局", "custom title preserved")
            check(normalized.global?.binding("voice", remote: .chromecast) == .shortcut(modifier), "voice mode removed but right modifier preserved")
            check(normalized.global?.binding("03", remote: .chromecast) == .shortcut(arrow), "ordinary key preserved")
            check(normalized.global?.binding("0C", remote: .chromecast) == .media(SystemMediaShortcut(key: .volumeUp)), "legacy media becomes native media binding")
            check(normalized.global?.binding("0A", remote: .chromecast) == .shortcut(ShortcutRecordingSupport.make(keyCode: 0x67, flags: .maskSecondaryFn)), "show desktop retains original Fn+F11 encoding")
            check(normalized.global?.binding("07", remote: .chromecast) == .disabled && !normalized.normalizationNotices.isEmpty,
                  "sleep disabled with explicit notice instead of script or substitute")
            check(!defaults.bool(forKey: "keyline.audioEnabled") && defaults.string(forKey: "test.defaultInput") == "system-input-sentinel", "format conversion does not grant consent or touch unrelated preferences")
            let written = defaults.data(forKey: RemoteSchemeStore.storageKey)!
            let archive = try JSONDecoder().decode(RemoteSchemeArchive.self, from: written)
            check(archive.version == RemoteSchemeArchive.currentVersion, "only the current format is persisted")
            let json = String(decoding: written, as: UTF8.self)
            check(!json.contains("\"microphone\"") && !json.contains("\"system\"") && !json.contains("\"mode\"") && !json.contains("\"_1\""), "retired fields absent in serialized current model")
            let reread = RemoteSchemeStore(defaults: defaults, persist: { _ in writes += 1 }, backup: { _ in backupCalls += 1 })
            check(reread.schemes == normalized.schemes && writes == 1 && backupCalls == 1, "second load is idempotent and performs no rewrite or backup")
            check(reread.normalizationNotices.isEmpty, "no repeated conversion warning on canonical data")
            let before = normalized.schemes
            let preview = try RemoteSchemeStore.previewImportResult(oldData)
            check(preview.archive.schemes.allSatisfy { !$0.enabled } && !preview.notices.isEmpty && normalized.schemes == before, "legacy import preview is disabled and warns without mutation")
            let backupBeforeImport = backupBytes
            check(normalized.importData(oldData), "legacy import uses same conversion boundary")
            check(normalized.schemes.filter { $0.id != globalID && !originalSchemes.map(\.id).contains($0.id) }.allSatisfy { !$0.enabled }, "imported app profiles stay disabled")
            check(normalized.schemes.filter(\.isGlobal).count == 2 &&
                  normalized.schemes.last(where: \.isGlobal).map { $0.id != globalID && !$0.enabled } == true,
                  "legacy default import appends a disabled independent copy")
            check(backupBytes == backupBeforeImport && backupBeforeImport == oldData,
                  "default copy import leaves migration backup byte-identical")
            defaults.set(oldData, forKey: RemoteSchemeStore.storageKey)
            var restoreBackups = 0
            var restoredBackupBytes: Data?
            let restoredBackup = RemoteSchemeStore(defaults: defaults, persist: { defaults.set($0, forKey: RemoteSchemeStore.storageKey) }, backup: { data in
                restoreBackups += 1
                restoredBackupBytes = data
            })
            check(restoredBackup.error == nil && restoreBackups == 1 && restoredBackupBytes == oldData &&
                  restoredBackup.schemes == before && restoredBackup.schemes.filter(\.isGlobal).count == 1,
                  "restoring pre-v5 backup re-migrates original library and drops later imported copies")
            check(normalized.undo() && normalized.schemes == before, "import undo restores canonical model exactly")
            check(normalized.setBinding(.shortcut(arrow), button: "voice", remote: .chromecast, scheme: appID), "current microphone button uses ordinary binding API")
            let edited = normalized.schemes
            check(normalized.clear(appID) && normalized.undo() && normalized.schemes == edited, "clear and undo preserve canonical binding")
            check(normalized.reset(appID) && normalized.undo() && normalized.schemes == edited, "reset and undo preserve canonical metadata")
            let copied = normalized.duplicate(appID)!
            check(normalized.scheme(copied)?.bindings == normalized.scheme(appID)?.bindings && normalized.scheme(copied)?.enabled == false, "duplication copies normalized bindings and remains disabled")
            let exported = try normalized.exportScheme(copied)
            let roundtrip = try RemoteSchemeStore.previewImport(exported)
            check(roundtrip.first == normalized.scheme(copied), "v4 export/import preview roundtrip")

            for version in 1...3 {
                let result = try RemoteSchemeStore.previewImportResult(fixture(version: version, sleep: false))
                check(result.archive.version == RemoteSchemeArchive.currentVersion && result.archive.schemes.first?.binding("voice", remote: .chromecast) == .shortcut(modifier), "v\(version) normalizes without old capture semantics")
            }

            var bad = try JSONSerialization.jsonObject(with: oldData) as! [String: Any]
            bad["version"] = 99
            assertRejected(try JSONSerialization.data(withJSONObject: bad), "future versions rejected")
            bad["version"] = 4
            assertRejected(try JSONSerialization.data(withJSONObject: bad), "retired payload cannot masquerade as v4")
            var current = try JSONSerialization.jsonObject(with: written) as! [String: Any]
            var currentSchemes = current["schemes"] as! [[String: Any]]
            currentSchemes[0]["microphone"] = NSNull(); current["schemes"] = currentSchemes
            assertRejected(try JSONSerialization.data(withJSONObject: current), "even null retired field rejected in the current format")
            var legacy = try JSONSerialization.jsonObject(with: oldData) as! [String: Any]
            var legacySchemes = legacy["schemes"] as! [[String: Any]]
            legacySchemes[0]["bindings"] = ["x6": ["mouseMode": ["system": ["_0": "sleep"]]]]
            legacy["schemes"] = legacySchemes
            let retired = try SchemeArchiveCodec.decodeLibrary(JSONSerialization.data(withJSONObject: legacy))
            check(retired.archive.schemes[0].bindings["x6"]?["mouseMode"] == .disabled, "retired hardware map stays inert during migration")
            var opaque = try SchemeArchiveCodec.decodeLibrary(written).archive
            let googleBindings = opaque.schemes[0].bindings["chromecast"]
            opaque.schemes[0].bindings["x6"] = ["k52": .shortcut(modifier)]
            opaque.schemes[0].bindings["future-device"] = ["unknown": .disabled]
            let roundTrip = try SchemeArchiveCodec.decodeLibrary(SchemeArchiveCodec.encodeLibrary(opaque)).archive
            try RemoteSchemeStore.validate(roundTrip, requireGlobal: true)
            check(roundTrip == opaque, "unknown historical remote bindings roundtrip without runtime registration")
            check(roundTrip.schemes[0].bindings["chromecast"] == googleBindings, "Google data survives historical remote roundtrip")
            var retiredVoice = try JSONSerialization.jsonObject(with: written) as! [String: Any]
            var retiredVoiceSchemes = retiredVoice["schemes"] as! [[String: Any]]
            retiredVoiceSchemes[0]["bindings"] = ["chromecast": ["voice": ["voice": ["_0": try object(modifier), "_1": "hold"]]]]
            retiredVoice["schemes"] = retiredVoiceSchemes
            assertRejected(try JSONSerialization.data(withJSONObject: retiredVoice), "current decoder rejects voice binding even without microphone field")
            var oldMedia = try JSONSerialization.jsonObject(with: fixture(version: 1, sleep: false)) as! [String: Any]
            var oldMediaSchemes = oldMedia["schemes"] as! [[String: Any]]
            oldMediaSchemes[0]["bindings"] = ["chromecast": ["0C": ["media": ["_0": try object(SystemMediaShortcut(key: .volumeUp))]]]]
            oldMedia["schemes"] = oldMediaSchemes
            assertRejected(try JSONSerialization.data(withJSONObject: oldMedia), "media cannot bypass original v1 capability gate")
            oldMedia["version"] = 2
            let v2Media = try RemoteSchemeStore.previewImport(try JSONSerialization.data(withJSONObject: oldMedia))
            check(v2Media.first?.binding("0C", remote: .chromecast) == .media(SystemMediaShortcut(key: .volumeUp)), "v2 media retains exact target")

            assertRejected(Data(repeating: 0, count: SchemeArchiveCodec.maximumTransferSize + 1), "oversize input rejected at boundary")
            let transferLimit = SchemeArchiveCodec.maximumTransferSize
            let libraryLimit = SchemeArchiveCodec.maximumLibrarySize
            var edge = originalSchemes[0]
            edge.name = "全局"
            edge.enabled = false
            edge.bindings = ["future-device": ["x": .disabled]]
            let sizeWithOneCharacter = try SchemeArchiveCodec.encodeTransfer(edge).count
            let opaqueKey = String(repeating: "x", count: transferLimit - sizeWithOneCharacter + 1)
            edge.bindings = ["future-device": [opaqueKey: .disabled]]
            let boundaryV4 = try SchemeArchiveCodec.encodeTransfer(edge)
            check(boundaryV4.count == transferLimit, "v4 wire format reaches the inclusive transfer limit")
            let edgeSuite = "local.keyline.capacity-test.\(UUID())"
            let edgeDefaults = UserDefaults(suiteName: edgeSuite)!
            defer { edgeDefaults.removePersistentDomain(forName: edgeSuite) }
            edgeDefaults.set(boundaryV4, forKey: RemoteSchemeStore.storageKey)
            let edgeStore = RemoteSchemeStore(defaults: edgeDefaults, preferenceDomain: edgeSuite)
            check(edgeStore.error == nil && edgeStore.global?.id == edge.id && edgeStore.global?.enabled == false &&
                  edgeStore.global?.bindings == edge.bindings &&
                  edgeDefaults.data(forKey: "remoteSchemes.beforeV5") == boundaryV4,
                  "maximal v4 migrates with its UUID, pause, opaque data and byte-for-byte backup")
            let copy = edgeStore.duplicate(edge.id)
            let saved = edgeDefaults.data(forKey: RemoteSchemeStore.storageKey) ?? Data()
            let reopened = RemoteSchemeStore(defaults: edgeDefaults, preferenceDomain: edgeSuite)
            check(copy != nil && saved.count > transferLimit && reopened.error == nil &&
                  reopened.global?.id == edge.id && reopened.scheme(copy)?.bindings == edge.bindings &&
                  reopened.scheme(copy)?.enabled == false, "a saved library above the exchange limit reloads with both opaque maps")
            let transferBindings = try RemoteSchemeStore.previewImport(boundaryV4).first?.bindings
            check(transferBindings == edge.bindings, "exchange still accepts maximal v4 with opaque bindings")
            let compactExport = try reopened.exportScheme(edge.id)
            let transfer = try JSONSerialization.jsonObject(with: compactExport) as? [String: Any]
            let exportedBoundary = try RemoteSchemeStore.previewImport(compactExport).first
            check(compactExport.count <= transferLimit && !compactExport.contains(10) &&
                  transfer?["version"] as? Int == 4 && exportedBoundary == reopened.scheme(edge.id),
                  "a renamed boundary scheme uses compact v4 and exports its full contents")
            let readableExport = try SchemeArchiveCodec.encodeTransfer(originalSchemes[0])
            check(readableExport.contains(10), "ordinary v4 transfer still uses readable formatting")
            var tooLargeToExport = edge
            tooLargeToExport.bindings["future-device"] = [String(repeating: "x", count: transferLimit): .disabled]
            do {
                _ = try SchemeArchiveCodec.encodeTransfer(tooLargeToExport)
                check(false, "over-limit compact transfer is rejected")
            } catch let error as SchemeStoreError {
                check(error.localizedDescription == "方案文件不能超过 512 KB" &&
                      edgeDefaults.data(forKey: RemoteSchemeStore.storageKey) == saved,
                      "over-limit compact transfer is rejected without rewriting the library")
            }
            assertRejected(saved, "a larger local v5 archive remains over the exchange limit")
            var oversizeV4 = boundaryV4
            oversizeV4.append(32)
            edgeDefaults.set(oversizeV4, forKey: RemoteSchemeStore.storageKey)
            let rejectedV4 = RemoteSchemeStore(defaults: edgeDefaults, preferenceDomain: edgeSuite)
            check(rejectedV4.error != nil && rejectedV4.schemes.isEmpty &&
                  edgeDefaults.data(forKey: RemoteSchemeStore.storageKey) == oversizeV4,
                  "over-limit legacy local archives stay rejected and intact")

            // Transitional representations may decode, but cannot be written as local libraries.
            var missingMetadata = RemoteSchemeArchive(schemes: reopened.schemes)
            do { _ = try SchemeArchiveCodec.encodeLibrary(missingMetadata); check(false, "missing default IDs rejected by encoder") }
            catch { check(true, "missing default IDs rejected by encoder") }
            missingMetadata.builtInDefaultID = edge.id
            missingMetadata.selectedDefaultID = UUID()
            do { _ = try SchemeArchiveCodec.encodeLibrary(missingMetadata); check(false, "dangling selection rejected by encoder") }
            catch { check(true, "dangling selection rejected by encoder") }

            var atLibraryLimit = saved
            atLibraryLimit.append(Data(repeating: 32, count: libraryLimit - saved.count))
            let decodedAtLimit = try SchemeArchiveCodec.decodeLibrary(atLibraryLimit)
            check(decodedAtLimit.archive.schemes == reopened.schemes, "v5 library limit is inclusive")
            atLibraryLimit.append(32)
            do { _ = try SchemeArchiveCodec.decodeLibrary(atLibraryLimit); check(false, "over-limit v5 rejected") }
            catch { check(true, "over-limit v5 rejected") }
            edgeDefaults.set(saved, forKey: RemoteSchemeStore.storageKey)
            let priorRevision = reopened.revision
            var refreshes = 0
            reopened.onDidChange = { refreshes += 1 }
            let tooLarge = String(repeating: "X", count: libraryLimit)
            check(!reopened.update(edge.id) { $0.bindings["future-device"] = [tooLarge: .disabled] } &&
                  reopened.global?.bindings == edge.bindings && reopened.revision == priorRevision &&
                  !reopened.canUndo && refreshes == 0 && edgeDefaults.data(forKey: RemoteSchemeStore.storageKey) == saved,
                  "over-limit save changes neither disk, memory, undo nor runtime")
            assertRejected(Data("not-json".utf8), "malformed file rejected")

            var invalidMetadata = try JSONSerialization.jsonObject(with: oldData) as! [String: Any]
            var invalidSchemes = invalidMetadata["schemes"] as! [[String: Any]]
            invalidSchemes[0]["name"] = ""
            invalidMetadata["schemes"] = invalidSchemes
            let invalidBytes = try JSONSerialization.data(withJSONObject: invalidMetadata)
            defaults.set(invalidBytes, forKey: RemoteSchemeStore.storageKey)
            var invalidIO = 0
            let invalidStore = RemoteSchemeStore(defaults: defaults, persist: { _ in invalidIO += 1 }, backup: { _ in invalidIO += 1 })
            check(invalidStore.error != nil && invalidIO == 0 && defaults.data(forKey: RemoteSchemeStore.storageKey) == invalidBytes, "validate complete library before any backup/replacement")
            let beforeRejectedImport = normalized.schemes
            check(!normalized.importData(invalidBytes) && normalized.schemes == beforeRejectedImport, "rejected import is transactional")
            normalized.dismissError()

            defaults.set(oldData, forKey: RemoteSchemeStore.storageKey)
            enum Expected: Error { case failure }
            var failedWrites = 0
            let backupFailure = RemoteSchemeStore(defaults: defaults, persist: { _ in failedWrites += 1 }, backup: { _ in throw Expected.failure })
            check(backupFailure.error != nil && failedWrites == 0 && defaults.data(forKey: RemoteSchemeStore.storageKey) == oldData, "backup failure preserves source and never attempts write")
            check(backupFailure.create(name: "No", scope: .application(bundleIdentifier: "example.fail", name: "Fail")) == nil, "failed normalization is read-only, never silently initializes defaults")
            let writeFailure = RemoteSchemeStore(defaults: defaults, persist: { _ in throw Expected.failure }, backup: { _ in })
            check(writeFailure.error != nil && defaults.data(forKey: RemoteSchemeStore.storageKey) == oldData, "write failure retains exact original archive")
            check(normalized.scheme(appID)?.enabled == originalSchemes.first { $0.id == appID }?.enabled, "edits never changed enabled state")

            // Read-only library: explicit retry never overwrites a still-bad
            // original, and succeeds only after the stored data is readable.
            do {
                let retrySuite = "local.keyline.retry-test.\(UUID())"
                let retryDefaults = UserDefaults(suiteName: retrySuite)!
                defer { retryDefaults.removePersistentDomain(forName: retrySuite) }
                let corrupt = Data("not-json".utf8)
                retryDefaults.set(corrupt, forKey: RemoteSchemeStore.storageKey)
                let unreadable = RemoteSchemeStore(defaults: retryDefaults, preferenceDomain: retrySuite)
                check(unreadable.loadError != nil && unreadable.schemes.isEmpty &&
                      retryDefaults.data(forKey: RemoteSchemeStore.storageKey) == corrupt,
                      "retry fixture starts read-only with original bytes intact")
                check(!unreadable.retryLoad() && unreadable.loadError != nil &&
                      retryDefaults.data(forKey: RemoteSchemeStore.storageKey) == corrupt &&
                      unreadable.create(name: "Blocked", scope: .application(bundleIdentifier: "example.blocked", name: "Blocked")) == nil,
                      "failed retry stays read-only without replacing original data")
                let validData = try SchemeArchiveCodec.encodeLibrary(
                    .starter(enabled: .global, bindings: RemoteSchemeStore.defaultBindings(preset:)))
                retryDefaults.set(validData, forKey: RemoteSchemeStore.storageKey)
                check(unreadable.retryLoad() && unreadable.loadError == nil && unreadable.schemes.count == 4 &&
                      retryDefaults.data(forKey: RemoteSchemeStore.storageKey) == validData,
                      "explicit retry re-reads a repaired library without rewriting it")
                check(unreadable.create(name: "Allowed", scope: .application(bundleIdentifier: "example.allowed", name: "Allowed")) != nil,
                      "successful retry restores normal edits")
            }

            // Safe recovery from verified old-format backups: backup before
            // overwrite, reject invalid/tampered backups, keep original on
            // persistence failure, and migrate legacy schemes on success.
            do {
                enum RecoveryFailure: Error { case rejected }
                let recoverySuite = "local.keyline.recovery-test.\(UUID())"
                let recoveryDefaults = UserDefaults(suiteName: recoverySuite)!
                defer { recoveryDefaults.removePersistentDomain(forName: recoverySuite) }
                let legacyV4Backup = try SchemeArchiveCodec.encodeTransfer(originalSchemes[0])
                let legacyV3Backup = try fixture(version: 3, sleep: false)
                recoveryDefaults.set(legacyV4Backup, forKey: "remoteSchemes.beforeV5")
                recoveryDefaults.set(legacyV3Backup, forKey: "remoteSchemes.beforeV4")
                recoveryDefaults.set(Data("invalid-backup".utf8), forKey: "remoteSchemes.recovery.invalid")
                let corrupt = Data("broken-current-library".utf8)
                recoveryDefaults.set(corrupt, forKey: RemoteSchemeStore.storageKey)
                let unreadable = RemoteSchemeStore(defaults: recoveryDefaults, preferenceDomain: recoverySuite)
                let candidates = unreadable.availableBackups()
                check(candidates.map(\.name) == ["remoteSchemes.beforeV5", "remoteSchemes.beforeV4"],
                      "only decodable old v4/v3 backups are offered, invalid backup is not")
                check(unreadable.availableBackups().count == 2, "backup validation is read-only and repeatable")

                let failing = RemoteSchemeStore(defaults: recoveryDefaults, preferenceDomain: recoverySuite,
                                                persist: { _ in throw RecoveryFailure.rejected })
                let failingCandidate = failing.availableBackups().first!
                check(!failing.restoreBackup(failingCandidate) &&
                      failing.error == "恢复备份失败，原始数据已保留。" &&
                      failing.loadError != nil && failing.schemes.isEmpty &&
                      recoveryDefaults.data(forKey: RemoteSchemeStore.storageKey) == corrupt,
                      "failed restore keeps original raw bytes and read-only state")
                let failedRecoveryKeys = recoveryDefaults.dictionaryRepresentation().keys
                    .filter { $0.hasPrefix("remoteSchemes.recovery.") && $0 != "remoteSchemes.recovery.invalid" }
                check(failedRecoveryKeys.count == 1 &&
                      recoveryDefaults.data(forKey: failedRecoveryKeys[0]) == corrupt,
                      "failed restore still backed up original bytes under a unique key")

                check(unreadable.restoreBackup(candidates[0]) && unreadable.loadError == nil &&
                      unreadable.schemes.count == 1 && unreadable.global?.id == originalSchemes[0].id &&
                      recoveryDefaults.data(forKey: "remoteSchemes.beforeV5") == legacyV4Backup &&
                      recoveryDefaults.data(forKey: "remoteSchemes.beforeV4") == legacyV3Backup,
                      "v4 backup restores and migrates without overwriting backup sources")
                let recoveryKeys = recoveryDefaults.dictionaryRepresentation().keys
                    .filter { $0.hasPrefix("remoteSchemes.recovery.") && $0 != "remoteSchemes.recovery.invalid" }
                check(recoveryKeys.count == 2 && Set(recoveryKeys).count == 2 &&
                      recoveryKeys.allSatisfy { recoveryDefaults.data(forKey: $0) == corrupt },
                      "each recovery creates a new backup and never overwrites earlier originals")
                check(!unreadable.restoreBackup(candidates[0]),
                      "recovery is refused once the library is readable again")
                let reloaded = RemoteSchemeStore(defaults: recoveryDefaults, preferenceDomain: recoverySuite)
                check(reloaded.error == nil && reloaded.schemes == unreadable.schemes &&
                      recoveryDefaults.data(forKey: "remoteSchemes.beforeV5") == legacyV4Backup,
                      "restored old backup persists canonical v5 data")

                // Tampered candidate data is rejected before any write.
                let recoveryCorrupt = Data("broken-again".utf8)
                recoveryDefaults.set(recoveryCorrupt, forKey: RemoteSchemeStore.storageKey)
                let again = RemoteSchemeStore(defaults: recoveryDefaults, preferenceDomain: recoverySuite)
                let validCandidate = again.availableBackups().first!
                let tampered = SchemeBackupCandidate(id: validCandidate.id, name: validCandidate.name,
                                                     data: Data("tampered".utf8), origin: validCandidate.origin)
                check(!again.restoreBackup(tampered) &&
                      recoveryDefaults.data(forKey: RemoteSchemeStore.storageKey) == recoveryCorrupt &&
                      again.loadError != nil,
                      "tampered backup is rejected without touching original data")
            }

            // File-backed production backup discovery/recovery uses an isolated
            // directory and backs up the unreadable original as a new file.
            do {
                let fileSuite = "local.keyline.recovery-file-test.\(UUID())"
                let fileDefaults = UserDefaults(suiteName: fileSuite)!
                defer { fileDefaults.removePersistentDomain(forName: fileSuite) }
                let backupFolder = FileManager.default.temporaryDirectory
                    .appendingPathComponent("keyline-recovery-backups-\(UUID())", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: backupFolder) }
                try FileManager.default.createDirectory(at: backupFolder, withIntermediateDirectories: true)
                let legacyBackup = try SchemeArchiveCodec.encodeTransfer(originalSchemes[0])
                let backupFile = backupFolder.appendingPathComponent("schemes-before-keyline-v5-fixture.json")
                try legacyBackup.write(to: backupFile)
                try Data("bad".utf8).write(to: backupFolder.appendingPathComponent("schemes-before-keyline-v5-bad.json"))
                try Data("other".utf8).write(to: backupFolder.appendingPathComponent("unrelated.json"))
                let corrupt = Data("broken-file-recovery".utf8)
                fileDefaults.set(corrupt, forKey: RemoteSchemeStore.storageKey)
                let store = RemoteSchemeStore(defaults: fileDefaults, preferenceDomain: fileSuite,
                                              backupDirectory: backupFolder)
                let candidates = store.availableBackups()
                check(candidates.count == 1 && candidates[0].name == backupFile.lastPathComponent,
                      "file backup discovery validates and ignores unrelated/invalid files")
                check(store.restoreBackup(candidates[0]) && store.loadError == nil &&
                      store.schemes.first?.id == originalSchemes[0].id,
                      "file-backed old backup restores and migrates")
                let files = try FileManager.default.contentsOfDirectory(atPath: backupFolder.path)
                let recoveryFiles = files.filter { $0.hasPrefix("schemes-recovery-backup-") && $0.hasSuffix(".json") }
                let savedRecovery = recoveryFiles.count == 1
                    ? try Data(contentsOf: backupFolder.appendingPathComponent(recoveryFiles[0])) : nil
                let unchangedBackup = try Data(contentsOf: backupFile) == legacyBackup
                check(recoveryFiles.count == 1 && savedRecovery == corrupt && unchangedBackup &&
                      files.contains("unrelated.json"),
                      "file recovery preserves original bytes in a new file without overwriting backups")
            }
        } catch { check(false, "unexpected error: \(error)") }
        FileHandle.standardOutput.write(Data("[NORMALIZATION-TEST] \(checks - failures)/\(checks); isolated data only; no hardware or installed app changes\n".utf8))
        return failures == 0
    }
}
#endif
