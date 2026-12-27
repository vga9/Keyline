import AppKit
import CoreGraphics
import SwiftUI

struct KeyboardEventCaptureView: NSViewRepresentable {
    let onCapture: (RemoteCustomShortcut) -> Void
    var onMediaCapture: ((SystemMediaShortcut) -> Void)? = nil
    var onFailure: ((String) -> Void)? = nil
    var rearmGuard: ShortcutRecordingTransaction.RearmGuard
    var focusRequest = 0
    var onRecordingCancelled: (() -> Void)? = nil

    func makeNSView(context: Context) -> KeyboardCaptureNSView {
        let view = KeyboardCaptureNSView()
        view.transaction.rearmGuard = rearmGuard
        view.onCapture = onCapture
        view.onMediaCapture = onMediaCapture
        view.onFailure = onFailure
        view.onRecordingCancelled = onRecordingCancelled
        return view
    }

    func updateNSView(_ nsView: KeyboardCaptureNSView, context: Context) {
        nsView.onCapture = onCapture
        nsView.onMediaCapture = onMediaCapture
        nsView.onFailure = onFailure
        nsView.onRecordingCancelled = onRecordingCancelled
        nsView.requestRecordingFocus(focusRequest)
    }
}

final class KeyboardCaptureNSView: NSView {
    #if DEBUG || RECORDING_VALIDATION
    static var permitsSystemTap = true
    var testReceiptTime: UInt64?
    static var testTapInstaller: ((Int, ShortcutRecordingTapCallbacks) -> ShortcutRecordingTapHandle?)?
    static var testRecordingPermissionState: RuntimePermissionState?
    #endif
    private static weak var activeRecorder: KeyboardCaptureNSView?
    private static var nextTapGeneration = 0
    private enum EventPath: String { case hidTap }
    private struct PendingCompletion {
        let target: RecordedShortcut
        let session: UInt64
        let request: Int
    }

    static var isFocusedRecordingActive: Bool {
        guard let view = activeRecorder, view.recordingHasFocus,
              view.transaction.isArmed || view.transaction.isDraining,
              let tap = view.recordingTap, view.tapGeneration != nil else { return false }
        return tap.isActive
    }

    var onCapture: ((RemoteCustomShortcut) -> Void)?
    var onMediaCapture: ((SystemMediaShortcut) -> Void)?
    var onFailure: ((String) -> Void)?
    var onRecordingCancelled: (() -> Void)?
    private var recordingTap: ShortcutRecordingTapHandle?
    private var keyWindowObserver: NSObjectProtocol?
    private var resignWindowObserver: NSObjectProtocol?
    private var closeWindowObserver: NSObjectProtocol?
    fileprivate var transaction = ShortcutRecordingTransaction()
    private var focusRequest = 0
    private var focusSerial = 0
    private var tapGeneration: Int?
    private var sessionGeneration: UInt64 = 0
    private var pendingCompletion: PendingCompletion?
    private var scheduledDeadlineToken: UInt64 = 0
    private var failureReportedSession: UInt64?
    override var acceptsFirstResponder: Bool { true }

    deinit {
        if let keyWindowObserver { NotificationCenter.default.removeObserver(keyWindowObserver) }
        if let resignWindowObserver { NotificationCenter.default.removeObserver(resignWindowObserver) }
        if let closeWindowObserver { NotificationCenter.default.removeObserver(closeWindowObserver) }
        if Self.activeRecorder === self { Self.activeRecorder = nil }
        recordingTap?.stop()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusSerial += 1 // Discard queued focus work for the old attachment.
        stopRecordingTap()
        sessionGeneration &+= 1
        pendingCompletion = nil
        transaction.cancel()
        scheduledDeadlineToken = transaction.deadlineToken
        failureReportedSession = nil
        if let keyWindowObserver { NotificationCenter.default.removeObserver(keyWindowObserver); self.keyWindowObserver = nil }
        if let resignWindowObserver { NotificationCenter.default.removeObserver(resignWindowObserver); self.resignWindowObserver = nil }
        if let closeWindowObserver { NotificationCenter.default.removeObserver(closeWindowObserver); self.closeWindowObserver = nil }
        guard let window else { return }
        // A fresh attachment is a fresh recording session, already armed only
        // once its focused HID tap is installed below.
        transaction.restart()
        scheduledDeadlineToken = transaction.deadlineToken
        closeWindowObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            self?.cancelRecording()
        }
        resignWindowObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
            self?.cancelRecording()
        }
        keyWindowObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            self?.startRecordingTap()
        }
        refocus(in: window)
    }

    func requestRecordingFocus(_ request: Int) {
        guard request != focusRequest else { return }
        focusRequest = request
        let wasTracking = transaction.isTracking
        // Any queued completion/failure from the previous request is stale.
        sessionGeneration &+= 1
        pendingCompletion = nil
        failureReportedSession = nil
        if wasTracking {
            // A focus request while still recording cannot discard an owned gesture.
            transaction.restart()
            // Re-arm the bounded deadline timer for this request generation.
            scheduledDeadlineToken = .max
            scheduleDeadlineIfNeeded()
        } else {
            stopRecordingTap()
            transaction.restart()
            scheduledDeadlineToken = transaction.deadlineToken
        }
        Log.detail("[SHORTCUT-CAPTURE] refocus request=\(request) tap=\(tapGeneration ?? 0)")
        if recordingHasFocus { startRecordingTap() }
        else if let window { refocus(in: window) }
    }

    private func refocus(in window: NSWindow) {
        focusSerial += 1
        let serial = focusSerial
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.focusSerial == serial, self.window === window else { return }
            // A click in the already focused field need not resign first responder
            // or dismantle the active tap. Recover a tap if one is not installed.
            if window.firstResponder === self { self.startRecordingTap() }
            else {
                window.makeFirstResponder(self)
                if window.firstResponder === self { self.startRecordingTap() }
            }
        }
    }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result {
            startRecordingTap()
            if recordingTap == nil, !recordingHasFocus {
                // Some AppKit paths update firstResponder after this callback returns.
                DispatchQueue.main.async { [weak self] in self?.startRecordingTap() }
            }
        }
        return result
    }

    private var recordingHasFocus: Bool { window?.isKeyWindow == true && window?.firstResponder === self }

    private func capture(_ event: NSEvent, path: EventPath) -> Bool {
        guard recordingHasFocus else { return false }
        if event.type != .keyDown || !event.isARepeat {
            Self.logCapture(event, path: path, request: focusRequest, tapGeneration: tapGeneration ?? 0)
        }
        return record(event)
    }

    /// NX systemDefined events are not keyboard events: reading keyCode or
    /// modifierFlags from them raises NSInternalInconsistencyException. Log only
    /// fields valid for each event kind.
    private static func logCapture(_ event: NSEvent, path: EventPath, request: Int, tapGeneration: Int) {
        let metadata = "path=\(path.rawValue) request=\(request) tap=\(tapGeneration) \(sourceCategory(event.cgEvent)); recorder-focused, no-text"
        switch event.type {
        case .keyDown, .keyUp, .flagsChanged:
            let flags = event.cgEvent?.flags ?? CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
            Log.detail("[SHORTCUT-CAPTURE] channel=keyboard type=\(event.type.rawValue) code=\(event.keyCode) flags=0x\(String(flags.rawValue, radix: 16)) uptime=\(event.timestamp) \(metadata)")
        case .systemDefined:
            Log.detail("[SHORTCUT-CAPTURE] channel=systemDefined type=\(event.type.rawValue) subtype=\(event.subtype.rawValue) data1=0x\(String(event.data1, radix: 16)) data2=\(event.data2) uptime=\(event.timestamp) \(metadata)")
        default:
            Log.detail("[SHORTCUT-CAPTURE] channel=other type=\(event.type.rawValue) uptime=\(event.timestamp) \(metadata)")
        }
    }

    private var receiptTime: UInt64 {
        // Passive NX metadata and keyboard events can use different epochs.
        var now = DispatchTime.now().uptimeNanoseconds
        #if DEBUG || RECORDING_VALIDATION
        if let testReceiptTime { now = testReceiptTime }
        #endif
        return now
    }

    private func record(_ event: NSEvent) -> Bool {
        let update = transaction.capture(event, allowsSystemKeys: onMediaCapture != nil, receivedAt: receiptTime)
        if update.timedOut {
            let request = focusRequest
            let session = sessionGeneration
            failRecording(message: L10n.text("未检测到按键释放，请重新录入。", "Key release was not detected; please record again."),
                          request: request, session: session)
            return update.consumed
        }
        if let target = update.completed {
            pendingCompletion = PendingCompletion(target: target, session: sessionGeneration, request: focusRequest)
        }
        scheduleDeadlineIfNeeded()
        if !transaction.isDraining { flushPendingDeliveryIfReady() }
        return update.consumed
    }

    private func flushPendingDeliveryIfReady() {
        guard let pending = pendingCompletion, !transaction.isDraining else { return }
        pendingCompletion = nil
        guard pending.session == sessionGeneration, pending.request == focusRequest else { return }
        let onCapture = onCapture
        let onMediaCapture = onMediaCapture
        // Never mutate SwiftUI state synchronously inside an event-tap callback.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.sessionGeneration == pending.session, self.focusRequest == pending.request,
                  self.window != nil else { return }
            switch pending.target {
            case let .keyboard(shortcut): onCapture?(shortcut)
            case let .media(key): onMediaCapture?(key)
            }
        }
    }

    private func scheduleDeadlineIfNeeded() {
        let token = transaction.deadlineToken
        guard transaction.ownsGesture else {
            scheduledDeadlineToken = token
            return
        }
        guard token != scheduledDeadlineToken else { return }
        scheduledDeadlineToken = token
        guard let deadline = transaction.deadline else { return }
        let now = receiptTime
        let delay = deadline > now ? deadline - now : 0
        let session = sessionGeneration
        let request = focusRequest
        DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(delay))) { [weak self] in
            self?.handleDeadline(token: token, session: session, request: request)
        }
    }

    private func handleDeadline(token: UInt64, session: UInt64, request: Int) {
        guard sessionGeneration == session, focusRequest == request, transaction.deadlineToken == token else { return }
        if transaction.isTracking {
            _ = transaction.expireNow()
            failRecording(message: L10n.text("未检测到按键释放，请重新录入。", "Key release was not detected; please record again."),
                          request: request, session: session)
            return
        }
        if transaction.isDraining {
            _ = transaction.expireNow()
            scheduleDeadlineIfNeeded()
            flushPendingDeliveryIfReady()
        }
    }

    #if DEBUG || RECORDING_VALIDATION
    // Delivers a local fixture through the real focused recorder without posting it.
    func recordFixture(_ event: NSEvent) -> Bool { capture(event, path: .hidTap) }
    #endif

    private static func sourceCategory(_ event: CGEvent?) -> String {
        guard let event else { return "source=unavailable" }
        let pid = event.getIntegerValueField(.eventSourceUnixProcessID)
        let category = pid == Int64(getpid()) ? "self" : (pid > 0 ? "other-process" : "not-exposed")
        let state = event.getIntegerValueField(.eventSourceStateID)
        let keyboardType = event.getIntegerValueField(.keyboardEventKeyboardType)
        return "source=\(category) sourceState=\(state) keyboardType=\(keyboardType)"
    }

    private static var recordingPermissionState: RuntimePermissionState {
        #if DEBUG || RECORDING_VALIDATION
        if let testRecordingPermissionState { return testRecordingPermissionState }
        if testTapInstaller != nil {
            return RuntimePermissionState(accessibility: true, inputMonitoring: true)
        }
        #endif
        return PermissionRequestSupport.keyboardAccess
    }

    private func startRecordingTap() {
        guard recordingHasFocus, transaction.isArmed, recordingTap == nil else { return }
        guard failureReportedSession != sessionGeneration else { return }
        let request = focusRequest
        let session = sessionGeneration
        let permissionState = Self.recordingPermissionState
        if let missing = ShortcutRecordingPermission.missing(from: permissionState) {
            Log.detail("[SHORTCUT-CAPTURE] event-tap blocked by missing keyboard permissions accessibility=\(permissionState.accessibility) inputMonitoring=\(permissionState.inputMonitoring); recording fails closed")
            failRecording(message: ShortcutRecordingPermission.message(for: missing),
                          request: request, session: session)
            return
        }
        Self.nextTapGeneration += 1
        let generation = Self.nextTapGeneration
        let callbacks = ShortcutRecordingTapCallbacks(
            deliver: { [weak self] type, event in
                guard let self else { return false }
                return self.handleTapEvent(type: type, event: event, generation: generation)
            },
            disabled: { [weak self] type in
                self?.handleTapDisabled(type: type, generation: generation)
            }
        )
        guard let handle = ShortcutRecordingTapFactory.make(generation: generation, callbacks: callbacks) else {
            Log.detail("[SHORTCUT-CAPTURE] event-tap unavailable; recording fails closed instead of using a local monitor")
            failRecording(message: L10n.text("无法启用键盘隔离，请重新录入。", "Keyboard isolation is unavailable; please record again."),
                          request: request, session: session)
            return
        }
        guard handle.enable(), handle.isActive else {
            handle.stop()
            Log.detail("[SHORTCUT-CAPTURE] event-tap could not be enabled; recording fails closed")
            failRecording(message: L10n.text("无法启用键盘隔离，请重新录入。", "Keyboard isolation is unavailable; please record again."),
                          request: request, session: session)
            return
        }
        recordingTap = handle
        tapGeneration = generation
        Self.activeRecorder = self
    }

    private func stopRecordingTap() {
        if Self.activeRecorder === self { Self.activeRecorder = nil }
        recordingTap?.stop()
        recordingTap = nil
        tapGeneration = nil
    }

    private func handleTapEvent(type: CGEventType, event: CGEvent, generation: Int) -> Bool {
        guard generation == tapGeneration, let handle = recordingTap, handle.isActive, recordingHasFocus else { return false }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            handleTapDisabled(type: type, generation: generation)
            return false
        }
        guard event.getIntegerValueField(.eventSourceUserData) != SyntheticInputEvent.marker else { return false }
        if type == .keyDown || type == .keyUp || type == .flagsChanged {
            guard let native = NSEvent(cgEvent: event) else { return false }
            return capture(native, path: .hidTap)
        }
        if type.rawValue == 14, let native = NSEvent(cgEvent: event) {
            return capture(native, path: .hidTap)
        }
        return false
    }

    private func handleTapDisabled(type: CGEventType, generation: Int) {
        guard generation == tapGeneration else { return }
        tapGeneration = nil // Late callbacks from this tap pass through immediately.
        let request = focusRequest
        let session = sessionGeneration
        let message: String
        if type == .tapDisabledByTimeout {
            message = L10n.text("键盘隔离超时，请重新录入。", "Keyboard isolation timed out; please record again.")
        } else {
            message = L10n.text("键盘隔离已失效，请重新录入。", "Keyboard isolation was disabled; please record again.")
        }
        failRecording(message: message, request: request, session: session)
    }

    private func failRecording(message: String, request: Int, session: UInt64) {
        guard session == sessionGeneration, failureReportedSession != session else { return }
        failureReportedSession = session
        sessionGeneration &+= 1
        let failureGeneration = sessionGeneration
        let failedHandle = recordingTap
        pendingCompletion = nil
        scheduledDeadlineToken = transaction.deadlineToken
        transaction.cancel()
        // Tap callbacks (including timeout/disabled) never invalidate or release
        // their own Mach-port handle or userInfo synchronously. State is sealed
        // immediately; handle cleanup and UI notification defer to the next turn.
        if failedHandle != nil { tapGeneration = nil }
        let onFailure = onFailure
        let onRecordingCancelled = onRecordingCancelled
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let failedHandle, let current = self.recordingTap, current === failedHandle {
                self.stopRecordingTap()
            }
            guard self.sessionGeneration == failureGeneration, self.focusRequest == request else { return }
            onFailure?(message)
            onRecordingCancelled?()
        }
    }

    private func cancelRecording(notifyEditor: Bool = true) {
        focusSerial += 1 // A queued focus request may not resurrect a closing or resigned recorder.
        let request = focusRequest
        let wasActive = transaction.ownsGesture || transaction.isArmed || pendingCompletion != nil || recordingTap != nil
        sessionGeneration &+= 1
        let generation = sessionGeneration
        pendingCompletion = nil
        scheduledDeadlineToken = transaction.deadlineToken
        transaction.cancel()
        stopRecordingTap()
        guard notifyEditor, wasActive, let window else { return }
        let callback = onRecordingCancelled
        // Avoid writing SwiftUI state from AppKit while layout may be in progress.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window, self.focusRequest == request,
                  self.sessionGeneration == generation,
                  !self.transaction.isArmed, !self.transaction.isDraining else { return }
            callback?()
        }
    }

    override func mouseDown(with event: NSEvent) {
        transaction.restart()
        window?.makeFirstResponder(self)
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        cancelRecording()
        return true
    }
}
