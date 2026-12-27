import Foundation

struct RuntimePermissionState: Equatable {
    let accessibility: Bool
    let inputMonitoring: Bool
    var isReady: Bool { accessibility && inputMonitoring }
    func needsSetup(bluetooth: Bool) -> Bool { !isReady || !bluetooth }
}

enum HIDCaptureState: Equatable {
    case waiting, openFailed(HIDOpenFailure), captured
}

enum MissingKeyboardPermissions: Equatable { case accessibility, inputMonitoring, both }

enum KeyboardCaptureStatus: Equatable {
    case permissionsMissing(MissingKeyboardPermissions)
    case waitingForHID, hidOpenFailed(HIDOpenFailure), ready

    init(permissions: RuntimePermissionState, capture: HIDCaptureState) {
        guard permissions.isReady else {
            if !permissions.accessibility && !permissions.inputMonitoring { self = .permissionsMissing(.both) }
            else { self = .permissionsMissing(permissions.accessibility ? .inputMonitoring : .accessibility) }
            return
        }
        switch capture {
        case .waiting: self = .waitingForHID
        case .openFailed(let failure): self = .hidOpenFailed(failure)
        case .captured: self = .ready
        }
    }
}

/// Pure transition/retry policy, never requests OS permission or starts capture.
struct PermissionRuntimePolicy {
    enum Action: Equatable { case none, start, stop }
    private var previous: RuntimePermissionState?
    private var lastAttempt: TimeInterval?
    let retryInterval: TimeInterval = 5

    mutating func reconcile(_ current: RuntimePermissionState, resourcesReady: Bool, now: TimeInterval) -> Action {
        defer { previous = current }
        guard current.isReady else {
            lastAttempt = nil
            return previous?.isReady != false || resourcesReady ? .stop : .none
        }
        if previous?.isReady != true || (!resourcesReady && now - (lastAttempt ?? -.infinity) >= retryInterval) {
            lastAttempt = now
            return .start
        }
        return .none
    }

    /// Live resource reconciliation separates usable capture from an in-flight
    /// administrator install/update dialog. Pending admin work is not a usable
    /// resource and a permission tick must never cancel it midway; teardown
    /// resumes on a later tick once the dialog settles.
    mutating func reconcile(_ current: RuntimePermissionState,
                            providerRunning: Bool,
                            helperAdminActionInProgress: Bool,
                            now: TimeInterval) -> Action {
        let resourcesReady = providerRunning && !helperAdminActionInProgress
        let action = reconcile(current, resourcesReady: resourcesReady, now: now)
        if action == .stop, helperAdminActionInProgress { return .none }
        return action
    }
}
