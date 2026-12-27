import Foundation

/// UI feedback only. Mapping and output ownership belong to RemoteSchemeRuntime.
final class RemoteActionReporter {
    static let shared = RemoteActionReporter()
    var onActionResult: ((String) -> Void)?

    func report(_ message: String) {
        print("[REMOTE-ACTION] \(message)")
        onActionResult?(message)
    }
}
