#if DEBUG
import Foundation

/// Exercises real defaults persistence and scheme loading with a unique disposable domain.
/// Never reads the production historical domain or initializes hardware/NSApplication.
enum IdentityMigrationSelfTest {
    static func run() -> Bool {
        MainActor.assumeIsolated {
            let domain = "local.keyline.tests.identity." + UUID().uuidString
            guard let defaults = UserDefaults(suiteName: domain) else { return false }
            let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer {
                defaults.removePersistentDomain(forName: domain)
                try? FileManager.default.removeItem(at: home)
            }
            do {
                var count = 0
                func require(_ value: Bool, _ label: String) throws {
                    count += 1
                    if !value { throw Failure.assertion(label) }
                }
                let original = RemoteSchemeStore(defaults: defaults, preferenceDomain: domain)
                let custom = original.create(name: "My unchanged scheme", scope: .application(bundleIdentifier: "com.example.Editor", name: "Editor"))
                try require(custom != nil, "fixture custom scheme")
                guard let data = defaults.data(forKey: RemoteSchemeStore.storageKey) else { return false }
                defaults.removePersistentDomain(forName: domain)
                let source: [String: Any] = [RemoteSchemeStore.storageKey: data,
                    LegacyIdentityMigration.languageKey: "en", "keyline.audioEnabled": true]
                try LegacyIdentityMigration.migrate(legacy: source, current: nil, home: home) {
                    defaults.setPersistentDomain($0, forName: domain)
                }
                let reopenedDefaults = UserDefaults(suiteName: domain)!
                let restored = RemoteSchemeStore(defaults: reopenedDefaults, preferenceDomain: domain)
                try require(restored.scheme(custom)?.name == "My unchanged scheme", "real store sees migrated scheme before creating defaults")
                try require(restored.error == nil, "valid archive stays valid")
                try require(reopenedDefaults.data(forKey: RemoteSchemeStore.storageKey) == data, "no default rewrite")
                try require(reopenedDefaults.string(forKey: AppLanguage.defaultsKey) == "en", "new language key persisted")
                try require(reopenedDefaults.object(forKey: LegacyIdentityMigration.languageKey) == nil, "old language key removed from new domain")
                try require(reopenedDefaults.bool(forKey: AppStorage.keylineAudioEnabledKey), "explicit audio intent retained")
                for authorized in [false, true] {
                    let policy = AudioModulePolicy.resolve(preference: reopenedDefaults.bool(forKey: AppStorage.keylineAudioEnabledKey),
                        hasEndpoint: true, lostEndpoint: false, wasEnabled: false, microphoneAuthorized: authorized)
                    try require(policy.enabled == authorized && !policy.revokePreference, "current permission gates intent without requesting or revoking consent")
                }
                try LegacyIdentityMigration.migrate(legacy: [:], current: reopenedDefaults.persistentDomain(forName: domain), home: home) { _ in
                    throw Failure.assertion("completed migration recommitted")
                }
                let bad = Data("not an archive".utf8)
                defaults.removePersistentDomain(forName: domain)
                try LegacyIdentityMigration.migrate(legacy: [RemoteSchemeStore.storageKey: bad], current: nil, home: home) {
                    defaults.setPersistentDomain($0, forName: domain)
                }
                let protected = RemoteSchemeStore(defaults: defaults, preferenceDomain: domain)
                try require(protected.error != nil, "bad old archive enters actual read-only store path")
                try require(defaults.data(forKey: RemoteSchemeStore.storageKey) == bad, "bad original remains unchanged")
                Swift.print("[IDENTITY-MIGRATION] \(count)/\(count) real defaults/store checks; unique domain only, no hardware or TCC")
                return true
            } catch {
                Swift.print("[IDENTITY-MIGRATION] FAIL \(error)")
                return false
            }
        }
    }
    private enum Failure: Error { case assertion(String) }
}
#endif
