#if DEBUG
import Foundation
import CoreGraphics

@MainActor
enum RemoteSchemeSelfTest {
    static func run() -> Bool {
        var count = 0, failures = 0
        func check(_ result: @autoclosure () -> Bool, _ name: String) {
            count += 1
            if !result() { failures += 1; FileHandle.standardError.write(Data("[SCHEME-TEST] FAIL \(name)\n".utf8)) }
        }
        let firstLaunchPreferences: [(String, [String: Any])] = [
            ("empty", [:]), ("language only", [AppLanguage.defaultsKey: "en"]),
            ("audio and logging only", [AppStorage.keylineAudioEnabledKey: true, AppStorage.loggingEnabledKey: true]),
            ("unsupported device only", ["remoteMapping.unsupported.03": "disabled"]),
        ]
        for (label, preferences) in firstLaunchPreferences {
            let freshSuite = "local.keyline.fresh-library-test.\(UUID())"
            let freshDefaults = UserDefaults(suiteName: freshSuite)!
            defer { freshDefaults.removePersistentDomain(forName: freshSuite) }
            for (key, value) in preferences { freshDefaults.set(value, forKey: key) }
            let library = RemoteSchemeStore(defaults: freshDefaults, preferenceDomain: freshSuite)
            let firstArchive = freshDefaults.data(forKey: RemoteSchemeStore.storageKey)
            check(library.schemes.map(\.name) == [RemoteScheme.defaultName, "Codex", "浏览器", "听小灶"],
                  "fresh library contains four ordered product presets")
            check(library.schemes.map { $0.scope.bundleIdentifier } == [nil, "com.openai.codex", "com.apple.Safari", "app.littlestove.player.direct"],
                  "preset application identities are explicit, not scheme-name guesses")
            check(library.schemes.first(where: { $0.preset == .tingxiaozao })?.scope ==
                  .application(bundleIdentifier: "app.littlestove.player.direct", name: "听小灶"),
                  "LittleStove preset uses current application display name without changing identity")
            let fn = ShortcutRecordingSupport.make(keyCode: 63, flags: [])
            check(library.error == nil && library.schemes.count == 4 && library.schemes.filter(\.enabled).map(\.preset) == [.global],
                  "fresh library enables only Global (\(label))")
            check(library.resolve(remote: .chromecast, button: "voice", bundleIdentifier: "com.apple.Terminal") == .shortcut(fn),
                  "fresh Global uses modern Fn binding outside Codex")
            check(library.schemes.allSatisfy { scheme in
                guard let preset = scheme.preset else { return false }
                return scheme.bindings == RemoteSchemeStore.defaultBindings(preset: preset)
            }, "fresh built-ins use modern presets, not migrated targets")
            let reopened = RemoteSchemeStore(defaults: freshDefaults, preferenceDomain: freshSuite)
            check(firstArchive != nil && reopened.schemes == library.schemes && freshDefaults.data(forKey: RemoteSchemeStore.storageKey) == firstArchive,
                  "repeated launch reuses identical archive and scheme identities")
            freshDefaults.set("codex", forKey: AppStorage.remoteControlModeKey)
            check(RemoteSchemeStore(defaults: freshDefaults, preferenceDomain: freshSuite).schemes == library.schemes &&
                  freshDefaults.data(forKey: RemoteSchemeStore.storageKey) == firstArchive,
                  "a valid archive still takes priority over a conflicting legacy setting")
        }
        do {
            let supplied = RemoteSchemeStore.defaultBindings(preset: .tingxiaozao)["chromecast"]!
            let expected: [String: (UInt16, UInt64)] = ["01": (33, 0), "08": (7, 0), "0A": (49, 0),
                "0B": (17, 1179658), "0E": (3, 0), "0F": (1, 0), "11": (30, 0), "voice": (63, 8388608)]
            for button in RemoteProfiles.buttons(for: .chromecast).filter(\.remappable) {
                if let (code, flags) = expected[button.id] {
                    if case let .shortcut(shortcut) = supplied[button.id] {
                        check(shortcut.keyCode == code && shortcut.flags == flags,
                              "user supplied LittleStove target identity preserved: \(button.id)")
                    } else { check(false, "user supplied LittleStove key missing: \(button.id)") }
                } else { check(supplied[button.id] == .inherit, "unspecified LittleStove button inherits Global: \(button.id)") }
            }
        }
        do {
            let suite = "local.keyline.retired-presets-test.\(UUID())"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            var original = RemoteSchemeArchive.starter(enabled: .global, bindings: RemoteSchemeStore.defaultBindings(preset:))
            original.schemes.removeLast()
            for (preset, name, identifier) in [(RemoteScheme.Preset.weread, "我的阅读", "com.tencent.weread"),
                                               (.tingxiaozao, "我的音乐", "app.littlestove.player.direct")] {
                original.schemes.append(RemoteScheme(id: UUID(), name: name,
                    scope: .application(bundleIdentifier: identifier, name: name), enabled: false,
                    preset: preset, bindings: RemoteSchemeStore.defaultBindings(preset: preset)))
            }
            let data = try! SchemeArchiveCodec.encodeLibrary(original)
            defaults.set(data, forKey: RemoteSchemeStore.storageKey)
            let existing = RemoteSchemeStore(defaults: defaults, preferenceDomain: suite)
            check(existing.error == nil && existing.schemes == original.schemes &&
                  defaults.data(forKey: RemoteSchemeStore.storageKey) == data,
                  "retiring built-in templates preserves previously saved user schemes")
        }
        do {
            let suite = "local.keyline.three-preset-upgrade.\(UUID())"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            var original = RemoteSchemeArchive.starter(enabled: .codex, bindings: RemoteSchemeStore.defaultBindings(preset:))
            original.schemes.removeLast()
            let data = try! SchemeArchiveCodec.encodeLibrary(original)
            defaults.set(data, forKey: RemoteSchemeStore.storageKey)
            let existing = RemoteSchemeStore(defaults: defaults, preferenceDomain: suite)
            check(existing.schemes == original.schemes && defaults.data(forKey: RemoteSchemeStore.storageKey) == data,
                  "upgrading never inserts, renames or enables presets in an existing library")
        }
        do {
            let suite = "local.keyline.default-copy-test.\(UUID())"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            var legacy = RemoteSchemeArchive.starter(enabled: .browser, bindings: RemoteSchemeStore.defaultBindings(preset:)).schemes
            let builtIn = legacy[0].id
            legacy[0].name = "全局"
            legacy[1].name = "Café"
            legacy[2].name = "Cafe\u{301}" // An existing canonical collision stays readable.
            let legacyRows = try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy))
            let original = try JSONSerialization.data(withJSONObject: ["version": 4, "schemes": legacyRows])
            defaults.set(original, forKey: RemoteSchemeStore.storageKey)
            var rejectWrite = false
            let store = RemoteSchemeStore(defaults: defaults, preferenceDomain: suite, persist: { data in
                if rejectWrite { throw SchemeStoreError.persistence("fixture write rejected") }
                defaults.set(data, forKey: RemoteSchemeStore.storageKey)
            })
            check(store.global?.id == builtIn && store.global?.name == RemoteScheme.defaultName && store.global?.enabled == false,
                  "v4 migrates the known name in place and keeps the route off")
            check(defaults.data(forKey: "remoteSchemes.beforeV5") == original && Array(store.schemes.dropFirst()) == Array(legacy.dropFirst()),
                  "v4 backup is exact; historical equivalent names and application data survive")
            check(!store.delete(builtIn) && !store.canDelete(builtIn), "built-in identity prevents deleting the old UUID")
            let base = String(repeating: "长", count: 80)
            check(store.update(builtIn) { $0.name = base }, "store uses the full existing name limit")
            let suffix = L10n.key("副本")
            let firstName = String(base.prefix(80 - suffix.count)) + suffix
            let app = store.create(name: "  " + firstName + "  ", scope: .application(bundleIdentifier: "example.other", name: "Other"))!
            let first = store.duplicate(builtIn)!
            let second = store.duplicate(builtIn)!
            check(store.scheme(first)?.name == String(base.prefix(78 - suffix.count)) + suffix + " 1" &&
                  store.scheme(second)?.name == String(base.prefix(78 - suffix.count)) + suffix + " 2",
                  "cross-scope name occupancy and long names reserve space for the complete numbered suffix")
            check(store.scheme(first)?.preset == nil && store.scheme(first)?.scope == .global &&
                  store.scheme(first)?.bindings == store.scheme(builtIn)?.bindings && store.scheme(first)?.enabled == false &&
                  store.global?.id == builtIn, "default duplication selects no runtime route and keeps independent identity")
            check(!store.update(first) { $0.name = "  Cafe\u{301}  " } &&
                  !store.update(first) { $0.name = "  " } &&
                  !store.update(first) { $0.name = String(repeating: "长", count: 81) } &&
                  store.update(first) { $0.name = "  " + store.scheme(first)!.name + "  " },
                  "rename rejects new duplicate, blank and overlong names and accepts own title")
            let renamed = "新" + store.scheme(first)!.name.dropFirst()
            check(store.update(first) { $0.name = renamed } && store.scheme(first)?.name == renamed &&
                  renamed.count == RemoteScheme.maximumNameLength && renamed.hasSuffix(suffix + " 1"),
                  "changing the first character preserves the whole boundary name and numbered suffix")
            let overlong = String(repeating: "👩🏻‍💻", count: RemoteScheme.maximumNameLength + 1)
            let beforeOverlong = defaults.data(forKey: RemoteSchemeStore.storageKey)
            check(!store.update(first) { $0.name = overlong } && store.error == "方案名称需要 1–80 个字符" &&
                  store.scheme(first)?.name == renamed && defaults.data(forKey: RemoteSchemeStore.storageKey) == beforeOverlong,
                  "an overlong composed-character name reports the limit and does not truncate or write")
            let browser = legacy[2].id
            let appCopy = store.duplicate(browser)!
            check(store.scheme(appCopy)?.scope == store.scheme(browser)?.scope &&
                  store.scheme(appCopy)?.bindings == store.scheme(browser)?.bindings &&
                  store.conflictingScheme(for: store.scheme(appCopy)!)?.id == browser &&
                  !store.update(appCopy) { $0.enabled = true }, "application duplicate keeps scope, bindings and enable conflict")
            check(store.delete(app) && store.delete(second), "ordinary copies can be deleted")
            let changed = ShortcutRecordingSupport.make(keyCode: 40, flags: [])
            check(store.setBinding(.shortcut(changed), button: "03", remote: .chromecast, scheme: first) &&
                  store.scheme(first)?.bindings != store.scheme(builtIn)?.bindings &&
                  store.resolve(remote: .chromecast, button: "03", bundleIdentifier: "example.other") == .disabled,
                  "editing a copy keeps the paused route and original bindings")
            let beforeSwitch = store.schemes, revision = store.revision
            let persisted = defaults.data(forKey: RemoteSchemeStore.storageKey)
            var refreshes = 0
            store.onDidChange = { refreshes += 1 }
            rejectWrite = true
            check(!store.update(first) { $0.enabled = true } && store.global?.id == builtIn &&
                  store.schemes == beforeSwitch && store.revision == revision && refreshes == 0 &&
                  defaults.data(forKey: RemoteSchemeStore.storageKey) == persisted, "failed switch is atomic on disk and in memory")
            rejectWrite = false
            check(store.update(first) { $0.enabled = true } && store.global?.id == first &&
                  store.schemes.filter { $0.isGlobal && $0.enabled }.map(\.id) == [first],
                  "explicit enable switches the unique default")
            let switchRecovery = SchemeRecovery(title: "撤销默认切换", revision: store.revision, selection: first)
            _ = try store.exportScheme(first)
            check(switchRecovery.title(at: store.revision) != nil && store.undo() &&
                  store.global?.id == builtIn && store.global?.enabled == false,
                  "a read-only export preserves switch recovery and undo restores the prior paused default")
            check(store.update(first) { $0.enabled = true } && switchRecovery.title(at: store.revision) == nil,
                  "a later persisted change invalidates the previous recovery action")
            check(store.activeScheme(for: "com.apple.Safari")?.id == browser && store.activeScheme(for: nil)?.id == first,
                  "reported route uses the same application precedence and active fallback as binding resolution")
            let reopened = RemoteSchemeStore(defaults: defaults, preferenceDomain: suite)
            check(reopened.global?.id == first && reopened.resolve(remote: .chromecast, button: "03", bundleIdentifier: nil) == .shortcut(changed),
                  "restart restores switched default and unmatched resolution")
            check(store.delete(first) && store.global?.id == builtIn && store.global?.enabled == true && store.undo() && store.global?.id == first,
                  "deleting an enabled default restores the built-in and undo restores the active copy")
            let builtInName = store.scheme(builtIn)!.displayName
            let expectedImportName = store.availableName(base: builtInName, suffix: suffix)
            let beforeDefaultImport = store.schemes
            let beforeDefaultGlobal = store.global
            let inheritedBefore = store.resolve(remote: .chromecast, button: "03", bundleIdentifier: "com.apple.Safari")
            let exported = try store.exportScheme(builtIn)
            let importRevision = store.revision
            check(store.importData(exported), "single default transfer imports")
            let importedDefault = store.schemes.last!
            check(importedDefault.isGlobal && !importedDefault.enabled && importedDefault.preset == nil &&
                  importedDefault.id != builtIn && importedDefault.id != first &&
                  importedDefault.name == expectedImportName &&
                  importedDefault.bindings == store.scheme(builtIn)?.bindings,
                  "default import appends a disabled independent copy with copy naming")
            check(store.revision == importRevision + 1 && store.global == beforeDefaultGlobal &&
                  Array(store.schemes.dropLast()) == beforeDefaultImport &&
                  store.resolve(remote: .chromecast, button: "03", bundleIdentifier: "com.apple.Safari") == inheritedBefore,
                  "default import preserves original bindings, enabled state and application inheritance")
            check(store.undo() && store.schemes == beforeDefaultImport && store.global == beforeDefaultGlobal,
                  "undo restores the exact pre-import default library")
            let afterUndoRevision = store.revision
            let diskBeforeFailedImport = defaults.data(forKey: RemoteSchemeStore.storageKey)
            rejectWrite = true
            check(!store.importData(exported) && store.error != nil && store.schemes == beforeDefaultImport &&
                  store.revision == afterUndoRevision && defaults.data(forKey: RemoteSchemeStore.storageKey) == diskBeforeFailedImport,
                  "failed default import save leaves original configuration unchanged")
            rejectWrite = false
            store.dismissError()
            check(store.importData(exported), "repeated default import succeeds")
            let firstRepeatedImport = store.schemes.last!
            check(firstRepeatedImport.id != importedDefault.id && firstRepeatedImport.name == expectedImportName &&
                  !firstRepeatedImport.enabled && firstRepeatedImport.bindings == store.scheme(builtIn)?.bindings,
                  "repeated default import creates a fresh disabled copy")
            let afterFirstRepeatedImport = store.schemes
            let secondExpectedName = store.availableName(base: builtInName, suffix: suffix)
            check(store.importData(exported), "another repeated default import succeeds")
            let secondRepeatedImport = store.schemes.last!
            check(secondRepeatedImport.id != firstRepeatedImport.id && secondRepeatedImport.name == secondExpectedName &&
                  secondExpectedName != firstRepeatedImport.name && !secondRepeatedImport.enabled &&
                  Array(store.schemes.dropLast()) == afterFirstRepeatedImport && store.global == beforeDefaultGlobal,
                  "repeated default imports deduplicate names and keep the original route")
            let originalFirstBindings = store.scheme(first)?.bindings
            let importedResolution = SchemeResolution.shortcut(ShortcutRecordingSupport.make(keyCode: 126, flags: []))
            check(store.update(firstRepeatedImport.id) { $0.enabled = true } &&
                  store.global?.id == firstRepeatedImport.id && store.global?.enabled == true &&
                  store.scheme(first)?.enabled == false && store.scheme(first)?.bindings == originalFirstBindings &&
                  store.resolve(remote: .chromecast, button: "03", bundleIdentifier: "com.apple.Safari") == importedResolution &&
                  importedResolution != inheritedBefore,
                  "manual enable switches the default and application inheritance follows the new default")
            check(store.undo() && store.global?.id == first && store.global?.enabled == true &&
                  store.resolve(remote: .chromecast, button: "03", bundleIdentifier: "com.apple.Safari") == inheritedBefore,
                  "undo default switch restores original default and inheritance")
            check(store.update(first) { $0.enabled = false } && store.global?.id == first && store.global?.enabled == false,
                  "pause fixture default")
            let paused = RemoteSchemeStore(defaults: defaults, preferenceDomain: suite)
            check(paused.global?.id == first && paused.global?.enabled == false, "the selected paused copy survives restart")
            check(store.delete(first) && store.global?.id == builtIn && store.global?.enabled == false &&
                  store.undo() && store.global?.id == first && store.global?.enabled == false,
                  "deleting the paused selection and undo both preserve the pause")
        } catch { check(false, "default copy fixture: \(error)") }
        do {
            let mixedAppName = "默认方案副本"
            let defaultBindings = RemoteSchemeStore.defaultBindings(preset: .global)
            let mixedDefault = RemoteScheme(id: UUID(), name: "默认方案", scope: .global, enabled: true,
                                            preset: .global, bindings: defaultBindings)
            let mixedApp = RemoteScheme(id: UUID(), name: mixedAppName,
                                        scope: .application(bundleIdentifier: "example.review.samebatch", name: "Same Batch"),
                                        enabled: true, preset: nil, bindings: [:])
            let orders: [(String, [RemoteScheme], [String])] = [
                ("app-first", [mixedApp, mixedDefault], [mixedAppName, "默认方案副本 1"]),
                ("default-first", [mixedDefault, mixedApp], ["默认方案副本 1", mixedAppName])
            ]
            for (label, order, expectedBatchNames) in orders {
                let suite = "local.keyline.mixed-import-test.\(UUID())"
                let defaults = UserDefaults(suiteName: suite)!
                defer { defaults.removePersistentDomain(forName: suite) }
                var rejectWrite = false
                var persisted: Data?
                let store = RemoteSchemeStore(defaults: defaults, preferenceDomain: suite, persist: { data in
                    if rejectWrite { throw SchemeStoreError.persistence("fixture write rejected") }
                    defaults.set(data, forKey: RemoteSchemeStore.storageKey)
                    persisted = data
                })
                guard let originalGlobal = store.global?.id,
                      let browser = store.schemes.first(where: { $0.preset == .browser })?.id else {
                    check(false, "mixed fixture store has defaults")
                    continue
                }
                let changed = ShortcutRecordingSupport.make(keyCode: 40, flags: [])
                check(store.setBinding(.shortcut(changed), button: "03", remote: .chromecast, scheme: originalGlobal) &&
                      store.update(browser) { $0.enabled = true },
                      "mixed fixture configures original global and inheriting app (\(label))")
                let beforeImport = store.schemes
                let originalDefault = store.global
                let inheritedBefore = store.resolve(remote: .chromecast, button: "03", bundleIdentifier: "com.apple.Safari")
                let originalBindings = store.scheme(originalGlobal)?.bindings
                let persistedBefore = defaults.data(forKey: RemoteSchemeStore.storageKey)
                let revisionBefore = store.revision
                let rows = try order.map { try JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) }
                let data = try JSONSerialization.data(withJSONObject: ["version": 4, "schemes": rows])
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("Keyline-Mixed-\(UUID()).json")
                defer { try? FileManager.default.removeItem(at: file) }
                try data.write(to: file)
                if case let .addsDefaultCopy(copyID) = store.importFile(file) {
                    let copy = store.scheme(copyID)
                    let importedBatch = Array(store.schemes.suffix(2))
                    check(importedBatch.map(\.name) == expectedBatchNames &&
                          Set(importedBatch.map(\.id)).count == 2 &&
                          !importedBatch.map(\.id).contains(mixedApp.id) &&
                          !importedBatch.map(\.id).contains(mixedDefault.id),
                          "mixed archive preserves input order and assigns unique default copy name (\(label))")
                    check(copy?.isGlobal == true && copy?.enabled == false && copy?.preset == nil &&
                          copy?.name == "默认方案副本 1" && copy?.bindings == defaultBindings,
                          "mixed archive default copy stays disabled and copies imported bindings (\(label))")
                    check(importedBatch.contains { !$0.isGlobal && $0.name == mixedAppName && !$0.enabled && $0.preset == nil },
                          "mixed archive keeps same-batch application name and appends it disabled (\(label))")
                    check(store.revision == revisionBefore + 1 && store.global == originalDefault &&
                          Array(store.schemes.prefix(beforeImport.count)) == beforeImport &&
                          store.scheme(originalGlobal)?.bindings == originalBindings &&
                          store.resolve(remote: .chromecast, button: "03", bundleIdentifier: "com.apple.Safari") == inheritedBefore,
                          "mixed archive keeps original config, selection and inheritance unchanged (\(label))")
                    check(store.undo() && store.schemes == beforeImport && store.global == originalDefault &&
                          defaults.data(forKey: RemoteSchemeStore.storageKey) == persistedBefore,
                          "mixed archive undo restores exact pre-import library and persisted state (\(label))")
                } else { check(false, "mixed archive reports added default copy (\(label))") }
                let beforeFailure = store.schemes
                let failureRevision = store.revision
                let canUndoBefore = store.canUndo
                let diskBeforeFailure = defaults.data(forKey: RemoteSchemeStore.storageKey)
                rejectWrite = true
                check(store.importFile(file) == nil && store.error != nil &&
                      store.schemes == beforeFailure && store.revision == failureRevision &&
                      store.canUndo == canUndoBefore && defaults.data(forKey: RemoteSchemeStore.storageKey) == diskBeforeFailure &&
                      persisted == diskBeforeFailure,
                      "mixed archive persistence failure leaves memory, disk and undo unchanged (\(label))")
                rejectWrite = false
                store.dismissError()
            }
        } catch { check(false, "mixed import fixture: \(error)") }
        let legacyOnlyCases: [(String, Any, RemoteScheme.Preset, UInt16, SchemeResolution?)] = [
            (AppStorage.remoteControlModeKey, "global", .global, 58, nil),
            (AppStorage.inputTriggerKeyKey, "command", .codex, 54, nil),
            ("remoteMapping.chromecast.03", "disabled", .codex, 58, .disabled),
            ("remoteCustomMapping.chromecast.03", Data([0x00]), .codex, 58, nil),
        ]
        for (key, value, enabledPreset, voiceCode, arrowOverride) in legacyOnlyCases {
            let legacySuite = "local.keyline.single-legacy-key.\(UUID())"
            let legacyDefaults = UserDefaults(suiteName: legacySuite)!
            defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
            legacyDefaults.set(value, forKey: key)
            let library = RemoteSchemeStore(defaults: legacyDefaults, preferenceDomain: legacySuite)
            let activeApp = enabledPreset == .global ? "com.apple.Terminal" : "com.openai.codex"
            let voice = ShortcutRecordingSupport.make(keyCode: voiceCode, flags: [])
            let arrow = ShortcutRecordingSupport.make(keyCode: 126, flags: [])
            check(library.error == nil && library.schemes.filter(\.enabled).map(\.preset) == [enabledPreset], "legacy route selected by \(key)")
            check(library.resolve(remote: .chromecast, button: "voice", bundleIdentifier: activeApp) == .shortcut(voice) &&
                  library.resolve(remote: .chromecast, button: "03", bundleIdentifier: activeApp) == (arrowOverride ?? .shortcut(arrow)),
                  "legacy route preserves persisted settings and fallback values for \(key)")
        }
        let suite = "local.keyline.schemes-test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("codex", forKey: AppStorage.remoteControlModeKey)
        let store = RemoteSchemeStore(defaults: defaults, preferenceDomain: suite)
        check(store.error == nil && store.schemes.count == 4, "first migration succeeds")
        do {
            let id = store.global!.id
            check(!store.canUndo, "initialization does not add user undo history")
            check(store.update(id) { $0.name = "My Global" }, "fixture edit creates real undo history")
            let editRevision = store.revision
            let edited = store.schemes
            do {
                _ = try store.exportScheme(id)
                check(store.schemes == edited && store.revision == editRevision && store.canUndo,
                      "export preserves library, revision and earlier edit history")
            } catch { check(false, "export fixture succeeds") }
            let unchangedRevision = store.revision
            check(store.update(id) { $0.name = "My Global" } && store.revision == unchangedRevision,
                  "no-op edit does not add a revision")
            check(store.update(id) { $0.name = "Another Global" }, "later edit advances revision")
            check(store.undo() && store.undo() && !store.canUndo, "header undo restores actual edits only")
        }
        let global = store.global!.id
        let codex = store.schemes.first { $0.preset == .codex }!.id
        let browser = store.schemes.first { $0.preset == .browser }!.id
        let code = "com.openai.codex"
        let preSchemeHomeDefault = SchemeBinding.shortcut(ShortcutRecordingSupport.make(keyCode: 103, flags: .maskSecondaryFn))
        let defaultReturn = SchemeBinding.shortcut(ShortcutRecordingSupport.make(keyCode: 36, flags: []))
        let buttonIDs = ["03", "04", "05", "06", "07", "0B", "0A", "0E", "voice", "08", "0F", "01", "11", "0C", "0D"]
        check(RemoteProfiles.buttons(for: .chromecast).map(\.id) == buttonIDs, "physical IDs and presentation order preserved")
        func key(_ code: UInt16, _ flags: CGEventFlags = []) -> SchemeBinding {
            .shortcut(ShortcutRecordingSupport.make(keyCode: code, flags: flags))
        }
        func media(_ key: SystemMediaShortcut.Key) -> SchemeBinding { .media(SystemMediaShortcut(key: key)) }
        let preSchemeCommonKeys: [String: SchemeBinding] = ["03": key(126), "04": key(125), "05": key(123), "06": key(124),
            "0B": key(53), "0A": preSchemeHomeDefault, "08": media(.mute), "0C": media(.volumeUp), "0D": media(.volumeDown)]
        // Reference default scheme export (scheme archive version 4): every
        // shortcut/media identity and modifier side must match exactly.
        let referenceDefaultJSON = #"""
        {"version":4,"schemes":[{"id":"C03D8365-6AF1-434C-A440-C011D4AA8897","name":"默认方案","scope":{"global":{}},"enabled":true,"preset":"global","bindings":{"chromecast":{"01":{"shortcut":{"_0":{"flags":1048584,"keyCode":8,"label":"左⌘C"}}},"03":{"shortcut":{"_0":{"flags":0,"keyCode":126,"label":"↑"}}},"04":{"shortcut":{"_0":{"flags":0,"keyCode":125,"label":"↓"}}},"05":{"shortcut":{"_0":{"flags":0,"keyCode":123,"label":"←"}}},"06":{"shortcut":{"_0":{"flags":0,"keyCode":124,"label":"→"}}},"07":{"media":{"_0":{"flags":0,"key":16}}},"08":{"media":{"_0":{"flags":0,"key":7}}},"0A":{"shortcut":{"_0":{"flags":0,"keyCode":36,"label":"Return"}}},"0B":{"shortcut":{"_0":{"flags":0,"keyCode":53,"label":"Esc"}}},"0C":{"media":{"_0":{"flags":0,"key":0}}},"0D":{"media":{"_0":{"flags":0,"key":1}}},"0E":{"shortcut":{"_0":{"flags":393219,"keyCode":48,"label":"左⌃左⇧Tab"}}},"0F":{"shortcut":{"_0":{"flags":262145,"keyCode":48,"label":"左⌃Tab"}}},"11":{"shortcut":{"_0":{"flags":1048584,"keyCode":9,"label":"左⌘V"}}},"voice":{"shortcut":{"_0":{"flags":8388608,"keyCode":63,"label":"Fn / Globe"}}}}}}]}
        """#
        do {
            let priorLanguage = AppLanguage.previewLanguage
            defer { AppLanguage.previewLanguage = priorLanguage }
            AppLanguage.previewLanguage = .simplifiedChinese
            let reference = try RemoteSchemeStore.previewImport(Data(referenceDefaultJSON.utf8))
            let defaults = RemoteSchemeStore.defaultBindings(preset: .global)
            check(reference.count == 1 && reference[0].bindings == defaults,
                  "default global preset matches all 15 bindings in the reference v4 JSON")
            let defaultScheme = RemoteScheme(id: UUID(), name: RemoteScheme.defaultName, scope: .global,
                                             enabled: true, preset: .global, bindings: defaults)
            let exported = try SchemeArchiveCodec.encodeTransfer(defaultScheme)
            let exportedPreview = try RemoteSchemeStore.previewImport(exported)
            check(exportedPreview.count == 1 && exportedPreview[0].bindings == reference[0].bindings,
                  "default global export round-trips the reference bindings and labels")
        } catch { check(false, "reference default JSON fixture: \(error)") }
        let globalReferenceKeys: [String: SchemeBinding] = [
            "01": key(8, CGEventFlags(rawValue: 1048584)),
            "03": key(126), "04": key(125), "05": key(123), "06": key(124),
            "07": media(.playPause),
            "08": media(.mute),
            "0A": key(36), "0B": key(53),
            "0C": media(.volumeUp), "0D": media(.volumeDown),
            "0E": key(48, CGEventFlags(rawValue: 393219)),
            "0F": key(48, CGEventFlags(rawValue: 262145)),
            "11": key(9, CGEventFlags(rawValue: 1048584)),
            "voice": key(63)
        ]
        let browserOverrides: [String: SchemeBinding] = ["voice": key(63), "0E": key(33, [.maskCommand, .maskShift]),
            "0F": key(30, [.maskCommand, .maskShift]), "11": key(37, .maskCommand), "0B": key(33, .maskCommand)]
        let codexOverrides: [String: SchemeBinding] = ["voice": key(63), "0E": key(48, [.maskControl, .maskShift]),
            "0F": key(48, .maskControl), "11": key(45, .maskCommand), "03": key(116), "04": key(121)]
        for (preset, overrides, fallback) in [(RemoteScheme.Preset.global, globalReferenceKeys, SchemeBinding.disabled),
                                              (.codex, codexOverrides, .inherit), (.browser, browserOverrides, .inherit)] {
            let expected = Dictionary(uniqueKeysWithValues: buttonIDs.map { ($0, overrides[$0] ?? fallback) })
            check(RemoteSchemeStore.defaultBindings(preset: preset)["chromecast"] == expected, "complete preset remains unchanged: \(preset)")
        }
        // Label localization across all three display languages and v4 export.
        do {
            let priorLanguage = AppLanguage.previewLanguage
            defer { AppLanguage.previewLanguage = priorLanguage }
            let expectedChineseLabels = ["01": "左⌘C", "03": "↑", "04": "↓", "05": "←", "06": "→",
                "0A": "Return", "0B": "Esc", "0E": "左⌃左⇧Tab", "0F": "左⌃Tab", "11": "左⌘V", "voice": "Fn / Globe"]
            let expectedEnglishLabels = ["01": "L⌘C", "03": "↑", "04": "↓", "05": "←", "06": "→",
                "0A": "Return", "0B": "Esc", "0E": "L⌃L⇧Tab", "0F": "L⌃Tab", "11": "L⌘V", "voice": "Fn / Globe"]
            for (language, expectedLabels) in [(AppLanguage.simplifiedChinese, expectedChineseLabels),
                                               (.traditionalChinese, expectedChineseLabels),
                                               (.english, expectedEnglishLabels)] {
                AppLanguage.previewLanguage = language
                let bindings = RemoteSchemeStore.defaultBindings(preset: .global)["chromecast"] ?? [:]
                for (button, label) in expectedLabels {
                    guard case let .shortcut(shortcut) = bindings[button] else {
                        check(false, "localized default label shortcut exists: \(language.rawValue) \(button)")
                        continue
                    }
                    check(shortcut.label == label, "localized default label: \(language.rawValue) \(button)")
                }
                let defaultScheme = RemoteScheme(id: UUID(), name: RemoteScheme.defaultName, scope: .global,
                                                 enabled: true, preset: .global,
                                                 bindings: ["chromecast": bindings])
                let data = try SchemeArchiveCodec.encodeTransfer(defaultScheme)
                let object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
                let schemes = object["schemes"] as! [[String: Any]]
                let chromecast = (schemes[0]["bindings"] as! [String: Any])["chromecast"] as! [String: Any]
                for (button, label) in expectedLabels {
                    let shortcut = (chromecast[button] as! [String: Any])["shortcut"] as! [String: Any]
                    let value = shortcut["_0"] as! [String: Any]
                    check(value["label"] as? String == label, "exported default label: \(language.rawValue) \(button)")
                }
            }
        } catch { check(false, "localized default export fixture: \(error)") }
        let oldDefaults = preSchemeCommonKeys.merging(["07": key(36), "voice": key(58)]) { _, override in override }
        let expectedMigration = Dictionary(uniqueKeysWithValues: buttonIDs.map { ($0, oldDefaults[$0] ?? .disabled) })
        check(store.global?.bindings["chromecast"] == expectedMigration, "pre-scheme defaults are not replaced by the current preset")
        do {
            let suite = "local.keyline.legacy-alias-test.\(UUID())"
            let legacy = UserDefaults(suiteName: suite)!
            defer { legacy.removePersistentDomain(forName: suite) }
            legacy.set("unknown", forKey: "remoteMapping.chromecast.07")
            legacy.set("disabled", forKey: "remoteMapping.chromecast.03")
            legacy.set("commandC", forKey: "remoteMapping.chromecast.04")
            legacy.set("playPause", forKey: "remoteMapping.chromecast.05")
            legacy.set("sleep", forKey: "remoteMapping.chromecast.06")
            let aliases: [(String, UInt16)] = [("command", 54), ("option", 58), ("control", 59), ("shift", 56)]
            for (alias, code) in aliases {
                legacy.set(alias, forKey: AppStorage.inputTriggerKeyKey)
                let result = SchemeArchiveCodec.readPreSchemePreferences(defaults: legacy)
                var expected = expectedMigration
                expected["voice"] = key(code)
                expected["03"] = .disabled
                expected["04"] = key(8, .maskCommand)
                expected["05"] = media(.playPause)
                expected["06"] = .disabled
                check(result.archive.schemes.first?.bindings["chromecast"] == expected && result.notices.count == 1,
                      "legacy aliases, fallback, and explicit disabled values survive migration: \(alias)")
            }
        }
        do {
            let suite = "local.keyline.home-reset-test.\(UUID())"
            let isolated = UserDefaults(suiteName: suite)!
            defer { isolated.removePersistentDomain(forName: suite) }
            let library = RemoteSchemeStore(defaults: isolated)
            let id = library.global!.id
            let explicitFnH = SchemeBinding.shortcut(ShortcutRecordingSupport.make(keyCode: 4, flags: .maskSecondaryFn))
            _ = library.setBinding(explicitFnH, button: "0A", remote: .chromecast, scheme: id)
            _ = library.update(id) { $0.name = "My global"; $0.enabled = true }
            let reopened = RemoteSchemeStore(defaults: isolated)
            check(reopened.global?.binding("0A", remote: .chromecast) == explicitFnH, "loading a corrected template never overwrites explicit Fn+H")
            let beforeReset = reopened.global!
            check(reopened.reset(id), "explicit global reset succeeds")
            check(reopened.global?.binding("0A", remote: .chromecast) == defaultReturn, "reset writes the reference Return target")
            check(reopened.global?.name == beforeReset.name && reopened.global?.scope == beforeReset.scope && reopened.global?.enabled == beforeReset.enabled,
                  "HOME default reset preserves scheme title, scope and enabled state")
        }
        do {
            // External tools consume ordinary keyboard inputs; labels have no routing semantics.
            let suite = "local.keyline.external-keyboard-test.\(UUID())"
            let isolated = UserDefaults(suiteName: suite)!
            defer { isolated.removePersistentDomain(forName: suite) }
            let library = RemoteSchemeStore(defaults: isolated)
            let id = library.create(name: "用户自定义方案", scope: .application(bundleIdentifier: "com.example.input-target", name: "Target"))!
            let originalGlobal = library.global!
            let codes: [UInt16] = [105, 107, 113, 106, 64, 79, 80, 90]
            for remote in SupportedRemoteID.allCases {
                let button = RemoteProfiles.buttons(for: remote).first { $0.remappable }!.id
                for code in codes {
                    let key = SchemeBinding.shortcut(ShortcutRecordingSupport.make(keyCode: code, flags: []))
                    check(library.setBinding(key, button: button, remote: remote, scheme: id), "ordinary extended function target saves")
                    check(library.scheme(id)?.binding(button, remote: remote) == key, "ordinary target identity retained")
                }
            }
            check(library.update(id) { $0.enabled = true }, "ordinary keyboard scheme enables")
            let beforeRename = library.scheme(id)!
            let beforeResolution = library.resolve(remote: .chromecast, button: "03", bundleIdentifier: "com.example.input-target")
            check(library.update(id) { $0.name = "任意名称" }, "ordinary scheme rename")
            check(library.scheme(id)?.bindings == beforeRename.bindings && library.scheme(id)?.scope == beforeRename.scope, "rename cannot change targets or scope")
            check(library.resolve(remote: .chromecast, button: "03", bundleIdentifier: "com.example.input-target") == beforeResolution, "routing independent from scheme name")
            do {
                let data = try library.exportScheme(id)
                let preview = try RemoteSchemeStore.previewImport(data)
                check(preview.count == 1 && !preview[0].enabled && preview[0].bindings == beforeRename.bindings, "generic archive preserves targets but previews disabled")
                check(library.importData(data), "generic archive imports without tool-specific code")
                let imported = library.schemes.last!
                check(imported.id != id && !imported.enabled && imported.name == "任意名称", "generic imported scheme remains ordinary user data")
                check(library.global == originalGlobal, "generic app import never alters global scheme")
                let reopened = RemoteSchemeStore(defaults: isolated)
                check(reopened.schemes == library.schemes, "ordinary keyboard schemes survive reopening")
            } catch { check(false, "ordinary keyboard archive validation: \(error)") }
        }
        // Reference default scheme maps Home to Return, matching the v4 export.
        check(RemoteSchemeStore.defaultBindings(preset: .global)[SupportedRemoteID.chromecast.rawValue]?["0A"] == defaultReturn,
              "global Home template uses the reference Return binding")
        let arrow = ShortcutRecordingSupport.make(keyCode: 126, flags: [])
        let next = ShortcutRecordingSupport.make(keyCode: 48, flags: .maskControl)
        // The actual modal uses this draft; cancelled editing has no store effects.
        let draftBaseline = store.schemes
        let draftRevision = store.revision
        var draft = SchemeBindingDraft(.shortcut(arrow))
        draft.kind = .disabled
        check(draft.value == .disabled, "editor draft selects disabled")
        draft.kind = .inherit
        check(draft.value == .inherit, "editor draft selects inherit")
        draft.kind = .custom
        check(draft.value == .shortcut(arrow), "editor state switching preserves custom shortcut")
        check(store.schemes == draftBaseline && store.revision == draftRevision, "uncommitted editor draft never writes library")
        var emptyDraft = SchemeBindingDraft(.disabled)
        emptyDraft.kind = .custom
        check(emptyDraft.value == nil, "empty custom draft cannot silently disable or inherit")
        let voiceDraft = SchemeBindingDraft(.shortcut(next))
        check(voiceDraft.value == .shortcut(next), "legacy voice draft migrates to ordinary shortcut without IME mode")
        let mediaDraft = SchemeBindingDraft(.media(SystemMediaShortcut(key: .mute)))
        check(mediaDraft.value == .media(SystemMediaShortcut(key: .mute)), "editing a media binding preserves its key")
        let caps = ShortcutRecordingSupport.make(keyCode: 0x39, flags: [])
        let capsChoice = RecordedShortcut.keyboard(caps)
        let capsToggleTitle = "Caps Lock（切换系统大小写锁定）"
        check(ShortcutChoiceGroup.title(for: capsChoice) == capsToggleTitle && caps.label == "Caps Lock",
              "picker explains standalone Caps without changing the recorded label")
        let rightShift = KeyboardModifier.rightShift
        let chordFlags = rightShift.flag.union(rightShift.sideFlag).union(.maskSecondaryFn)
        let capsChord = ShortcutRecordingSupport.make(keyCode: caps.keyCode, flags: chordFlags)
        let chordChoice = RecordedShortcut.keyboard(capsChord)
        let capsChoices = ShortcutChoiceGroup.groups().flatMap(\.choices)
        check(capsChoices.contains(capsChoice) && !capsChoices.contains(chordChoice),
              "picker offers the standalone Caps toggle without adding a custom Caps chord")
        check(store.global?.enabled == false, "Codex-only migration keeps global disabled")
        check(store.activeApplication(code)?.id == codex, "Codex-only migration preserves app scope")
        check(store.resolve(remote: .chromecast, button: "03", bundleIdentifier: code) == .shortcut(arrow), "migrated app binding does not inherit disabled global")
        check(store.resolve(remote: .chromecast, button: "03", bundleIdentifier: "com.apple.Terminal") == .disabled, "unmatched scope is suppressed; no hidden native scheme")
        check(!store.hasActiveScheme(bundleIdentifier: nil), "unknown foreground has no app match")
        // User-reported Fn must work on the first assignment, without an IME policy.
        let fn = ShortcutRecordingSupport.make(keyCode: 63, flags: [])
        check(store.setBinding(.shortcut(fn), button: "voice", remote: .chromecast, scheme: codex), "first Fn assignment accepted")
        check(store.scheme(codex)?.binding("voice", remote: .chromecast) == .shortcut(fn), "first Fn persisted")
        check(store.setBinding(.shortcut(arrow), button: "voice", remote: .chromecast, scheme: codex), "microphone key accepts ordinary Down without intent restrictions")
        check(ShortcutChoiceGroup.groups().flatMap(\.choices).contains(.keyboard(ShortcutRecordingSupport.make(keyCode: 48, flags: []))), "microphone fallback includes Tab")
        check(!store.delete(global), "global cannot be deleted")
        let beforeRename = store.scheme(codex)!
        check(store.update(codex) { $0.name = "我的 Codex" }, "rename commits")
        check(store.scheme(codex)?.scope == beforeRename.scope && store.scheme(codex)?.enabled == beforeRename.enabled && store.scheme(codex)?.bindings == beforeRename.bindings,
              "scheme title is independent of application identity, enabled state and bindings")
        check(store.scheme(codex)?.name == "我的 Codex", "rename retained")
        check(store.setBinding(.inherit, button: "03", remote: .chromecast, scheme: codex), "inherit set")
        check(store.resolve(remote: .chromecast, button: "03", bundleIdentifier: code) == .disabled, "inherit with global off is suppressed")
        check(store.update(global) { $0.enabled = true }, "enable global")
        check(store.resolve(remote: .chromecast, button: "03", bundleIdentifier: code) == .shortcut(arrow), "inherit follows global")
        check(store.setBinding(.disabled, button: "03", remote: .chromecast, scheme: global), "disable global key")
        check(store.resolve(remote: .chromecast, button: "03", bundleIdentifier: code) == .disabled, "inherit includes global disabled key")
        check(store.setBinding(.shortcut(next), button: "03", remote: .chromecast, scheme: codex), "local override")
        check(store.resolve(remote: .chromecast, button: "03", bundleIdentifier: code) == .shortcut(next), "local wins over global disabled")
        let duplicate = store.create(name: "第二份", scope: .application(bundleIdentifier: code, name: "Codex"))!
        check(!store.update(duplicate) { $0.enabled = true }, "second enabled app rejected")
        check(store.scheme(codex)?.enabled == true && store.scheme(duplicate)?.enabled == false, "rejection does not replace first app")
        check(store.conflictingScheme(for: store.scheme(duplicate)!)?.id == codex, "conflict links to existing scheme")
        check(store.clear(codex), "clear bindings")
        check(store.scheme(codex)?.binding("03", remote: .chromecast) == .disabled, "clear is disabled, not inherit")
        check(store.reset(codex), "preset reset")
        check(store.scheme(codex)?.name == "我的 Codex" && store.scheme(codex)?.enabled == true,
              "reset preserves name and enabled state")
        check(store.scheme(codex)?.scope.bundleIdentifier == code, "reset preserves scope")
        check(store.delete(browser), "built-in app can be deleted")
        check(store.undo() && store.scheme(browser) != nil, "delete undo restores same ID")
        check(store.delete(codex), "enabled app can be deleted")
        check(store.activeApplication(code) == nil && store.scheme(duplicate)?.enabled == false, "delete never enables another app")
        check(store.undo(), "restore enabled app")
        check(!store.setBinding(.inherit, button: "03", remote: .chromecast, scheme: global), "global cannot inherit itself")
        check(store.setBinding(.shortcut(ShortcutRecordingSupport.make(keyCode: 36, flags: .maskCommand)),
                                button: "07", remote: .chromecast, scheme: codex), "ordinary shortcuts have no send-purpose restriction")
        check(store.setBinding(.shortcut(arrow), button: "voice", remote: .chromecast, scheme: codex), "microphone key uses ordinary keyboard semantics")
        let modifier = ShortcutRecordingSupport.make(keyCode: KeyboardModifier.rightCommand.keyCode, flags: [])
        check(store.setBinding(.shortcut(modifier), button: "voice", remote: .chromecast, scheme: codex), "microphone key stores a side-specific modifier as an ordinary shortcut")
        let media = SystemMediaShortcut(key: .volumeUp, flags: CGEventFlags([.maskAlternate, .maskShift]).rawValue)
        check(store.setBinding(.media(media), button: "0C", remote: .chromecast, scheme: codex), "recorded media binding persists")
        check(store.resolve(remote: .chromecast, button: "0C", bundleIdentifier: code) == .media(media), "media follows explicit app profile")
        check(store.setBinding(.media(media), button: "voice", remote: .chromecast, scheme: codex), "microphone key supports ordinary media mapping")
        check(!store.setBinding(.media(SystemMediaShortcut(key: .volumeUp, flags: UInt64.max)), button: "0C", remote: .chromecast, scheme: codex), "invalid media flags cannot persist")
        store.dismissError()
        do {
            let mediaData = try store.exportScheme(codex)
            let archive = try JSONSerialization.jsonObject(with: mediaData) as! [String: Any]
            check(archive["version"] as? Int == 4, "media uses explicit v4 archive; no silent keyboard fallback")
            let preview = try RemoteSchemeStore.previewImport(mediaData)
            check(preview.first?.binding("0C", remote: .chromecast) == .media(media), "media survives import preview")
            var oldVersionObject = try JSONSerialization.jsonObject(with: mediaData) as! [String: Any]
            oldVersionObject["version"] = 1
            let incompatible = try JSONSerialization.data(withJSONObject: oldVersionObject)
            do { _ = try RemoteSchemeStore.previewImport(incompatible); check(false, "media cannot masquerade as legacy archive") }
            catch { check(true, "media cannot masquerade as legacy archive") }
        } catch { check(false, "media archive roundtrip: \(error)") }
        let reloaded = RemoteSchemeStore(defaults: defaults)
        check(reloaded.schemes == store.schemes, "autosave roundtrip")
        do {
            let data = try store.exportScheme(codex)
            let beforePreview = store.schemes, beforePreviewRevision = store.revision
            let preview = try RemoteSchemeStore.previewImport(data)
            check(preview.count == 1 && preview[0].enabled == false, "import preview always shows disabled scheme")
            check(store.schemes == beforePreview && store.revision == beforePreviewRevision, "import preview never mutates persisted library")
            do {
                _ = try RemoteSchemeStore.previewImport(Data("{}".utf8))
                check(false, "malformed import preview rejected")
            } catch { check(true, "malformed import preview rejected") }
            check(store.importData(data), "import own export")
            check(store.schemes.last?.enabled == false && store.schemes.last?.id != codex, "import always disabled with fresh ID")
            check(store.schemes.last?.preset == nil, "import cannot inject built-in identity")
            let globalData = try store.exportScheme(global)
            let beforeGlobalImport = store.schemes
            let globalIDBeforeImport = store.global?.id
            let globalCountBeforeImport = store.schemes.filter(\.isGlobal).count
            let expectedGlobalCopyName = store.availableName(base: store.scheme(global)!.displayName, suffix: L10n.key("副本"))
            check(store.importData(globalData), "global import")
            let importedGlobal = store.schemes.last!
            check(store.schemes.filter(\.isGlobal).count == globalCountBeforeImport + 1 &&
                  importedGlobal.isGlobal && !importedGlobal.enabled && importedGlobal.id != global &&
                  importedGlobal.name == expectedGlobalCopyName &&
                  store.global?.id == globalIDBeforeImport && store.global?.enabled == true,
                  "global import appends a disabled independent copy and preserves the original default")
            check(store.undo() && store.schemes == beforeGlobalImport, "undo global import restores prior default state")
            var forged = store.scheme(codex)!
            forged.bindings["chromecast"]?["03"] = .shortcut(RemoteCustomShortcut(keyCode: 126, flags: 0, label: "rm -rf fake-label"))
            let forgedData = try JSONEncoder().encode(RemoteSchemeArchive(schemes: [forged]))
            check(store.importData(forgedData), "import label accepted as data only")
            check(store.schemes.last?.binding("03", remote: .chromecast) == .shortcut(arrow), "import label regenerated from native keycode")
            let prior = store.schemes
            check(!store.importData(Data(repeating: 0, count: 512 * 1024 + 1)), "oversize import rejected")
            check(!store.importData(Data("{}".utf8)), "malformed import rejected")
            var futureObject = try JSONSerialization.jsonObject(with: forgedData) as! [String: Any]
            futureObject["version"] = 99
            let futureData = try JSONSerialization.data(withJSONObject: futureObject)
            check(!store.importData(futureData), "future schema rejected")
            check(store.schemes == prior, "failed imports do not mutate library")
        } catch { check(false, "archive roundtrip: \(error)") }
        check(RemoteSchemeStore.isValidBundleIdentifier("com.tencent.xinWeChat"), "valid app ID")
        for invalid in ["", "WeChat", "/Applications/WeChat.app", "com.foo;echo", "com.foo\n", "com..foo"] {
            check(!RemoteSchemeStore.isValidBundleIdentifier(invalid), "reject malformed bundle ID \(invalid)")
        }
        for i in 0..<50 { _ = store.create(name: "应用 \(i)", scope: .application(bundleIdentifier: "test.app\(i)", name: "应用 \(i)")) }
        check(store.schemes.count >= 50 && store.error == nil, "50+ schemes persist")
        var rejectWrite = false
        let failing = RemoteSchemeStore(defaults: defaults, persist: { _ in
            if rejectWrite { throw SchemeStoreError.persistence("disk unavailable") }
        })
        let before = failing.schemes
        rejectWrite = true
        check(!failing.clear(failing.global!.id), "persistence error reported")
        check(failing.schemes == before && !failing.canUndo, "failed save does not change memory or undo")
        defaults.set(Data("broken".utf8), forKey: RemoteSchemeStore.storageKey)
        let damaged = RemoteSchemeStore(defaults: defaults)
        check(damaged.error != nil && damaged.schemes.isEmpty, "damaged library does not invent defaults")
        check(defaults.data(forKey: RemoteSchemeStore.storageKey) == Data("broken".utf8), "damaged raw data preserved")
        defaults.set("wrong-type", forKey: RemoteSchemeStore.storageKey)
        let wrongType = RemoteSchemeStore(defaults: defaults)
        check(wrongType.error != nil && wrongType.schemes.isEmpty, "wrong storage type fails closed")
        check(defaults.string(forKey: RemoteSchemeStore.storageKey) == "wrong-type", "wrong storage type preserved")
        defaults.removeObject(forKey: RemoteSchemeStore.storageKey)
        defaults.set("global", forKey: AppStorage.remoteControlModeKey)
        defaults.set("hold", forKey: "inputTriggerMode")
        defaults.set(KeyboardModifier.rightOption.rawValue, forKey: AppStorage.inputTriggerKeyKey)
        defaults.set("custom", forKey: "remoteMapping.chromecast.0E")
        defaults.set(try! JSONEncoder().encode(next), forKey: "remoteCustomMapping.chromecast.0E")
        let globalMigration = RemoteSchemeStore(defaults: defaults, preferenceDomain: suite)
        check(globalMigration.global?.enabled == true && globalMigration.activeApplication(code) == nil,
              "global migration preserves global choice")
        check(globalMigration.resolve(remote: .chromecast, button: "0E", bundleIdentifier: "com.apple.Terminal") == .shortcut(next),
              "migration preserves custom keyboard shortcut")
        check(globalMigration.resolve(remote: .chromecast, button: "0C", bundleIdentifier: "com.apple.Terminal") == .media(SystemMediaShortcut(key: .volumeUp)),
              "migration preserves system volume controls")
        let rightOption = ShortcutRecordingSupport.make(keyCode: KeyboardModifier.rightOption.keyCode, flags: [])
        check(globalMigration.resolve(remote: .chromecast, button: "voice", bundleIdentifier: code) == .shortcut(rightOption),
              "normalization preserves modifier side and drops the retired capture mode")
        let copyID = globalMigration.duplicate(globalMigration.global!.id)!
        check(globalMigration.scheme(copyID)?.bindings == globalMigration.global?.bindings && globalMigration.scheme(copyID)?.enabled == false,
              "duplication copies migrated device bindings into a standby default")
        let original = globalMigration.scheme(copyID)!
        check(!globalMigration.update(copyID) { $0.scope = .application(bundleIdentifier: "com.apple.Terminal", name: "Terminal") }, "generic edit cannot change a default into an application scheme")
        check(globalMigration.scheme(copyID) == original, "rejected scope edit leaves original unchanged")
        FileHandle.standardOutput.write(Data("[SCHEME-TEST] \(count - failures)/\(count) passed; no HID, TCC, audio or installed-app mutation\n".utf8))
        return failures == 0
    }
}
#endif
