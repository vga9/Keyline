import Foundation

/// Presentation intent only; never requests permissions or changes the app's activation policy.
enum PermissionPresentation {
    enum Activity {
        case request(PermissionKind, id: UUID? = nil)
        case returned(PermissionKind, Bool, id: UUID? = nil)
        case settings(PermissionKind)
    }
    static let changed = Notification.Name("Keyline.permissionWindowActivity")
    @MainActor static func announce(_ activity: Activity) {
        NotificationCenter.default.post(name: changed, object: activity)
    }
}
