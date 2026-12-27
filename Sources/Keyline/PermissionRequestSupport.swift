import ApplicationServices
import CoreGraphics
import Foundation
import IOKit.hidsystem

enum PermissionKind: String, Identifiable, CaseIterable {
    case microphone
    case accessibility
    case inputMonitoring
    case bluetooth

    var id: String { rawValue }

    var title: String {
        switch self {
        case .microphone: L10n.text("麦克风权限", "Microphone Permission")
        case .accessibility: L10n.text("辅助功能权限", "Accessibility Permission")
        case .inputMonitoring: L10n.text("输入监控权限", "Input Monitoring Permission")
        case .bluetooth: L10n.text("蓝牙权限", "Bluetooth Permission")
        }
    }

    /// This describes effective API access, not the existence of a TCC list row.
    func availabilityTitle(_ available: Bool) -> String {
        available ? L10n.text("可用", "Available") : L10n.text("需授权", "Permission needed")
    }

    var settingsURL: URL? {
        let anchor: String
        switch self {
        case .microphone: anchor = "Privacy_Microphone"
        case .accessibility: anchor = "Privacy_Accessibility"
        case .inputMonitoring: anchor = "Privacy_ListenEvent"
        case .bluetooth: anchor = "Privacy_Bluetooth"
        }
        return URL(
            string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)"
        )
    }

}

/// Requests only on explicit user action, and never re-requests a valid grant.
/// Result describes current availability, not approval/denial of an async prompt.
enum PermissionRequestSupport {
    enum Outcome: Equatable { case alreadyGranted, requested, unsupported }

    // HID reports and the event tap use different public frontends. Check both
    // and never treat a request's return value as a future consent guarantee.
    struct InputAccess: Equatable {
        let events: Bool
        let hid: Bool
        var granted: Bool { events && hid }
    }
    static var inputAccess: InputAccess {
        InputAccess(events: CGPreflightListenEventAccess(),
                    hid: IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted)
    }
    static var inputMonitoringGranted: Bool { inputAccess.granted }
    static var keyboardAccess: RuntimePermissionState {
        RuntimePermissionState(accessibility: AXIsProcessTrusted(),
                               inputMonitoring: inputMonitoringGranted)
    }
    enum InputRequestBackend: String { case hid, events }

    static func requestInputMonitoring(
        access: InputAccess = inputAccess,
        hid: () -> Bool = { IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) },
        events: () -> Bool = { CGRequestListenEventAccess() },
        didRequest: (InputRequestBackend, Bool) -> Void = { _, _ in }
    ) -> Bool {
        // Ask first through the interface used for report capture (IOHIDManager).
        // Both frontends use ListenEvent; never issue two requests on one click.
        let backend: InputRequestBackend
        let result: Bool
        if !access.hid { backend = .hid; result = hid() }
        else if !access.events { backend = .events; result = events() }
        else { return true }
        didRequest(backend, result)
        return result
    }

    static func request(
        _ kind: PermissionKind,
        inputMonitoring: () -> Bool = { requestInputMonitoring() },
        accessibilityGranted: () -> Bool = { AXIsProcessTrusted() },
        inputMonitoringGranted: () -> Bool = { PermissionRequestSupport.inputMonitoringGranted }
    ) -> Outcome {
        switch kind {
        case .accessibility:
            // The caller opens the Accessibility pane directly. Do not also
            // ask macOS to show a prompt offering the same pane.
            return accessibilityGranted() ? .alreadyGranted : .requested
        case .inputMonitoring:
            if inputMonitoringGranted() { return .alreadyGranted }
            _ = inputMonitoring()
            return inputMonitoringGranted() ? .alreadyGranted : .requested
        default: return .unsupported
        }
    }
}

/// Recording taps require effective keyboard permissions. Missing access must
/// fail closed with an actionable permission message, never a fake armed state.
enum ShortcutRecordingPermission {
    static func missing(from state: RuntimePermissionState) -> MissingKeyboardPermissions? {
        guard !state.isReady else { return nil }
        if !state.accessibility && !state.inputMonitoring { return .both }
        return state.accessibility ? .inputMonitoring : .accessibility
    }

    static func message(for missing: MissingKeyboardPermissions) -> String {
        switch missing {
        case .both:
            return L10n.text("无法启用键盘隔离：请在系统设置中允许 Keyline 使用输入监控和辅助功能。",
                             "Keyboard isolation is unavailable: allow Keyline Input Monitoring and Accessibility in System Settings.")
        case .inputMonitoring:
            return L10n.text("无法启用键盘隔离：请在系统设置中允许 Keyline 使用输入监控。",
                             "Keyboard isolation is unavailable: allow Keyline Input Monitoring in System Settings.")
        case .accessibility:
            return L10n.text("无法启用键盘隔离：请在系统设置中允许 Keyline 使用辅助功能。",
                             "Keyboard isolation is unavailable: allow Keyline Accessibility in System Settings.")
        }
    }
}

/// UI progression only. Nothing in this flow may stand in for live access checks.
enum InputPermissionSetup: Equatable {
    case request, settings, settingsOpened

    init() { self = .request }
    var offersSettings: Bool { self != .request }
    var canReopen: Bool { self == .settingsOpened }
    mutating func requested() { if self == .request { self = .settings } }
    mutating func openedSettings(success: Bool) { if success { self = .settingsOpened } }
    mutating func granted() { self = .request }
}

extension PermissionRequestSupport {
    static func isTranslocated(_ bundle: URL) -> Bool {
        let suffix = Array(bundle.pathComponents.suffix(4))
        return suffix.count == 4 && suffix[0] == "AppTranslocation"
            && UUID(uuidString: suffix[1]) != nil && suffix[2] == "d" && bundle.pathExtension == "app"
    }
}

/// Presentation choice only. The existing request and restart paths retain their guards.
enum PermissionSettingsAction: CaseIterable {
    case request, settings, reopen

    static func resolve(kind: PermissionKind, granted: Bool, setup: InputPermissionSetup,
                        needsStableInstallation: Bool) -> Self {
        if granted { return .settings }
        guard kind == .inputMonitoring else { return .request }
        if setup.canReopen && !needsStableInstallation { return .reopen }
        return setup.offersSettings ? .settings : .request
    }

    var title: String {
        switch self {
        case .request: "去允许"
        case .settings: "系统设置…"
        case .reopen: "重新打开"
        }
    }
}
