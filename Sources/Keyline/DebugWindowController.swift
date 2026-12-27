import KeylineInput
import KeylineHIDHelperInstall
import AppKit
import ApplicationServices
import CoreBluetooth
import CoreGraphics
import CoreAudio
import OSLog
import SwiftUI

enum LogoAsset {
    static let image: NSImage = {
        let candidates: [URL?] = [
            Bundle.main.url(forResource: "KeylineLogo", withExtension: "png"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("Design/Keyline/Keyline.svg")
        ]
        for candidate in candidates.compactMap({ $0 }) {
            if let image = NSImage(contentsOf: candidate) { return image }
        }
        return NSImage(size: NSSize(width: 64, height: 64))
    }()
}

struct HelperAdminFailureNotice: Equatable, Identifiable {
    let id: UInt64
    let feedback: HIDHelperAdminFeedback

    var messageKey: String { feedback.messageKey }
}

@MainActor
final class ConsoleViewModel: ObservableObject {
    @Published var status = "启动中"
    @Published var audioStatus = "未接入"
    @Published var audioIssue: String?
    @Published var audioClients = 0
    @Published var remoteStreaming = false
    @Published var remoteInputEnabled = false
    @Published var remoteLevelDB = -120.0
    @Published var accessibilityGranted = false
    @Published var inputMonitoringGranted = false
    @Published private(set) var inputPermissionSetup = InputPermissionSetup()
    let needsStableInstallation = PermissionRequestSupport.isTranslocated(Bundle.main.bundleURL)
    var onReopenForInputPermission: (() -> Void)?
    var onInstallHIDHelper: ((HIDHelperInstallAction) -> Void)?
    var onRepairHIDHelper: (() -> Void)?
    var onHelperInstallationStatus: (() -> HIDHelperInstallationStatus)?
    @Published var bluetoothGranted = false
    @Published var chromecastCapture: HIDCaptureState = .waiting
    @Published var helperInstallationStatus: HIDHelperInstallationStatus?
    @Published var battery: RemoteBatteryLevel?
    @Published var chromecastConnected = false
    // BLE link signal only; not proof of CONTROL subscription or audio readiness.
    @Published var chromecastBLEConnected = false
    @Published var bluetoothRadioState: BluetoothRadioState = .unknown
    @Published var hasSeenRemote = false
    @Published var helperAdminActionInProgress = false
    @Published private(set) var helperAdminFailure: HelperAdminFailureNotice?
    @Published var settingsOpenFailed = false
    @Published var permissionRepairInProgress = false
    private var helperAdminFailureQueue: [HelperAdminFailureNotice] = []
    private var nextHelperAdminFailureID: UInt64 = 0

    private var inputTraceRevision: UInt64?
    private var inputTraceUntil: TimeInterval = 0
    private var lastTracedInput: PermissionRequestSupport.InputAccess?
    private let bluetoothConnection = BluetoothConnectionAuthorization()
    var onStartBluetoothConnection: (() -> Void)?
    var onBluetoothAuthorizationObserved: ((CBManagerAuthorization) -> Void)?
    var onStopMicrophone: (() -> Void)?
    var onRemoteInputEnabledChanged: ((AudioDeviceID?) -> Void)?

    private var keyboardPermissions: RuntimePermissionState {
        RuntimePermissionState(accessibility: accessibilityGranted, inputMonitoring: inputMonitoringGranted)
    }

    var needsPermissionSetup: Bool { keyboardPermissions.needsSetup(bluetooth: bluetoothGranted) }

    func keyboardCaptureStatus(for remote: SupportedRemoteID) -> KeyboardCaptureStatus {
        KeyboardCaptureStatus(
            permissions: keyboardPermissions,
            capture: chromecastCapture
        )
    }

    func setRemoteInputEndpoint(_ verifiedEndpoint: AudioDeviceID?) {
        onRemoteInputEnabledChanged?(verifiedEndpoint)
    }

    var helperFooterIssue: HelperFooterIssue? {
        HelperFooterIssue.resolve(capture: chromecastCapture, installation: helperInstallationStatus)
    }

    func remoteConnectionPresentation(for remote: SupportedRemoteID) -> RemoteConnectionPresentation {
        RemoteConnectionPresentation.resolve(
            capture: keyboardCaptureStatus(for: remote),
            helper: helperFooterIssue,
            bluetoothGranted: bluetoothGranted,
            connected: chromecastConnected,
            bluetoothRadio: bluetoothRadioState,
            hasSeenRemote: hasSeenRemote
        )
    }

    func reportHelperAdminFailure(_ feedback: HIDHelperAdminFeedback) {
        nextHelperAdminFailureID &+= 1
        let notice = HelperAdminFailureNotice(id: nextHelperAdminFailureID, feedback: feedback)
        if helperAdminFailure == nil {
            helperAdminFailure = notice
        } else {
            helperAdminFailureQueue.append(notice)
        }
    }

    /// Consume one pending failure exactly once. Every event gets a new ID so
    /// the same operation/code still triggers a later identical failure.
    func takeHelperAdminFailure() -> HelperAdminFailureNotice? {
        guard let notice = helperAdminFailure else { return nil }
        helperAdminFailure = helperAdminFailureQueue.isEmpty ? nil : helperAdminFailureQueue.removeFirst()
        return notice
    }

    func refreshPermissions() {
        let demoMode = ProcessInfo.processInfo.environment["KEYLINE_PERMISSION_DEMO"] == "1"
            || CommandLine.arguments.contains("--permission-demo")
        if demoMode {
            accessibilityGranted = false
            inputMonitoringGranted = false
            bluetoothGranted = false
            return
        }
        let accessibility = AXIsProcessTrusted()
        if accessibilityGranted != accessibility { accessibilityGranted = accessibility }
        let input = PermissionRequestSupport.inputAccess
        traceInputAccess(input, reason: "access-changed")
        let inputGranted = input.granted
        if inputMonitoringGranted != inputGranted { inputMonitoringGranted = inputGranted }
        if inputGranted && inputPermissionSetup.offersSettings { inputPermissionSetup.granted() }
        let authorization = CBManager.authorization
        onBluetoothAuthorizationObserved?(authorization)
        let granted = authorization == .allowedAlways
        if bluetoothGranted != granted { bluetoothGranted = granted }
        if let onStartBluetoothConnection, bluetoothConnection.resolve(authorization) == .start {
            onStartBluetoothConnection()
        }
    }

    func activatePermissionButton(kind: PermissionKind, opensSettings: Bool) {
        PermissionSetupTrace.record {
            let event = NSApp.currentEvent
            return "permission action=button kind=\(kind.rawValue) opensSettings=\(opensSettings) event=\(event?.eventNumber ?? -1) type=\(event?.type.rawValue ?? 0) uptime=\(ProcessInfo.processInfo.systemUptime) pid=\(getpid())"
        }
        if opensSettings { openSettings(for: kind) } else { requestPermission(for: kind) }
    }

    private func requestPermission(for kind: PermissionKind) {
        if kind == .bluetooth {
            guard let onStartBluetoothConnection else { return }
            let authorization = CBManager.authorization
            switch bluetoothConnection.resolve(authorization, userInitiated: true) {
            case .start:
                if authorization == .notDetermined { PermissionPresentation.announce(.request(.bluetooth, id: UUID())) }
                onStartBluetoothConnection()
            case .openSettings: openSettings(for: .bluetooth)
            case .none: break
            }
            return
        }
        PermissionPresentation.announce(.request(kind))
        if kind == .inputMonitoring { beginInputTrace("request") }
        let outcome = PermissionRequestSupport.request(kind, inputMonitoring: {
            PermissionRequestSupport.requestInputMonitoring(didRequest: { backend, result in
                PermissionSetupTrace.record { "input api=\(backend.rawValue) returned=\(result) pid=\(getpid())" }
            })
        })
        if outcome == .alreadyGranted {
            refreshPermissions()
            return
        }
        // Do not open Settings over the native prompt. If access is still
        // unavailable, the same row action offers Settings on the next click.
        if kind == .inputMonitoring { inputPermissionSetup.requested() }
        else { openSettings(for: kind) }
        refreshPermissions()
    }

    func repairLegacyPermission(_ kind: PermissionKind) {
        guard !permissionRepairInProgress else { return }
        refreshPermissions()
        guard !(kind == .accessibility && accessibilityGranted),
              !(kind == .inputMonitoring && inputMonitoringGranted) else { return }
        guard PermissionRecoverySupport.arguments(for: kind, bundleID: Bundle.main.bundleIdentifier) != nil else { return }
        let alert = NSAlert()
        alert.messageText = L10n.text("修复旧版的\(kind.title)记录？", "Repair the old \(kind.title) record?")
        alert.informativeText = L10n.text(
            "仅清除本应用这一项旧授权，不影响其他应用。随后将打开系统设置，需要你重新添加并允许当前应用；不会自动授予权限。",
            "Only this app's selected permission will be reset. Other apps are unaffected. System Settings will open; you must add and allow the current app yourself. No permission is granted automatically.")
        alert.addButton(withTitle: L10n.text("清除该项旧授权", "Reset this permission"))
        alert.addButton(withTitle: L10n.text("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        permissionRepairInProgress = true
        onStopMicrophone?()
        PermissionRecoverySupport.resetConfirmed(kind) { [weak self] succeeded in
            guard let self else { return }
            self.permissionRepairInProgress = false
            if succeeded {
                _ = PermissionRequestSupport.request(kind)
                // Leave only the relevant privacy pane in front. The user
                // can add the installed app there if it is not listed.
                self.openSettings(for: kind)
                self.refreshPermissions()
            } else {
                let error = NSAlert()
                error.messageText = L10n.text("未能清除旧授权", "Could not reset permission")
                error.informativeText = L10n.text("系统未接受此次修复，未执行其他权限重置。", "The system did not accept the repair. No other permissions were reset.")
                error.runModal()
            }
        }
    }

    private func beginInputTrace(_ reason: String) {
        guard KeylineDiagnostics.collectionEnabled else { inputTraceUntil = 0; inputTraceRevision = nil; return }
        inputTraceRevision = KeylineDiagnostics.collectionRevision
        inputTraceUntil = ProcessInfo.processInfo.systemUptime + 120
        lastTracedInput = nil
        traceInputAccess(PermissionRequestSupport.inputAccess, reason: reason)
    }

    private func traceInputAccess(_ input: PermissionRequestSupport.InputAccess, reason: String) {
        guard KeylineDiagnostics.collectionEnabled,
              inputTraceRevision == KeylineDiagnostics.collectionRevision,
              ProcessInfo.processInfo.systemUptime < inputTraceUntil, input != lastTracedInput else { return }
        lastTracedInput = input
        PermissionSetupTrace.record { "input \(reason) pid=\(getpid()) events=\(input.events) hid=\(input.hid)" }
    }

    func openSettings(for kind: PermissionKind) {
        if kind == .inputMonitoring { beginInputTrace("settings") }
        guard let url = kind.settingsURL else { return }
        PermissionPresentation.announce(.settings(kind))
        let opened = NSWorkspace.shared.open(url)
        PermissionSetupTrace.record { "permission action=open-settings kind=\(kind.rawValue) opened=\(opened) pid=\(getpid())" }
        settingsOpenFailed = !opened
        if kind == .inputMonitoring && !inputMonitoringGranted && !inputPermissionSetup.canReopen {
            inputPermissionSetup.openedSettings(success: opened)
        }
    }

    func reopenForInputPermission() {
        refreshPermissions()
        guard inputPermissionSetup.canReopen, !inputMonitoringGranted, !needsStableInstallation else { return }
        onReopenForInputPermission?()
    }

    func performHelperAction(_ action: HIDHelperFailureAction) {
        switch action {
        case .installHelper: onInstallHIDHelper?(.install)
        case .updateHelper: onInstallHIDHelper?(.update)
        case .repairHelper: onRepairHIDHelper?()
        case .openInputMonitoring: openSettings(for: .inputMonitoring)
        }
    }

    func performHelperAdminAction(_ action: HIDHelperInstallAction) {
        onInstallHIDHelper?(action)
    }

    /// Settings repair action: always force the administrator-authorized
    /// reinstall path even when files look current but the LaunchDaemon is not
    /// loaded/crashed. Preserves the existing repairHelper semantics.
    func reinstallHelper() {
        onRepairHIDHelper?()
    }

    func refreshHelperInstallationStatus() {
        guard let status = onHelperInstallationStatus?() else { return }
        if helperInstallationStatus != status { helperInstallationStatus = status }
    }

    /// Applies the settled bridge capture/installation state without waiting
    /// for a page transition or the next capture callback.
    func applyHelperState(capture: HIDCaptureState, installation: HIDHelperInstallationStatus? = nil) {
        if chromecastCapture != capture { chromecastCapture = capture }
        if let installation, helperInstallationStatus != installation {
            helperInstallationStatus = installation
        }
    }

    func observeRemoteLevel(_ db: Double) {
        remoteLevelDB = db
    }
}

final class DebugWindowController: NSWindowController, NSWindowDelegate {
    private static let windowSize = NSSize(width: 1200, height: 860)

    var onStopMicrophone: (() -> Void)?
    var onRemoteInputEnabledChanged: ((AudioDeviceID?) -> Void)?
    var onInstallHIDHelper: ((HIDHelperInstallAction) -> Void)?
    var onRepairHIDHelper: (() -> Void)?
    var onReadHelperInstallationStatus: (() -> HIDHelperInstallationStatus)? {
        didSet { model.onHelperInstallationStatus = onReadHelperInstallationStatus }
    }

    private let model = ConsoleViewModel()
    private var permissionTimer: Timer?
    private let permissionWindowTrace = PermissionWindowTrace()
    private let presentationDefaults: UserDefaults
    private var mainWindowIsClosed = false
    private var lastTracedAuthorization: CBManagerAuthorization?
    init(store: RemoteSchemeStore, presentationDefaults: UserDefaults = .standard) {
        self.presentationDefaults = presentationDefaults
        let windowSize = Self.windowSize
        let window = PermissionDiagnosticWindow(
            contentRect: NSRect(origin: .zero, size: windowSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = ProductIdentity.name
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.center()
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.primary]
        window.backgroundColor = NSColor(
            red: 0.055,
            green: 0.059,
            blue: 0.067,
            alpha: 1
        )
        window.appearance = nil
        window.minSize = windowSize
        window.minSize = NSSize(width: 1060, height: 820)
        super.init(window: window)
        window.delegate = self

        window.recordOperation = { [weak self, weak window] event in
            self?.permissionWindowTrace.record(event, window: window, origin: true)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(permissionWindowActivity(_:)),
                                              name: PermissionPresentation.changed, object: nil)
        model.onBluetoothAuthorizationObserved = { [weak self] in self?.observeBluetoothAuthorization($0) }
        model.onStopMicrophone = { [weak self] in self?.onStopMicrophone?() }
        model.onRemoteInputEnabledChanged = { [weak self] enabled in
            self?.onRemoteInputEnabledChanged?(enabled)
        }
        model.onInstallHIDHelper = { [weak self] action in self?.onInstallHIDHelper?(action) }
        model.onRepairHIDHelper = { [weak self] in self?.onRepairHIDHelper?() }

        window.backgroundColor = .windowBackgroundColor
        window.contentView = NSHostingView(rootView: RemoteWorkspaceView(store: store, console: model))

    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applicationBecameActive() {
        observeWindowActivity(.active)
        model.refreshPermissions()
        model.refreshHelperInstallationStatus()
    }

    @objc private func permissionWindowActivity(_ notification: Notification) {
        guard let activity = notification.object as? PermissionPresentation.Activity else { return }
        permissionWindowTrace.activity(activity, window: window)
    }

    private func observeBluetoothAuthorization(_ value: CBManagerAuthorization) {
        guard value != lastTracedAuthorization else { return }
        let previous = lastTracedAuthorization
        lastTracedAuthorization = value
        let requestID = previous == .notDetermined && value != .notDetermined
            ? permissionWindowTrace.pendingNativeRequestID(for: .bluetooth) : nil
        if let id = requestID {
            permissionWindowTrace.resumeForNativeCompletion(kind: .bluetooth, id: id, window: window)
        }
        permissionWindowTrace.record(.authorizationChanged, window: window, result: value == .allowedAlways, permission: .bluetooth)
    }

    func observeWindowActivity(_ event: PermissionWindowTrace.Event) {
        permissionWindowTrace.record(event, window: window, origin: [.hidden, .willClose, .terminating].contains(event))
    }

    func foregroundApplicationChanged(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        permissionWindowTrace.record(.foreground, window: window,
                                     target: PermissionWindowTrace.foreground(app?.bundleIdentifier))
    }

    func windowDidResignKey(_ notification: Notification) { observeWindowActivity(.resignKey) }
    func windowDidBecomeKey(_ notification: Notification) { observeWindowActivity(.key) }
    func windowDidMiniaturize(_ notification: Notification) { observeWindowActivity(.minimized) }
    func windowDidDeminiaturize(_ notification: Notification) { observeWindowActivity(.restored) }
    func windowDidChangeOcclusionState(_ notification: Notification) { observeWindowActivity(.occlusion) }

    func onReopenForInputPermission(_ action: @escaping () -> Void) {
        model.onReopenForInputPermission = action
    }

    func onStartBluetoothConnection(_ action: @escaping () -> Void) {
        model.onStartBluetoothConnection = action
    }

    /// The open workbench is an ordinary application. Only an explicit close
    /// returns to menu-bar-only operation; deactivation and permission callbacks do not.
    func refreshPresentationPolicy() {
        let menuVisible = presentationDefaults.object(forKey: "keyline.showMenuBar") as? Bool ?? true
        let policy: NSApplication.ActivationPolicy = mainWindowIsClosed && menuVisible ? .accessory : .regular
        if NSApp.activationPolicy() != policy {
            NSApp.setActivationPolicy(policy)
            observeWindowActivity(.policyChanged)
        }
    }

    func prepareForBackgroundLaunch() {
        mainWindowIsClosed = true
        refreshPresentationPolicy()
    }

    func show() {
        guard let window else { return }
        mainWindowIsClosed = false
        refreshPresentationPolicy()
        model.refreshPermissions()
        model.refreshHelperInstallationStatus()
        startPermissionTimer()
        permissionWindowTrace.begin(window: window)
        observeWindowActivity(.show)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func update(
        status: String,
        remoteStreaming: Bool,
        audioStatus: String,
        audioIssue: String?,
        audioClients: Int,
        remoteInputEnabled: Bool,
        chromecastConnected: Bool,
        chromecastBLEConnected: Bool,
        chromecastCapture: HIDCaptureState,
        helperInstallationStatus: HIDHelperInstallationStatus? = nil,
        battery: RemoteBatteryLevel? = nil,
        remoteLevelDB: Double? = nil,
        bluetoothRadioState: BluetoothRadioState = .unknown,
        hasSeenRemote: Bool = false
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.model.battery = battery
            self.model.status = status
            self.model.audioStatus = audioStatus
            if self.model.audioIssue != audioIssue { self.model.audioIssue = audioIssue }
            self.model.audioClients = audioClients
            self.model.remoteStreaming = remoteStreaming
            self.model.remoteInputEnabled = remoteInputEnabled
            self.model.chromecastConnected = chromecastConnected
            self.model.chromecastBLEConnected = chromecastBLEConnected
            self.model.applyHelperState(capture: chromecastCapture, installation: helperInstallationStatus)
            if let remoteLevelDB { self.model.remoteLevelDB = remoteLevelDB }
            self.model.bluetoothRadioState = bluetoothRadioState
            self.model.hasSeenRemote = hasSeenRemote
            self.model.refreshPermissions()
        }
    }

    func updateHelperAdminProgress(_ inProgress: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.model.helperAdminActionInProgress != inProgress else { return }
            self.model.helperAdminActionInProgress = inProgress
        }
    }

    func reportHelperAdminFailure(_ operation: HIDHelperAdminOperation, code: Int32) {
        let feedback = HIDHelperAdminFeedback.failed(operation, code: code)
        DispatchQueue.main.async { [weak self] in
            self?.model.reportHelperAdminFailure(feedback)
        }
    }

    func updateRemoteLevel(_ db: Double) {
        DispatchQueue.main.async { [weak self] in self?.model.observeRemoteLevel(db) }
    }

    func windowWillClose(_ notification: Notification) {
        observeWindowActivity(.willClose)
        permissionTimer?.invalidate()
        permissionTimer = nil
        mainWindowIsClosed = true
        refreshPresentationPolicy()
    }

    private func startPermissionTimer() {
        permissionTimer?.invalidate()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) {
            [weak self] _ in
            Task { @MainActor [weak self] in
                self?.model.refreshPermissions()
            }
        }
    }
}
