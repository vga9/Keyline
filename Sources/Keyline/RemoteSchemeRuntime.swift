import AppKit
import CoreGraphics
import ApplicationServices
import KeylineInput

/// Main-run-loop adapter. The repository never posts events; this adapter never edits bindings.
enum RemoteSchemeRuntime {
    static var store: RemoteSchemeStore?
    static var selectedRemote: SupportedRemoteID = .chromecast
    static let physicalButtonNotification = Notification.Name("local.keyline.physicalButton")
    static var installed: Bool { store != nil }
    static var foregroundBundleProvider: () -> String? = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
    static var frontBundle: String? { foregroundBundleProvider() }
    static func isKeyline(_ bundle: String?) -> Bool {
        guard let bundle else { return false }
        return bundle == (Bundle.main.bundleIdentifier ?? ProductIdentity.bundleIdentifier)
            || bundle == ProductIdentity.bundleIdentifier
    }
    static func foregroundDidChange() { cancelInputs() }

    /// Cancel outputs without inventing a physical release or permitting replay.
    static func cancelInputs() {
        precondition(Thread.isMainThread)
        stopRepeating()
        for input in held.activeInputs {
            if !held.cancel(input) { reportAction("按键取消时释放失败，将重试清理") }
        }
        contexts = contexts.filter { held.activeInputs.contains($0.key) }
    }
    static func binding(remote: SupportedRemoteID, button: String) -> SchemeResolution? {
        guard Thread.isMainThread else { return nil }
        if isKeyline(frontBundle) { return .disabled }
        return MainActor.assumeIsolated { store?.resolve(remote: remote, button: button, bundleIdentifier: frontBundle) }
    }
    static var allowsForeground: Bool {
        !isKeyline(frontBundle) && MainActor.assumeIsolated { store?.hasActiveScheme(bundleIdentifier: frontBundle) ?? false }
    }

    static var revision: Int { MainActor.assumeIsolated { store?.revision ?? -1 } }
    static func needsCapture(_ remote: SupportedRemoteID) -> Bool {
        // Capture even with every scheme off. Otherwise macOS receives the original
        // consumer/system usages and becomes an invisible fallback "scheme".
        true
    }
    static var voiceShortcut: RemoteCustomShortcut? {
        guard installed, case let .shortcut(key) = binding(remote: selectedRemote, button: "voice") else { return nil }
        return key
    }
    static var observedModifier: KeyboardModifier {
        voiceShortcut.flatMap { ShortcutRecordingSupport.modifier(for: $0.keyCode) } ?? .leftOption
    }
    static var userActivity = RemoteUserActivity()
    static func notify(remote: SupportedRemoteID, button: String, down: Bool) {
        let buttons = RemoteProfiles.buttons(for: remote)
        userActivity.receive(knownButton: buttons.contains { $0.id == button }, down: down)
        NotificationCenter.default.post(name: physicalButtonNotification, object: nil,
            userInfo: ["remote": remote.rawValue, "button": button, "down": down])
    }
    // Frozen per physical press: release never resolves against a different app
    // or a newly edited binding. Output ownership lives in the platform-free core.
    private struct PressContext {
        let bundle: String?
        let resolution: SchemeResolution?
    }
    static var reportAction: (String) -> Void = { RemoteActionReporter.shared.report($0) }
    static var keyboardOutput = RemoteKeyboardOutput()
    static var canPostKeyboard: () -> Bool = { AXIsProcessTrusted() }
    private static let held = HeldInputController<RemoteInputID, RemoteOutput> {
        keyboardOutput.dispatch($0)
    }
    private static var contexts: [RemoteInputID: PressContext] = [:]

    static var repeatTiming: () -> (delay: TimeInterval, interval: TimeInterval) = {
        (NSEvent.keyRepeatDelay, NSEvent.keyRepeatInterval)
    }
    private struct RepeatSession { let token: UUID; let timer: Timer; var count = 0 }
    private static var repeating: [RemoteInputID: RepeatSession] = [:]

    static func stopRepeating(remote: SupportedRemoteID? = nil) {
        precondition(Thread.isMainThread)
        for input in Array(repeating.keys) where remote == nil || input.remote == remote {
            stopRepeat(input)
        }
    }
    private static func stopRepeat(_ input: RemoteInputID) {
        guard let session = repeating.removeValue(forKey: input) else { return }
        session.timer.invalidate()
        if session.count > 0 { reportAction("按键 \(input.button)：已发出 \(session.count) 次重复按下（不代表目标已执行）") }
    }
    private static func startRepeat(_ input: RemoteInputID) {
        let timing = repeatTiming()
        guard timing.delay.isFinite, timing.delay >= 0,
              timing.interval.isFinite, timing.interval >= 0.001 else { return }
        let token = UUID()
        let timer = Timer(timeInterval: timing.interval, repeats: true) { _ in
            guard repeating[input]?.token == token else { return }
            guard let context = contexts[input], context.bundle == frontBundle, canPostKeyboard() else {
                stopRepeat(input)
                return
            }
            guard held.repeatLastOutput(input) else {
                stopRepeat(input)
                reportAction("重复按下事件构造失败，已停止重复；请松开后重试")
                return
            }
            repeating[input]?.count += 1
        }
        timer.fireDate = Date().addingTimeInterval(max(timing.delay, timing.interval))
        repeating[input] = RepeatSession(token: token, timer: timer)
        RunLoop.main.add(timer, forMode: .common)
    }

    static func releaseInputs(remote: SupportedRemoteID? = nil) {
        precondition(Thread.isMainThread)
        stopRepeating(remote: remote)
        let succeeded = held.releaseAll { remote == nil || $0.remote == remote }
        contexts = contexts.filter { held.activeInputs.contains($0.key) }
        if !succeeded { reportAction("按键释放事件构造失败，将在后续清理时重试") }
    }

    static func retryReleases() {
        precondition(Thread.isMainThread)
        held.retryReleases()
        contexts = contexts.filter { held.activeInputs.contains($0.key) }
    }

    static func reconcileBindings() {
        precondition(Thread.isMainThread)
        MainActor.assumeIsolated {
            for (input, context) in contexts {
                let current: SchemeResolution? = isKeyline(context.bundle) ? .disabled : store?.resolve(remote: input.remote, button: input.button, bundleIdentifier: context.bundle)
                if current != context.resolution {
                    stopRepeat(input)
                    if !held.cancel(input) { reportAction("绑定已变更，但旧按键释放失败，将重试清理") }
                }
            }
        }
    }

    static func post(button: RemoteButtonDefinition, remote: SupportedRemoteID, down: Bool) {
        precondition(Thread.isMainThread)
        let input = RemoteInputID(remote: remote, button: button.id)
        Log.detail("[MAPPING] remote=\(remote.rawValue) button=\(button.id) edge=\(down ? "down" : "up")")
        if !down {
            stopRepeat(input)
            if held.release(input) {
                contexts.removeValue(forKey: input)
                Log.detail("[MAPPING] release-complete remote=\(remote.rawValue) button=\(button.id)")
            }
            else { reportAction("松开事件构造失败，将重试清理") }
            return
        }
        guard !held.activeInputs.contains(input) else {
            Log.detail("[MAPPING] duplicate-down-consumed remote=\(remote.rawValue) button=\(button.id)")
            return
        }
        let bundle = frontBundle
        let resolution = MainActor.assumeIsolated {
            isKeyline(bundle) ? .disabled : store?.resolve(remote: remote, button: button.id, bundleIdentifier: bundle)
        }
        contexts[input] = PressContext(bundle: bundle, resolution: resolution)
        var outputs: [RemoteOutput] = []
        var label: String?
        switch resolution {
        case let .shortcut(key):
            outputs = RemoteKeyboardOutput.outputs(for: key) ?? []; label = key.label
        case let .media(key):
            outputs = RemoteKeyboardOutput.outputs(for: key) ?? []; label = key.title
        case .disabled, nil: break
        }
        Log.detail("[MAPPING] resolved remote=\(remote.rawValue) button=\(button.id) outputs=\(outputs.count) keylineForeground=\(isKeyline(bundle))")
        guard canPostKeyboard(), frontBundle == bundle else {
            held.press(input, outputs: [])
            if label != nil { reportAction("未发送：辅助功能未授权或前台应用已变化") }
            return
        }
        if case .shortcut = resolution, outputs == [.keyboard(0x39)], let label {
            // Own the physical gesture through UP without owning a host key.
            // A failed request is also consumed until UP.
            held.press(input, outputs: [])
            let result = keyboardOutput.toggleStandaloneCapsLock()
            reportAction("\(button.title) → \(label)：\(result.message)")
            Log.detail("[CAPS-LOCK] \(result.message)")
            return
        }
        let sent = held.press(input, outputs: outputs)
        Log.detail("[MAPPING] dispatch remote=\(remote.rawValue) button=\(button.id) accepted=\(sent) outputs=\(outputs.count); target-response=unverified")
        if sent, outputs.last?.supportsRepeat == true { startRepeat(input) }
        if let label {
            let message = sent && !outputs.isEmpty ? "已发出按下，松手时释放（不代表目标已执行）" : "无法构造按键事件，未发送"
            reportAction("\(button.title) → \(label)：\(message)")
        }
    }
}
