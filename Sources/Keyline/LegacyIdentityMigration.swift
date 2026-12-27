import Foundation
import Darwin

/// Historical migration inputs and the cross-version lock bridge only.
/// Keep aliases here so brand checks can reject new legacy writes elsewhere.
enum LegacyIdentityMigration {
    static let bundleIdentifier = "local.codex.vremoter.wechat"
    static let languageKey = "vRemoter.appLanguage"
    static let loginAgentLabel = bundleIdentifier + ".login"
    static let completionKey = "keyline.identityMigrationVersion"
    static let currentLanguageKey = "keyline.appLanguage"

    static func supportDirectory(home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/vRemoter-WeChat", isDirectory: true)
    }
    static func peerFile(home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/vRemote/chromecast-remote-uuid.txt")
    }
    static func lockURL(home: URL) -> URL {
        supportDirectory(home: home).appendingPathComponent("instance.lock")
    }

    /// Nil means already completed. Persistent domains only: registered defaults are not evidence.
    static func preferences(legacy: [String: Any]?, current: [String: Any]?) -> [String: Any]? {
        if current?[completionKey] as? Int == 1 { return nil }
        var values = legacy ?? [:]
        let oldLanguage = values.removeValue(forKey: languageKey)
        if values[currentLanguageKey] == nil, let language = oldLanguage as? String,
           ["system", "zh-Hans", "zh-Hant", "en"].contains(language) {
            values[currentLanguageKey] = language
        }
        values.removeValue(forKey: completionKey)
        values.merge(current ?? [:]) { _, new in new }
        values.removeValue(forKey: languageKey)
        values[completionKey] = 1
        return values
    }

    /// Called with instance locks held, before creating the scheme store.
    /// Never deletes historical data or treats a cache as system pairing evidence.
    static func prepare(defaults: UserDefaults = .standard,
                        domain: String = ProductIdentity.bundleIdentifier,
                        home: URL = FileManager.default.homeDirectoryForCurrentUser) throws {
        try migrate(legacy: defaults.persistentDomain(forName: bundleIdentifier),
                    current: defaults.persistentDomain(forName: domain), home: home) {
            defaults.setPersistentDomain($0, forName: domain)
        }
    }

    static func migrate(legacy: [String: Any]?, current: [String: Any]?, home: URL,
                        commit: ([String: Any]) throws -> Void) throws {
        guard let values = preferences(legacy: legacy, current: current) else { return }
        try copyPeerIfMissing(from: peerFile(home: home),
                              to: home.appendingPathComponent("Library/Application Support/Keyline/Devices/g9-peer-uuid.txt"))
        try commit(values)
    }

    static func copyPeerIfMissing(from source: URL, to destination: URL, files: FileManager = .default) throws {
        // Even an invalid destination is user state, not permission to overwrite it.
        var metadata = stat()
        if lstat(destination.path, &metadata) == 0 { return }
        guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let descriptor = Darwin.open(source.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ENOENT || errno == ELOOP { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        guard fstat(descriptor, &metadata) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard metadata.st_mode & S_IFMT == S_IFREG else { return }
        guard let bytes = try handle.read(upToCount: 129), bytes.count <= 128,
              let text = String(data: bytes, encoding: .utf8),
              let peer = UUID(uuidString: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(peer.uuidString.utf8).write(to: destination, options: .withoutOverwriting)
    }
}
