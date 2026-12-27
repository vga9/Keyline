import Foundation
import ServiceManagement
import Darwin

/// Main-app registration is authoritative. Retire a legacy agent only after
/// an accepted replacement, without overriding a system denial on launch.
struct LoginRegistration {
    typealias Status = SMAppService.Status
    let status: () -> Status
    let legacyStatus: () -> Status
    let register: () throws -> Void
    let unregister: () throws -> Void
    let removeLegacy: () throws -> Void

    var isRequested: Bool {
        let current = status()
        return current == .enabled || current == .requiresApproval || legacyStatus() == .enabled
    }

    func migrateIfAllowed() throws {
        if status() == .enabled { try removeLegacy(); return }
        guard status() == .notRegistered, legacyStatus() == .enabled else { return }
        try setEnabled(true)
    }

    func setEnabled(_ wanted: Bool) throws {
        if !wanted {
            try removeLegacy()
            if status() == .enabled || status() == .requiresApproval { try unregister() }
            return
        }
        if status() != .enabled && status() != .requiresApproval { try register() }
        switch status() {
        case .enabled: try removeLegacy()
        case .requiresApproval:
            // An active old entry remains a fallback until the replacement is approved.
            if legacyStatus() != .enabled { try removeLegacy() }
        default: throw Failure.registrationNotAccepted
        }
    }

    enum Failure: LocalizedError {
        case registrationNotAccepted, legacyDeclarationChanged, legacyStillLoaded
        var errorDescription: String? {
            switch self {
            case .registrationNotAccepted: return L10n.key("系统未接受 Keyline 登录项")
            case .legacyDeclarationChanged: return L10n.key("旧登录项已被修改，未自动移除。")
            case .legacyStillLoaded: return L10n.key("旧登录项仍在运行，未自动移除。")
            }
        }
    }
}

enum LaunchAtLogin {
    private static let label = LegacyIdentityMigration.loginAgentLabel
    private static let legacyURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        .appendingPathComponent(label).appendingPathExtension("plist")

    private static var registration: LoginRegistration {
        let service = SMAppService.mainApp
        return LoginRegistration(status: { service.status }, legacyStatus: {
            FileManager.default.fileExists(atPath: legacyURL.path) ? SMAppService.statusForLegacyPlist(at: legacyURL) : .notFound
        }, register: service.register, unregister: service.unregister, removeLegacy: retireLegacy)
    }

    static var isRequested: Bool { registration.isRequested }
    static var requiresApproval: Bool { SMAppService.mainApp.status == .requiresApproval }
    static func setEnabled(_ enabled: Bool) throws { try registration.setEnabled(enabled) }
    static func migrateIfAllowed() throws { try registration.migrateIfAllowed() }
    static func retireApprovedLegacy() throws {
        if SMAppService.mainApp.status == .enabled { try retireLegacy() }
    }
    static func openSystemSettings() { SMAppService.openSystemSettingsLoginItems() }

    static func ownsLegacyDeclaration(_ data: Data, label: String, application: URL) -> Bool {
        guard let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else { return false }
        return plist["Label"] as? String == label
            && plist["ProgramArguments"] as? [String] == ["/usr/bin/open", application.path]
            && plist["RunAtLoad"] as? Bool == true
    }

    private static func retireLegacy() throws {
        guard FileManager.default.fileExists(atPath: legacyURL.path) else { return }
        let metadata = try legacyURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard metadata.isRegularFile == true, metadata.isSymbolicLink != true,
              ownsLegacyDeclaration(try Data(contentsOf: legacyURL), label: label, application: Bundle.main.bundleURL) else {
            throw LoginRegistration.Failure.legacyDeclarationChanged
        }
        let domain = "gui/\(getuid())"
        if try launchctl(["bootout", domain, legacyURL.path]) != 0,
           try launchctl(["print", "\(domain)/\(label)"]) == 0 {
            throw LoginRegistration.Failure.legacyStillLoaded
        }
        try FileManager.default.removeItem(at: legacyURL)
    }

    private static func launchctl(_ arguments: [String]) throws -> Int32 {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        child.arguments = arguments
        (child.standardOutput, child.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice)
        try child.run()
        child.waitUntilExit()
        return child.terminationStatus
    }
}
