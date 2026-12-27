import AppKit
import OSLog

/// Opt-in #56 observer with bounded settling snapshots; no presentation or permission mutation.
@MainActor final class PermissionWindowTrace {
    enum Event: String {
        case begin, permissionReturned, settingsRequested, foreground, spaceChanged, terminating, settled
        case show, active, inactive, hidden, unhidden, policyChanged, authorizationChanged
        case key, resignKey, minimized, restored, occlusion, willClose
        case closeBefore, closeAfter, performCloseBefore, performCloseAfter
        case orderOutBefore, orderOutAfter, orderBefore, orderAfter
    }
    private static let logger = Logger(subsystem: "com.keyline.permissions", category: "WindowSource")
    private let clock: () -> TimeInterval
    private let sink: (String) -> Void
    private let isEnabled: () -> Bool
    private var consentObserver: NSObjectProtocol?
    private var settling: [UUID: DispatchWorkItem] = [:]
    private var until: TimeInterval = 0
    private var remaining = 0
    private var session = 0
    private var sequence = 0
    private var kind: PermissionKind?
    private var nativeRequest: (kind: PermissionKind, id: UUID)?

    init(clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         sink: ((String) -> Void)? = nil,
         isEnabled: @escaping () -> Bool = { KeylineDiagnostics.collectionEnabled }) {
        self.isEnabled = isEnabled
        self.clock = clock
        self.sink = sink ?? { message in Self.logger.notice("\(message, privacy: .public)") }
        consentObserver = NotificationCenter.default.addObserver(forName: KeylineDiagnostics.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    deinit {
        if let consentObserver { NotificationCenter.default.removeObserver(consentObserver) }
        settling.values.forEach { $0.cancel() }
    }

    private func end() {
        nativeRequest = nil
        until = 0; remaining = 0
        settling.values.forEach { $0.cancel() }
        settling.removeAll()
    }

    func begin(kind: PermissionKind? = nil, window: NSWindow?) {
        end()
        guard isEnabled() else { return }
        session += 1; sequence = 0; self.kind = kind
        until = clock() + 120; remaining = 96
        record(.begin, window: window)
    }

    /// Diagnostic correlation only; never controls application/window presentation.
    func pendingNativeRequestID(for kind: PermissionKind) -> UUID? {
        nativeRequest?.kind == kind ? nativeRequest?.id : nil
    }

    /// A correlated native completion may arrive after the user's consent wait
    /// outlasted the original diagnostic session. Start one new bounded session.
    func resumeForNativeCompletion(kind: PermissionKind, id: UUID, window: NSWindow?) {
        guard nativeRequest?.kind == kind, nativeRequest?.id == id else { return }
        nativeRequest = nil // Consume before begin can emit any diagnostic events.
        if !collecting { begin(kind: kind, window: window) }
    }

    /// Returns false after expiry/exhaustion, including before expensive stack collection.
    var collecting: Bool { isEnabled() && remaining > 0 && clock() < until }

    func record(_ event: Event, window: NSWindow?, origin: Bool = false, result: Bool? = nil, permission: PermissionKind? = nil, target: Foreground? = nil) {
        guard collecting, let window else { return }
        remaining -= 1; sequence += 1
        let app = NSApplication.shared
        let current = app.currentEvent
        let source = origin ? Self.source(Thread.callStackSymbols) : "-"
        let eventAge = current.map { Int(max(0, min(600_000, (ProcessInfo.processInfo.systemUptime - $0.timestamp) * 1000))) } ?? -1
        let server = Self.serverState(window)
        let front = Self.foreground(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        sink("[DEBUG-PW56] session=\(session) seq=\(sequence) event=\(event.rawValue) kind=\(permission?.rawValue ?? kind?.rawValue ?? "window") target=\(target?.rawValue ?? "-") result=\(result.map(String.init) ?? "-") pid=\(getpid()) uptime=\(clock()) policy=\(app.activationPolicy().rawValue) active=\(app.isActive) hidden=\(app.isHidden) visible=\(window.isVisible) mini=\(window.isMiniaturized) key=\(window.isKeyWindow) main=\(window.isMainWindow) onScreen=\(window.occlusionState.contains(.visible)) activeSpace=\(window.isOnActiveSpace) level=\(window.level.rawValue) collection=\(window.collectionBehavior.rawValue) hidesOnDeactivate=\(window.hidesOnDeactivate) parent=\(window.parent != nil) sheet=\(window.attachedSheet != nil) modal=\(app.modalWindow != nil) front=\(front.rawValue) eventType=\(current?.type.rawValue ?? 0) eventAgeMs=\(eventAge) eventForWindow=\(current?.window === window) source=\(source) \(server)")
        if [.inactive, .permissionReturned, .authorizationChanged, .settingsRequested, .foreground].contains(event) {
            let observedSession = session
            let id = UUID()
            let work = DispatchWorkItem { [weak self, weak window] in
                guard let self else { return }
                self.settling.removeValue(forKey: id)
                guard self.session == observedSession else { return }
                self.record(.settled, window: window)
            }
            settling[id] = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
        }
    }

    /// Query only this process's exact window; never log other windows or screen contents.
    private static func serverState(_ window: NSWindow) -> String {
        guard window.windowNumber > 0,
              let entries = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(window.windowNumber)) as? [[String: Any]],
              let entry = entries.first(where: {
                  ($0[kCGWindowNumber as String] as? NSNumber)?.intValue == window.windowNumber
                      && ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == getpid()
              }) else { return "serverWindow=unknown" }
        let onScreen = (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue
        let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue
        let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue
        return "serverWindow=listed serverOnScreen=\(onScreen.map(String.init) ?? "unknown") serverAlphaPositive=\(alpha.map { String($0 > 0) } ?? "unknown") serverNormalLayer=\(layer.map { String($0 == 0) } ?? "unknown")"
    }

    func activity(_ activity: PermissionPresentation.Activity, window: NSWindow?) {
        switch activity {
        case .request(let kind, let id):
            begin(kind: kind, window: window)
            if isEnabled(), [.bluetooth, .microphone].contains(kind), let id {
                nativeRequest = (kind, id)
            }
        case .settings(let kind):
            begin(kind: kind, window: window)
            record(.settingsRequested, window: window)
        case .returned(let kind, let allowed, let id):
            if let id { resumeForNativeCompletion(kind: kind, id: id, window: window) }
            record(.permissionReturned, window: window, result: allowed, permission: kind)
        }
    }

    enum Foreground: String {
        case keyline, systemSettings = "system-settings", authorization = "system-authorization", other
    }
    static func foreground(_ identifier: String?) -> Foreground {
        switch identifier {
        case ProductIdentity.bundleIdentifier: .keyline
        case "com.apple.systempreferences": .systemSettings
        case "com.apple.SecurityAgent", "com.apple.UserNotificationCenter": .authorization
        default: .other
        }
    }

    /// Classifications only: never emit raw frames, symbols, paths, addresses or arguments.
    static func source(_ frames: [String]) -> String {
        let selectors = ["performClose", "close]", "_close", "orderWindow", "orderOut", "cancelOperation", "sendAction", "runModal", "beginSheet", "terminate", "hide:"]
        let markers = selectors.filter { name in frames.contains { $0.contains(name) } }
        let images = frames.prefix(16).compactMap { frame -> String? in
            let fields = frame.split(whereSeparator: \.isWhitespace)
            guard fields.count > 1 else { return nil }
            switch fields[1] {
            case "AppKit": return "appkit"
            case "SwiftUI", "SwiftUICore": return "swiftui"
            case "HIToolbox": return "hitoolbox"
            case "Keyline": return "keyline"
            default: return nil
            }
        }
        let classified = (Array(Set(images)).sorted() + markers).joined(separator: "+")
        return classified.isEmpty ? "unclassified" : classified
    }
}

/// Short, opt-in observation around workbench overlays. No timers, hit-test queries,
/// focus changes or view invalidation: observing a stalled click must not repair it.
@MainActor
enum WorkspaceMouseTrace {
    private static var until: TimeInterval = 0
    private static var remaining = 0
    private static var consentRevision: UInt64 = 0
    static func modalChanged(_ visible: Bool) {
        guard KeylineDiagnostics.collectionEnabled, KeylineDiagnostics.current == .detailed else {
            until = 0; remaining = 0; return
        }
        if visible {
            until = ProcessInfo.processInfo.systemUptime + 90; remaining = 48
            consentRevision = KeylineDiagnostics.collectionRevision
        }
        Log.detail("[WORKSPACE-MOUSE] modal=\(visible)")
    }
    static func observe(_ event: NSEvent, window: NSWindow, forward: () -> Void) {
        guard [.leftMouseDown, .leftMouseUp].contains(event.type),
              KeylineDiagnostics.collectionEnabled, KeylineDiagnostics.current == .detailed,
              consentRevision == KeylineDiagnostics.collectionRevision,
              remaining > 0, ProcessInfo.processInfo.systemUptime < until else { forward(); return }
        remaining -= 1
        let start = ProcessInfo.processInfo.systemUptime
        Log.detail("[WORKSPACE-MOUSE] before type=\(event.type.rawValue) active=\(NSApp.isActive) key=\(window.isKeyWindow) ignoresMouse=\(window.ignoresMouseEvents) mode=\(RunLoop.current.currentMode?.rawValue ?? "none")")
        forward()
        Log.detail("[WORKSPACE-MOUSE] after type=\(event.type.rawValue) elapsedMs=\(Int((ProcessInfo.processInfo.systemUptime - start) * 1000))")
    }
}

/// NSWindow operations are observed before/after, then forwarded exactly once.
final class PermissionDiagnosticWindow: NSWindow {
    var recordOperation: ((PermissionWindowTrace.Event) -> Void)?
    override func sendEvent(_ event: NSEvent) {
        WorkspaceMouseTrace.observe(event, window: self) { super.sendEvent(event) }
    }
    override func close() {
        recordOperation?(.closeBefore); super.close(); recordOperation?(.closeAfter)
    }
    override func performClose(_ sender: Any?) {
        recordOperation?(.performCloseBefore); super.performClose(sender); recordOperation?(.performCloseAfter)
    }
    override func orderOut(_ sender: Any?) {
        recordOperation?(.orderOutBefore); super.orderOut(sender); recordOperation?(.orderOutAfter)
    }
    override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        recordOperation?(.orderBefore); super.order(place, relativeTo: otherWin); recordOperation?(.orderAfter)
    }
}
