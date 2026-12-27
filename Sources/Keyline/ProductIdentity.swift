import Foundation

/// Display branding and the stable installed application identifier.
enum ProductIdentity {
    static let name = "Keyline"
    static var versionAndBuild: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return "\(version) · \(build)"
    }

    // Current identity. Historical inputs live only in LegacyIdentityMigration.
    static let bundleIdentifier = "local.keyline.mac"
}

extension Notification.Name {
    static let keylineOpenAbout = Notification.Name("local.keyline.openAbout")
    static let keylineOpenSettings = Notification.Name("local.keyline.openSettings")
}
