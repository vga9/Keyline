import Foundation

/// A recovery plan is deliberately limited to this app and these two services.
/// Constructing a plan never executes it; the UI must obtain confirmation first.
enum PermissionRecoverySupport {
    static let bundleIdentifier = ProductIdentity.bundleIdentifier

    static func arguments(for kind: PermissionKind, bundleID: String?) -> [String]? {
        guard bundleID == bundleIdentifier else { return nil }
        switch kind {
        case .accessibility: return ["reset", "Accessibility", bundleIdentifier]
        case .inputMonitoring: return ["reset", "ListenEvent", bundleIdentifier]
        default: return nil
        }
    }

    static func resetConfirmed(_ kind: PermissionKind, completion: @escaping (Bool) -> Void) {
        guard let args = arguments(for: kind, bundleID: Bundle.main.bundleIdentifier) else {
            completion(false)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            process.arguments = args
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            let succeeded: Bool
            do {
                try process.run()
                process.waitUntilExit()
                succeeded = process.terminationReason == .exit && process.terminationStatus == 0
            } catch { succeeded = false }
            DispatchQueue.main.async { completion(succeeded) }
        }
    }
}
