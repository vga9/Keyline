import OSLog

/// Lazy FirstRun metadata only. The permission action itself must stay outside this helper.
enum PermissionSetupTrace {
    private static let logger = Logger(subsystem: "com.keyline.permissions", category: "FirstRun")
    static func record(_ message: () -> String,
                       sink: (String) -> Void = { logger.notice("\($0, privacy: .public)") }) {
        guard KeylineDiagnostics.collectionEnabled else { return }
        sink(message())
    }
}
