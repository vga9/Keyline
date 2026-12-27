import Foundation

public enum HIDHelperAdminOutcome: Equatable {
    case success
    case cancelled
    case failed(code: Int32)

    public var label: String {
        switch self {
        case .success: return "success"
        case .cancelled: return "cancelled"
        case .failed: return "failed"
        }
    }
}

public protocol HIDHelperAdminCommandRunning: AnyObject {
    func run(_ command: HIDHelperAdminCommand, completion: @escaping (HIDHelperAdminOutcome) -> Void)
}

public enum HIDHelperAdminOutcomeClassifier {
    public static func classify(terminationStatus: Int32, standardError: String) -> HIDHelperAdminOutcome {
        if terminationStatus == 0 { return .success }
        let stderr = standardError.lowercased()
        if terminationStatus == 128 || stderr.contains("-128")
            || stderr.contains("user canceled") || stderr.contains("user cancelled")
            || stderr.contains("canceled by the user") || stderr.contains("cancelled by the user")
            || stderr.contains("authorizationcanceled") || stderr.contains("authorization canceled")
            || stderr.contains("authorization cancelled") || stderr.contains("errsecusercanceled") {
            return .cancelled
        }
        return .failed(code: terminationStatus)
    }
}

/// Production runner: invokes `/usr/bin/osascript -e` with the already escaped
/// AppleScript string, which presents the native administrator authorization
/// dialog. No terminal window is opened. Tests inject a fake runner instead.
public final class HIDHelperProcessAdminRunner: HIDHelperAdminCommandRunning {
    private let queue = DispatchQueue(label: "local.keyline.mac.hid-helper-admin", qos: .userInitiated)

    public init() {}

    public func run(_ command: HIDHelperAdminCommand, completion: @escaping (HIDHelperAdminOutcome) -> Void) {
        queue.async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", command.appleScriptSource]
            let output = Pipe()
            let error = Pipe()
            process.standardOutput = output
            process.standardError = error
            do {
                try process.run()
            } catch {
                DispatchQueue.main.async { completion(.failed(code: -1)) }
                return
            }
            process.waitUntilExit()
            let stderrData = error.fileHandleForReading.readDataToEndOfFile()
            let stderr = String(data: stderrData, encoding: .utf8) ?? ""
            let outcome = HIDHelperAdminOutcomeClassifier.classify(
                terminationStatus: process.terminationStatus,
                standardError: stderr
            )
            DispatchQueue.main.async { completion(outcome) }
        }
    }
}
