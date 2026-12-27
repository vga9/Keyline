import Foundation

enum AppStorage {
    static let remoteControlModeKey = "remoteControlMode"

    static let loggingEnabledKey = "loggingEnabled"
    static let remoteInputEnabledKey = "remoteInputEnabled"
    static let inputTriggerKeyKey = "inputTriggerKey"
    static let keylineAudioEnabledKey = "keyline.audioEnabled"

    static var audioPreference: Bool? { UserDefaults.standard.object(forKey: keylineAudioEnabledKey) as? Bool }

    static var keylineAudioEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: keylineAudioEnabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: keylineAudioEnabledKey) }
    }
    static let audioRemoteKey = "keyline.audioRemote"
    static var audioRemote: SupportedRemoteID {
        get { UserDefaults.standard.string(forKey: audioRemoteKey).flatMap(SupportedRemoteID.init(rawValue:)) ?? .chromecast }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: audioRemoteKey) }
    }
    static var remoteGain: Double {
        get {
            let value = UserDefaults.standard.object(forKey: "keyline.remoteGain") as? Double ?? 0.8
            return value.isFinite ? min(1, max(0, value)) : 0.8
        }
        set { UserDefaults.standard.set(min(1, max(0, newValue)), forKey: "keyline.remoteGain") }
    }

    // New logs use the product name. Earlier logs remain in place.
    static let logsDirectory: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Keyline", isDirectory: true)
    }()

    static let logFile = logsDirectory.appendingPathComponent("Keyline.log")

    // Active runtime storage uses Keyline; historical inputs are migrated before startup.
    static let applicationSupportDirectory: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Keyline", isDirectory: true)
    }()

    static func prepare() {
        preparePreferences(UserDefaults.standard)
        ensureDirectory(logsDirectory)
        ensureDirectory(applicationSupportDirectory)
    }

    /// The explicit consent key, never the old input flag, governs audio at launch.
    static func preparePreferences(_ defaults: UserDefaults) {
        defaults.register(defaults: [loggingEnabledKey: false, remoteInputEnabledKey: false])
        defaults.set(defaults.bool(forKey: keylineAudioEnabledKey), forKey: remoteInputEnabledKey)
    }

    static var loggingEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: loggingEnabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: loggingEnabledKey) }
    }

    static var remoteInputEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: remoteInputEnabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: remoteInputEnabledKey) }
    }

    static func ensureDirectory(_ url: URL) {
        try? FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true
        )
    }
}
