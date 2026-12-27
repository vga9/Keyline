#if DEBUG
import Foundation
import AppKit
import CoreGraphics
import KeylineInput

/// Current permission gates and event/endpoint construction only; no IME sessions.
enum SafetySelfTest {
    private static func emit(_ value: String) {
        FileHandle.standardError.write(Data((value + "\n").utf8))
    }
    static func run() -> Bool {
        guard IdentityMigrationSelfTest.run(), LocalSupportSelfTest.run() else { return false }
        var failures = 0, count = 0
        func check(_ condition: @autoclosure () -> Bool, _ label: String) {
            count += 1
            if !condition() { failures += 1; emit("[SAFETY-TEST] FAIL \(label)") }
        }
        check(PermissionKind.inputMonitoring.availabilityTitle(true) == L10n.text("可用", "Available"),
            "effective listening access does not claim a separate Input Monitoring grant")
        check(PermissionKind.accessibility.availabilityTitle(true) == L10n.text("可用", "Available"),
            "current AX trust does not claim the app is still listed in System Settings")
        for kind in [PermissionKind.accessibility, .inputMonitoring, .bluetooth] {
            check(kind.availabilityTitle(true) == L10n.text("可用", "Available") &&
                  kind.availabilityTitle(false) == L10n.text("需授权", "Permission needed"),
                  "permission row uses unified available/needed copy: \(kind.rawValue)")
        }
        for accessibility in [false, true] {
            for input in [false, true] {
                let keyboard = RuntimePermissionState(accessibility: accessibility, inputMonitoring: input)
                for bluetooth in [false, true] {
                    check(keyboard.needsSetup(bluetooth: bluetooth) == !(accessibility && input && bluetooth),
                        "home permissions shortcut hides only when all required access checks pass")
                }
            }
        }
        do {
            var inputCalls = 0
            let input: () -> Bool = { inputCalls += 1; return true }
            check(PermissionRequestSupport.request(.accessibility, inputMonitoring: input,
                accessibilityGranted: { false }, inputMonitoringGranted: { false }) == .requested,
                "AX request checks current trust and asks the caller to open Settings")
            check(inputCalls == 0, "AX visit does not touch the input-monitoring request backend")
            check(PermissionRequestSupport.request(.inputMonitoring, inputMonitoring: input,
                accessibilityGranted: { false }, inputMonitoringGranted: { false }) == .requested,
                "input request success never overrides a still-blocked live check")
            check(inputCalls == 1, "input action calls its own backend once")
            for kind in [PermissionKind.microphone, .bluetooth] {
                check(PermissionRequestSupport.request(kind, inputMonitoring: input,
                    accessibilityGranted: { false }, inputMonitoringGranted: { false }) == .unsupported,
                    "unrelated permission does not trigger privileged request: \(kind.rawValue)")
            }
            check(inputCalls == 1, "no unrelated permission side effects")
            check(PermissionRequestSupport.request(.accessibility, inputMonitoring: input,
                accessibilityGranted: { true }, inputMonitoringGranted: { false }) == .alreadyGranted,
                "reuse effective accessibility grant")
            check(PermissionRequestSupport.request(.inputMonitoring, inputMonitoring: input,
                accessibilityGranted: { false }, inputMonitoringGranted: { true }) == .alreadyGranted,
                "reuse effective input monitoring grant")
            check(inputCalls == 1, "valid grants never invoke request API")
            var grantedDuringRequest = false
            check(PermissionRequestSupport.request(.inputMonitoring,
                inputMonitoring: { grantedDuringRequest = true; return false },
                inputMonitoringGranted: { grantedDuringRequest }) == .alreadyGranted,
                "effective post-request access wins over a stale request result")
        }
        do {
            var setup = InputPermissionSetup()
            check(!setup.canReopen, "fresh input setup must not offer a premature relaunch")
            setup.requested()
            check(setup.offersSettings && !setup.canReopen,
                  "denied or pending native request leads to Settings, not relaunch")
            setup.openedSettings(success: false)
            check(!setup.canReopen, "failed Settings navigation cannot advance recovery")
            setup.openedSettings(success: true)
            check(setup.canReopen, "if still blocked after Settings, allow an explicit Keyline-only relaunch")
            setup.granted()
            check(!setup.offersSettings && !setup.canReopen,
                  "effective in-process grant immediately removes recovery actions")
            for kind in PermissionKind.allCases {
                for granted in [false, true] {
                    for setup in [InputPermissionSetup.request, .settings, .settingsOpened] {
                        for unstable in [false, true] {
                            let actual = PermissionSettingsAction.resolve(kind: kind, granted: granted,
                                setup: setup, needsStableInstallation: unstable)
                            let expected: PermissionSettingsAction = granted ? .settings
                                : kind != .inputMonitoring ? .request
                                : setup == .settingsOpened && !unstable ? .reopen
                                : setup.offersSettings ? .settings : .request
                            check(actual == expected, "permission primary action preserves live grant/install guards")
                        }
                    }
                }
            }
            check(PermissionRequestSupport.isTranslocated(URL(fileURLWithPath:
                "/private/var/folders/test/T/AppTranslocation/13769010-B001-4772-B3F4-D774AC75000E/d/Keyline.app")),
                "do not prepare a relaunch through the transient Gatekeeper mount")
            check(!PermissionRequestSupport.isTranslocated(URL(fileURLWithPath: "/Applications/Keyline.app")),
                "installed Keyline may use normal app relaunch")
            check(!PermissionRequestSupport.isTranslocated(URL(fileURLWithPath: "/Users/test/AppTranslocation/Keyline.app")),
                "ordinary directory names must not be confused with a Gatekeeper mount")
        }
        for hidAvailable in [false, true] {
            for eventsAvailable in [false, true] {
                let access = PermissionRequestSupport.InputAccess(events: eventsAvailable, hid: hidAvailable)
                var hidCalls = 0, eventCalls = 0
                var observedRequests: [PermissionRequestSupport.InputRequestBackend] = []
                _ = PermissionRequestSupport.requestInputMonitoring(access: access, hid: {
                    hidCalls += 1; return false
                }, events: {
                    eventCalls += 1; return false
                }, didRequest: { backend, _ in observedRequests.append(backend) })
                check(observedRequests == (!hidAvailable ? [.hid] : !eventsAvailable ? [.events] : []),
                      "diagnostic names only the API actually invoked")
                check(hidCalls == (hidAvailable ? 0 : 1) && eventCalls == (hidAvailable && !eventsAvailable ? 1 : 0),
                    "first authorization requests IOHID for the actual report listener, once; CG only if IOHID already works")
            }
        }
        do {
            let blocked = RuntimePermissionState(accessibility: false, inputMonitoring: false)
            let granted = RuntimePermissionState(accessibility: true, inputMonitoring: true)
            check(RemoteConnectionStatus.resolve(hid: false, ble: true, streaming: false,
                permissions: blocked, bluetoothGranted: true) == .bleReadyAwaitingPermissions,
                "connected BLE must report blocked keys, not connecting Bluetooth")
            check(RemoteConnectionStatus.resolve(hid: false, ble: true, streaming: false,
                permissions: granted, bluetoothGranted: true) == .bleReadyAwaitingHID,
                "connected BLE with granted access reports HID failure separately")
            check(RemoteConnectionStatus.resolve(hid: true, ble: false, streaming: false,
                permissions: granted, bluetoothGranted: true) == .hidReadyAwaitingBLE,
                "HID and BLE readiness remain distinct")
            check(RemoteConnectionStatus.resolve(hid: false, ble: false, streaming: false,
                permissions: blocked, bluetoothGranted: true) == .awaitingPermissions,
                "missing permission is not diagnosed as unpaired")
            check(RemoteConnectionStatus.resolve(hid: false, ble: false, streaming: false,
                permissions: granted, bluetoothGranted: true) == .disconnected,
                "real disconnected state remains visible")
            check(RemoteConnectionStatus.resolve(hid: false, ble: false, streaming: false,
                permissions: granted, bluetoothGranted: false) == .bluetoothPermissionRequired,
                "Bluetooth consent has a distinct state")
            check(RemoteConnectionStatus.resolve(hid: true, ble: true, streaming: true,
                permissions: granted, bluetoothGranted: true) == .ready(streaming: true),
                "ready transport keeps streaming state")
            check(PermissionRecoverySupport.arguments(for: .accessibility,
                bundleID: PermissionRecoverySupport.bundleIdentifier) ==
                ["reset", "Accessibility", "local.keyline.mac"],
                "recovery targets only this app's AX service")
            check(PermissionRecoverySupport.arguments(for: .inputMonitoring,
                bundleID: PermissionRecoverySupport.bundleIdentifier) ==
                ["reset", "ListenEvent", "local.keyline.mac"],
                "recovery targets only this app's input service")
            for kind in [PermissionKind.microphone, .bluetooth] {
                check(PermissionRecoverySupport.arguments(for: kind,
                    bundleID: PermissionRecoverySupport.bundleIdentifier) == nil,
                    "recovery cannot reset unrelated service: \(kind.rawValue)")
            }
            for bundleID: String? in [nil, "com.apple.Terminal", "", "local.keyline.mac; echo unsafe"] {
                check(PermissionRecoverySupport.arguments(for: .accessibility, bundleID: bundleID) == nil,
                    "recovery rejects other or malformed app identities")
            }
        }
        do {
            var policy = PermissionRuntimePolicy()
            let denied = RuntimePermissionState(accessibility: false, inputMonitoring: false)
            let axOnly = RuntimePermissionState(accessibility: true, inputMonitoring: false)
            let granted = RuntimePermissionState(accessibility: true, inputMonitoring: true)
            check(policy.reconcile(denied, resourcesReady: false, now: 0) == .stop, "initial denial stops safely")
            check(policy.reconcile(denied, resourcesReady: false, now: 1) == .none, "no repeated denied teardown")
            check(policy.reconcile(axOnly, resourcesReady: false, now: 2) == .none, "partial grant cannot start interception")
            check(policy.reconcile(granted, resourcesReady: false, now: 3) == .start, "grant starts failed resources")
            check(policy.reconcile(granted, resourcesReady: false, now: 4) == .none, "failed resource retry is bounded")
            check(policy.reconcile(granted, resourcesReady: false, now: 8) == .start, "failed resource retries after backoff")
            check(policy.reconcile(granted, resourcesReady: true, now: 20) == .none, "healthy resources never restart")
            check(policy.reconcile(axOnly, resourcesReady: true, now: 21) == .stop, "revocation stops healthy resources")
            check(policy.reconcile(axOnly, resourcesReady: false, now: 22) == .none, "revocation teardown idempotent")
            check(policy.reconcile(granted, resourcesReady: false, now: 23) == .start, "regrant restores without app restart")
            var initiallyGranted = PermissionRuntimePolicy()
            check(initiallyGranted.reconcile(granted, resourcesReady: false, now: 0) == .start, "existing effective grants work on launch")
            var live = PermissionRuntimePolicy()
            check(live.reconcile(denied, providerRunning: false,
                helperAdminActionInProgress: false, now: 0) == .stop,
                "live initial denial stops resources")
            check(live.reconcile(denied, providerRunning: true,
                helperAdminActionInProgress: true, now: 1) == .none,
                "live denied permissions never stop a pending admin helper action")
            check(live.reconcile(denied, providerRunning: false,
                helperAdminActionInProgress: true, now: 1.5) == .none,
                "live pending admin action stays alive while provider reports running")
            check(live.reconcile(denied, providerRunning: true,
                helperAdminActionInProgress: false, now: 2) == .stop,
                "live denied permissions stop capture once admin action settles")
            check(live.reconcile(denied, providerRunning: false,
                helperAdminActionInProgress: false, now: 3) == .none,
                "live denial teardown remains idempotent")
            check(live.reconcile(granted, providerRunning: false,
                helperAdminActionInProgress: false, now: 4) == .start,
                "live grant starts resources")
            check(live.reconcile(granted, providerRunning: true,
                helperAdminActionInProgress: true, now: 5) == .none,
                "live grant does not restart a pending admin action")
            check(live.reconcile(denied, providerRunning: true,
                helperAdminActionInProgress: true, now: 6) == .none,
                "live revocation never cancels a pending admin action")
            check(live.reconcile(denied, providerRunning: true,
                helperAdminActionInProgress: false, now: 7) == .stop,
                "live revocation stops settled resources after admin action")
        }
        do {
            // Fixture only: creates NSEvent objects, never posts volume or other system actions.
            var state = ShortcutCaptureState()
            let volume = SystemMediaShortcut(key: .volumeUp)
            if let event = volume.makeNSEvent(down: true) {
                check(state.capture(event) == .media(volume), "physical media event namespace is recorded as volume-up, not ignored or A")
            } else { check(false, "volume fixture construction") }
        }
        do {
            for mediaKey in SystemMediaShortcut.Key.namedKeys {
                var state = ShortcutCaptureState()
                let key = SystemMediaShortcut(key: mediaKey, flags: CGEventFlags([.maskAlternate, .maskShift]).rawValue)
                guard let down = key.makeNSEvent(down: true), let up = key.makeNSEvent(down: false) else {
                    check(false, "media event pair construction"); continue
                }
                check(state.capture(down) == .media(key), "record media key and modifiers: \(mediaKey)")
                check(state.capture(up) == nil, "media release never overwrites recording: \(mediaKey)")
                check(key.makeEvent(down: true)?.type.rawValue == 14, "media replay does not use virtual keyboard namespace")
                check(key.makeEvent(down: true)?.getIntegerValueField(.eventSourceUserData) == SyntheticInputEvent.marker, "media replay is tagged against self-recording")
                let roundtrip = try? JSONEncoder().encode(key)
                check(roundtrip.flatMap { try? JSONDecoder().decode(SystemMediaShortcut.self, from: $0) } == key, "structured media roundtrip")
            }
            for (code, key): (UInt16, SystemMediaShortcut.Key) in [(0x48, .volumeUp), (0x49, .volumeDown), (0x4A, .mute)] {
                var state = ShortcutCaptureState()
                let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.shift, .option], timestamp: 0,
                    windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
                check(state.capture(event) == .media(SystemMediaShortcut(key: key, flags: CGEventFlags([.maskShift, .maskAlternate]).rawValue)), "virtual volume key alternative becomes media, preserving modifiers")
            }
            var state = ShortcutCaptureState()
            _ = state.flagsChanged(keyCode: 0x3A, flags: .maskAlternate)
            _ = state.capture(SystemMediaShortcut(key: .volumeDown, flags: CGEventFlags.maskAlternate.rawValue).makeNSEvent(down: true)!)
            check(state.flagsChanged(keyCode: 0x3A, flags: []) == nil, "modifier release does not replace media chord")
            check(!SystemMediaShortcut(key: .volumeUp, flags: UInt64.max).isValid, "untrusted media flags rejected")
            check(SystemMediaShortcut(key: .volumeUp, flags: UInt64.max).makeEvent(down: true) == nil, "invalid media flags never produce event")
            check(SystemMediaShortcut.Key(rawValue: 0xFFFF) == nil && SystemMediaShortcut.Key(rawValue: -1) == nil, "negative code and NX_NOSPECIALKEY are not real inputs")
            check(ShortcutRecordingSupport.make(keyCode: 0x69, flags: []).label == "F13", "F13 is named and available")
            check(ShortcutRecordingSupport.make(keyCode: 0x53, flags: .maskControl).label == "⌃小键盘 1", "keypad namespace remains distinct")
            func fixture(code: Int, subtype: Int16 = 8, state: Int = 0xA, repeatKey: Bool = false) -> NSEvent {
                NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: 0, context: nil, subtype: subtype,
                    data1: (code << 16) | (state << 8) | (repeatKey ? 1 : 0), data2: -1)!
            }
            check(state.capture(fixture(code: 0, repeatKey: true)) == nil, "media auto-repeat does not replace draft")
            check(state.capture(fixture(code: 0, subtype: 9)) == nil, "unrelated system-defined event ignored")
            check(state.capture(fixture(code: 0, state: 1)) == nil, "invalid media phase ignored")
            check(state.capture(fixture(code: 999)) == .media(SystemMediaShortcut(key: .init(rawValue: 999)!)),
                  "unnamed NX event is retained in the system namespace, not dropped or guessed")
        }
        // Exercise the production output translator with an in-memory sink.
        func translatedEvents(_ shortcut: RemoteCustomShortcut?) -> [CGEvent] {
            guard let shortcut, let outputs = RemoteKeyboardOutput.outputs(for: shortcut) else { return [] }
            var events: [CGEvent] = []
            let output = RemoteKeyboardOutput { events.append($0) }
            let held = HeldInputController<RemoteInputID, RemoteOutput>(dispatch: output.dispatch)
            let input = RemoteInputID(remote: .chromecast, button: "fixture")
            guard held.press(input, outputs: outputs), held.release(input) else { return [] }
            return events
        }
        // Construct events only. Never post a key, open a window or route audio.
        for key in KeyboardModifier.allCases {
            var state = ShortcutCaptureState()
            check(state.flagsChanged(keyCode: key.keyCode, flags: key.flag) == nil,
                "modifier waits for release: \(key.rawValue)")
            let shortcut = state.flagsChanged(keyCode: key.keyCode, flags: [])
            check(shortcut?.keyCode == key.keyCode, "capture modifier side: \(key.rawValue)")
            let events = translatedEvents(shortcut)
            let down = events.first
            let up = events.last
            check(down?.type == .flagsChanged && down?.flags == key.flag.union(key.sideFlag),
                "modifier down flags and side: \(key.rawValue)")
            check(up?.type == .flagsChanged && up?.flags.isEmpty == true,
                "modifier release clears flags: \(key.rawValue)")
        }
        do {
            var state = ShortcutCaptureState()
            _ = state.flagsChanged(keyCode: 0x3B, flags: .maskControl)
            let tab = state.keyDown(keyCode: 0x30, flags: [.maskControl, .maskShift])
            check(tab.label == "⌃⇧Tab", "record control shift tab")
            check(state.flagsChanged(keyCode: 0x3B, flags: []) == nil, "release cannot overwrite combination")
            check(translatedEvents(tab).contains { $0.type == .keyDown && $0.getIntegerValueField(.keyboardEventKeycode) == 48 }, "ordinary shortcut uses keyDown")
            check(translatedEvents(tab).contains { $0.type == .keyUp && $0.getIntegerValueField(.keyboardEventKeycode) == 48 }, "ordinary shortcut uses keyUp")
            let fn = ShortcutRecordingSupport.make(keyCode: 0x00, flags: [.maskSecondaryFn, .maskCommand])
            check(fn.label == "⌘Fn+A", "Fn retained in combination")
            check(translatedEvents(fn).first { $0.type == .keyDown }?.flags.contains(.maskSecondaryFn) == true, "Fn replay flag")
            let encoded = try? JSONEncoder().encode(tab)
            check(encoded.flatMap { try? JSONDecoder().decode(RemoteCustomShortcut.self, from: $0) } == tab,
                "shortcut persistence remains compatible")
            _ = state.keyDown(keyCode: 0x00, flags: [])
            _ = state.flagsChanged(keyCode: 0x36, flags: .maskCommand)
            check(state.flagsChanged(keyCode: 0x36, flags: [])?.keyCode == 0x36,
                "ordinary key does not poison next standalone modifier")
            _ = state.flagsChanged(keyCode: 0x37, flags: .maskCommand)
            _ = state.flagsChanged(keyCode: 0x38, flags: [.maskCommand, .maskShift])
            check(state.flagsChanged(keyCode: 0x37, flags: [])?.flags == KeyboardModifier.leftCommand.flag.union(KeyboardModifier.leftCommand.sideFlag).union(KeyboardModifier.leftShift.flag).union(KeyboardModifier.leftShift.sideFlag).rawValue,
                "modifier-only chord retains both keys rather than dropping the binding")
        }
        do {
            let official = LoopbackDriverProfile.blackHole2ch
            func descriptor(uid: String, name: String = "BlackHole 2ch", inputs: Int = 2,
                            outputs: Int = 2, rate: Double = 48_000, id: UInt32 = 100) -> AudioDeviceDescriptor {
                .init(id: id, uid: uid, name: name, inputChannels: inputs, outputChannels: outputs,
                      nominalSampleRate: rate, transport: 0)
            }
            let good = descriptor(uid: official.deviceUID)
            check(official.endpoint(in: [good]) == good, "official 48 kHz duplex device accepted")
            check(LoopbackDriverProfile.allCases == [official], "only official driver is selectable")
            check(official.endpoint(in: []) == nil, "absent official endpoint fails closed")
            check(official.endpoint(in: [descriptor(uid: "unrelated", name: "BlackHole 2ch")]) == nil,
                  "look-alike display name cannot bind wrong UID")
            check(official.endpoint(in: [descriptor(uid: official.deviceUID, name: "Renamed loopback")]) != nil,
                  "correct UID remains valid if display name changes")
            check(official.endpoint(in: [descriptor(uid: official.deviceUID, inputs: 0)]) == nil, "output-only device rejected")
            check(official.endpoint(in: [descriptor(uid: official.deviceUID, outputs: 0)]) == nil, "input-only device rejected")
            check(official.endpoint(in: [descriptor(uid: official.deviceUID, inputs: 16)]) == nil, "wrong channel layout rejected")
            check(official.endpoint(in: [descriptor(uid: official.deviceUID, rate: 44_100)]) == nil, "wrong sample rate fails closed, no system change")
            check(official.endpoint(in: [good, good]) == nil, "duplicate UID ambiguity fails closed")
        }
        emit("[SAFETY-TEST] completed checks=\(count) failures=\(failures)")
        return failures == 0
    }
}
#endif
