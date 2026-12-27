#if DEBUG || RECORDING_VALIDATION
import AppKit
import CoreGraphics

final class RecordingFixtureTap: ShortcutRecordingTapHandle {
    let generation: Int
    let callbacks: ShortcutRecordingTapCallbacks
    var enableSucceeds = true
    private(set) var enabled = false
    private(set) var stopped = false
    private(set) var enableCount = 0
    private(set) var stopCount = 0

    init(generation: Int, callbacks: ShortcutRecordingTapCallbacks) {
        self.generation = generation
        self.callbacks = callbacks
    }

    var isActive: Bool { enabled && !stopped }

    func enable() -> Bool {
        enableCount += 1
        guard !stopped, enableSucceeds else { return false }
        enabled = true
        return true
    }

    func stop() {
        stopCount += 1
        stopped = true
        enabled = false
    }

    func triggerDisabled(_ type: CGEventType) {
        callbacks.disabled(type)
    }

    func deliver(_ event: CGEvent) -> Bool {
        callbacks.deliver(event.type, event)
    }

    func deliverNSEvent(_ event: NSEvent) -> Bool {
        guard let cg = event.cgEvent else { return false }
        let type: CGEventType
        if event.type == .systemDefined {
            type = CGEventType(rawValue: 14)!
        } else {
            type = cg.type
        }
        return callbacks.deliver(type, cg)
    }
}

/// Production KeyboardCaptureNSView / tap lifecycle fixtures. Only the Mach
/// port factory is replaced; event delivery and transactions are production code.
@MainActor
enum ShortcutRecordingViewSelfTest {
    private final class FixtureKeyWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }
    private final class TapInstaller {
        var failWithNil = false
        var enableSucceeds = true
        var taps: [RecordingFixtureTap] = []
        func install(generation: Int, callbacks: ShortcutRecordingTapCallbacks) -> ShortcutRecordingTapHandle? {
            if failWithNil { return nil }
            let tap = RecordingFixtureTap(generation: generation, callbacks: callbacks)
            tap.enableSucceeds = enableSucceeds
            taps.append(tap)
            return tap
        }
    }

    static func run() -> Bool {
        var checks = 0, failures = 0
        func check(_ result: @autoclosure () -> Bool, _ name: String) {
            checks += 1
            if !result() {
                failures += 1
                FileHandle.standardError.write(Data("[SHORTCUT-VIEW] FAIL \(name)\n".utf8))
            }
        }
        _ = NSApplication.shared
        let priorInstaller = KeyboardCaptureNSView.testTapInstaller
        let priorPermission = KeyboardCaptureNSView.testRecordingPermissionState
        defer {
            KeyboardCaptureNSView.testTapInstaller = priorInstaller
            KeyboardCaptureNSView.testRecordingPermissionState = priorPermission
        }

        func pump(_ seconds: TimeInterval = 0.04) {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
        }
        func makeFixture(installer: TapInstaller, configure: (KeyboardCaptureNSView) -> Void) -> (NSWindow, KeyboardCaptureNSView) {
            KeyboardCaptureNSView.testTapInstaller = { generation, callbacks in
                installer.install(generation: generation, callbacks: callbacks)
            }
            let window = FixtureKeyWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 120),
                                          styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let view = KeyboardCaptureNSView(frame: NSRect(x: 0, y: 0, width: 2, height: 2))
            configure(view)
            window.contentView = view
            window.makeFirstResponder(view)
            pump()
            return (window, view)
        }
        func release(_ fixture: (NSWindow, KeyboardCaptureNSView)) {
            fixture.1.removeFromSuperview()
            fixture.0.close()
            pump(0.01)
        }
        func keyEvent(_ type: CGEventType, _ key: UInt16, flags: CGEventFlags = [],
                      timestamp: UInt64 = 0, isRepeat: Bool = false) -> CGEvent {
            let raw = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: type != .keyUp)!
            raw.type = type
            raw.flags = flags
            raw.timestamp = timestamp
            if type == .keyDown {
                raw.setIntegerValueField(.keyboardEventAutorepeat, value: isRepeat ? 1 : 0)
            }
            return raw
        }
        func systemEvent(_ key: SystemMediaShortcut.Key, down: Bool, timestamp: UInt64 = 0,
                         isRepeat: Bool = false) -> CGEvent {
            let data = (key.rawValue << 16) | ((down ? 0xA : 0xB) << 8) | (isRepeat ? 1 : 0)
            let native = NSEvent.otherEvent(
                with: .systemDefined, location: .zero,
                modifierFlags: [], timestamp: TimeInterval(timestamp) / 1_000_000_000,
                windowNumber: 0, context: nil, subtype: 8, data1: data, data2: -1
            )!
            let cg = native.cgEvent!
            cg.timestamp = timestamp
            return cg
        }
        func target(_ key: UInt16, _ flags: CGEventFlags = []) -> RecordedShortcut {
            .keyboard(ShortcutRecordingSupport.make(keyCode: key, flags: flags))
        }

        do {
            // Tap creation unavailable: fail closed, notify, and never pretend
            // recording is armed or capture through a local monitor fallback.
            for enableFails in [false, true] {
                let installer = TapInstaller()
                installer.failWithNil = !enableFails
                installer.enableSucceeds = !enableFails
                var captured: [RecordedShortcut] = []
                var cancellationCount = 0
                var failureMessages: [String] = []
                let fixture = makeFixture(installer: installer) { view in
                    view.onCapture = { captured.append(.keyboard($0)) }
                    view.onMediaCapture = { captured.append(.media($0)) }
                    view.onFailure = { failureMessages.append($0) }
                    view.onRecordingCancelled = { cancellationCount += 1 }
                }
                defer { release(fixture) }
                check(failureMessages.count == 1 && !failureMessages[0].isEmpty,
                      "unavailable tap reports a visible recording failure")
                check(cancellationCount == 1, "unavailable tap exits or cancels the recording session")
                check(!KeyboardCaptureNSView.isFocusedRecordingActive,
                      "unavailable tap never reports an active focused recorder")
                check(!fixture.1.recordFixture(NSEvent(cgEvent: keyEvent(.keyDown, 4))!),
                      "unavailable tap leaves no hidden local capture path armed")
                if enableFails {
                    check(installer.taps.count == 1 && installer.taps[0].stopCount == 1 && !installer.taps[0].isActive,
                          "a tap that fails to enable is stopped rather than silently downgraded")
                } else {
                    check(installer.taps.isEmpty, "failed tap creation installs no tap")
                }
            }
        }
        do {
            // Missing effective keyboard permissions fail closed before any tap
            // creation, report the actionable permission message, and never
            // present an armed/blue recording state.
            let cases: [(RuntimePermissionState, MissingKeyboardPermissions)] = [
                (RuntimePermissionState(accessibility: false, inputMonitoring: false), .both),
                (RuntimePermissionState(accessibility: true, inputMonitoring: false), .inputMonitoring),
                (RuntimePermissionState(accessibility: false, inputMonitoring: true), .accessibility),
            ]
            for (state, missing) in cases {
                KeyboardCaptureNSView.testRecordingPermissionState = state
                let installer = TapInstaller()
                var cancellationCount = 0
                var failureMessages: [String] = []
                let fixture = makeFixture(installer: installer) { view in
                    view.onCapture = { _ in }
                    view.onMediaCapture = { _ in }
                    view.onFailure = { failureMessages.append($0) }
                    view.onRecordingCancelled = { cancellationCount += 1 }
                }
                defer { release(fixture) }
                let expected = ShortcutRecordingPermission.message(for: missing)
                check(ShortcutRecordingPermission.missing(from: state) == missing,
                      "permission preflight classifies the missing keyboard permission")
                check(failureMessages == [expected],
                      "missing keyboard permissions report the actionable permission message")
                check(installer.taps.isEmpty, "missing keyboard permissions create no event tap")
                check(cancellationCount == 1, "missing keyboard permissions leave the recording session")
                check(!KeyboardCaptureNSView.isFocusedRecordingActive,
                      "missing keyboard permissions never report an active focused recorder")
                check(!fixture.1.recordFixture(NSEvent(cgEvent: keyEvent(.keyDown, 4))!),
                      "missing keyboard permissions install no local capture fallback")
                KeyboardCaptureNSView.testRecordingPermissionState = nil
            }
        }
        do {
            // Disabled notifications cancel ownership, never auto-re-enable the
            // same tap, and a new explicit recording uses a new tap generation.
            for disabledType in [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput] {
                let installer = TapInstaller()
                var captured: [RecordedShortcut] = []
                var cancellationCount = 0
                var failureMessages: [String] = []
                let fixture = makeFixture(installer: installer) { view in
                    view.onCapture = { captured.append(.keyboard($0)) }
                    view.onMediaCapture = { captured.append(.media($0)) }
                    view.onFailure = { failureMessages.append($0) }
                    view.onRecordingCancelled = { cancellationCount += 1 }
                }
                defer { release(fixture) }
                let view = fixture.1
                guard let tap1 = installer.taps.last else {
                    check(false, "initial recording installs a tap")
                    continue
                }
                check(tap1.isActive && tap1.enableCount == 1 && KeyboardCaptureNSView.isFocusedRecordingActive,
                      "armed focused recording starts with an active enabled tap")
                check(tap1.deliver(keyEvent(.keyDown, 4)),
                      "initial tap consumes the first owned key edge")
                tap1.triggerDisabled(disabledType)
                check(!tap1.deliver(keyEvent(.keyUp, 4)) && captured.isEmpty,
                      "disabled tap callback stops consuming immediately and commits nothing")
                check(tap1.stopCount == 0 && failureMessages.isEmpty && cancellationCount == 0,
                      "disabled cleanup and callbacks defer outside the tap callback")
                pump()
                check(failureMessages.count == 1 && cancellationCount == 1,
                      "disabled tap notifies the editor and ends the recording session")
                check(tap1.stopCount == 1 && tap1.enableCount == 1 && !tap1.isActive,
                      "disabled tap is retired without automatic re-enable/retry")
                check(!KeyboardCaptureNSView.isFocusedRecordingActive,
                      "disabled tap is no longer reported active")

                view.requestRecordingFocus(1)
                pump()
                guard let tap2 = installer.taps.last else {
                    check(false, "explicit re-record installs a new tap")
                    continue
                }
                check(tap2 !== tap1 && tap2.generation > tap1.generation && tap2.isActive && tap2.enableCount == 1,
                      "explicit re-record installs a fresh enabled tap generation")
                check(!tap1.deliver(keyEvent(.keyDown, 12)) && !tap1.deliver(keyEvent(.keyUp, 12)),
                      "late callbacks from the retired tap cannot consume the new session")
                check(tap2.deliver(keyEvent(.keyDown, 12)) && tap2.deliver(keyEvent(.keyUp, 12)),
                      "the new generation records through its own tap")
                check(captured.isEmpty, "view completion delivery is asynchronous, not inside the tap callback")
                pump()
                check(captured == [target(12)] && cancellationCount == 1 && failureMessages.count == 1,
                      "re-record commits only the new session target once")
            }
        }
        do {
            // Async completion with an explicit re-record before the main queue
            // delivers: stale completion and old-tap callbacks cannot overwrite it.
            let installer = TapInstaller()
            var captured: [RecordedShortcut] = []
            let fixture = makeFixture(installer: installer) { view in
                view.onCapture = { captured.append(.keyboard($0)) }
                view.onMediaCapture = { captured.append(.media($0)) }
            }
            defer { release(fixture) }
            let view = fixture.1
            guard let tap1 = installer.taps.last else {
                check(false, "generation fixture has tap1")
                return false
            }
            check(tap1.deliver(keyEvent(.keyDown, 0)) && tap1.deliver(keyEvent(.keyUp, 0)),
                  "first session tap consumes a complete key pair")
            check(captured.isEmpty, "first completion waits for asynchronous main delivery")
            view.requestRecordingFocus(1)
            check(!tap1.deliver(keyEvent(.keyDown, 1)) && !tap1.deliver(keyEvent(.keyUp, 1)),
                  "old tap generation cannot capture after explicit re-record")
            pump()
            check(captured.isEmpty, "stale queued completion is discarded after re-record")
            guard let tap2 = installer.taps.last else {
                check(false, "re-record fixture has tap2")
                return false
            }
            check(tap2 !== tap1 && tap2.isActive, "re-record installed active tap2")
            check(tap2.deliver(keyEvent(.keyDown, 2)) && tap2.deliver(keyEvent(.keyUp, 2)),
                  "new session tap consumes its own key pair")
            pump()
            check(captured == [target(2)], "only the new session target is committed after stale completion")
        }
        do {
            // Caps Lock logical toggle drains trailing same-gesture edges through
            // the production view and delivers once after the bounded tail.
            let installer = TapInstaller()
            var captured: [RecordedShortcut] = []
            var cancellationCount = 0
            let fixture = makeFixture(installer: installer) { view in
                view.onCapture = { captured.append(.keyboard($0)) }
                view.onMediaCapture = { captured.append(.media($0)) }
                view.onRecordingCancelled = { cancellationCount += 1 }
            }
            defer { release(fixture) }
            guard let tap = installer.taps.last else {
                check(false, "Caps drain fixture has active tap")
                return false
            }
            let capsFlags = CGEventFlags.maskAlphaShift
            check(tap.deliver(keyEvent(.flagsChanged, 0x39, flags: capsFlags, timestamp: 100)),
                  "Caps logical toggle is owned without leaking")
            check(KeyboardCaptureNSView.isFocusedRecordingActive,
                  "focused recording stays active while Caps drain owns the gesture tail")
            check(tap.deliver(keyEvent(.keyDown, 0x39, flags: capsFlags, timestamp: 200))
                  && tap.deliver(keyEvent(.keyUp, 0x39, flags: capsFlags, timestamp: 300))
                  && tap.deliver(keyEvent(.flagsChanged, 0x39, flags: capsFlags, timestamp: 400)),
                  "Caps trailing keyDown/keyUp/flagsChanged are all consumed by the view tap")
            check(captured.isEmpty && !tap.stopped && cancellationCount == 0,
                  "Caps completion stays buffered while the tap owns the gesture tail")
            let expiryTimestamp = 100 + ShortcutRecordingTransaction.drainTimeout
            check(!tap.deliver(keyEvent(.keyDown, 5, timestamp: expiryTimestamp)),
                  "event at the drain deadline ends the tail and passes through")
            check(!KeyboardCaptureNSView.isFocusedRecordingActive,
                  "completed recording is no longer reported active after drain ends")
            pump()
            check(captured == [target(0x39)] && cancellationCount == 0,
                  "Caps keyboard target is delivered once after its bounded drain")
            check(!tap.deliver(keyEvent(.keyUp, 0x39, flags: capsFlags, timestamp: expiryTimestamp + 1000)),
                  "late Caps residual after drain passes without re-capturing")
            pump()
            check(captured.count == 1, "late Caps residual cannot commit a second time")
        }
        do {
            // The next independent key right after Caps is passed through, not
            // swallowed, and ends the tail so the Caps draft commits promptly.
            let installer = TapInstaller()
            var captured: [RecordedShortcut] = []
            let fixture = makeFixture(installer: installer) { view in
                view.onCapture = { captured.append(.keyboard($0)) }
                view.onMediaCapture = { captured.append(.media($0)) }
            }
            defer { release(fixture) }
            guard let tap = installer.taps.last else {
                check(false, "Caps next-key fixture has active tap")
                return false
            }
            check(tap.deliver(keyEvent(.flagsChanged, 0x39, flags: [.maskAlphaShift], timestamp: 100)),
                  "Caps toggle starts its bounded same-key tail")
            check(!tap.deliver(keyEvent(.keyDown, 4, timestamp: 200)),
                  "next key within the Caps tail is not swallowed")
            check(captured.isEmpty, "Caps target delivery remains asynchronous after tail ends")
            pump(0.04)
            check(captured == [target(0x39)],
                  "Caps target commits promptly on the next key without waiting for the drain timer")
            check(!tap.deliver(keyEvent(.keyUp, 4, timestamp: 300)),
                  "next key release also passes after the recording tail ended")
            pump()
            check(captured.count == 1, "next key cannot commit a second target after Caps")
        }
        do {
            // NX4 system Caps remains a paired media target through the view.
            let installer = TapInstaller()
            var captured: [RecordedShortcut] = []
            let fixture = makeFixture(installer: installer) { view in
                view.onCapture = { captured.append(.keyboard($0)) }
                view.onMediaCapture = { captured.append(.media($0)) }
            }
            defer { release(fixture) }
            guard let tap = installer.taps.last else {
                check(false, "NX4 fixture has active tap")
                return false
            }
            check(tap.deliver(systemEvent(.capsLock, down: true, timestamp: 100)),
                  "NX4 Caps down is consumed")
            check(tap.deliver(systemEvent(.capsLock, down: true, timestamp: 200, isRepeat: true)),
                  "NX4 Caps repeat is consumed")
            check(tap.deliver(systemEvent(.capsLock, down: false, timestamp: 300)),
                  "NX4 Caps up is consumed")
            pump(0.2)
            check(captured == [.media(SystemMediaShortcut(key: .capsLock))],
                  "NX4 Caps completes as its distinct media identity once")
        }
        do {
            // Observed physical sequence through the isolated head tap: NX4
            // Caps down, keyboard Caps flagsChanged toggle, extra metadata
            // system event, with no paired NX up delivered. The toggle must
            // complete the NX4 target, consume every Caps edge, pass the
            // metadata event, and let the next independent key pass once.
            let installer = TapInstaller()
            var captured: [RecordedShortcut] = []
            var failures: [String] = []
            let fixture = makeFixture(installer: installer) { view in
                view.onCapture = { captured.append(.keyboard($0)) }
                view.onMediaCapture = { captured.append(.media($0)) }
                view.onFailure = { failures.append($0) }
            }
            defer { release(fixture) }
            guard let tap = installer.taps.last else {
                check(false, "NX4/flag Caps fixture has active tap")
                return false
            }
            let nxCaps = SystemMediaShortcut(key: .capsLock)
            let metadata = NSEvent.otherEvent(
                with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 737582,
                windowNumber: 0, context: nil, subtype: 211, data1: 0x0, data2: 0
            )!.cgEvent!
            check(tap.deliver(systemEvent(.capsLock, down: true, timestamp: 100)),
                  "isolated NX4 Caps down is consumed")
            check(tap.deliver(keyEvent(.flagsChanged, 0x39, flags: [.maskAlphaShift], timestamp: 200)),
                  "companion Caps flagsChanged toggle is consumed and completes the owned target")
            check(KeyboardCaptureNSView.isFocusedRecordingActive,
                  "focused recording remains active while the trailing Caps tail is drained")
            check(!tap.deliver(metadata), "passive metadata system event passes through unchanged")
            check(tap.deliver(keyEvent(.flagsChanged, 0x39, flags: [], timestamp: 300))
                  && tap.deliver(keyEvent(.keyDown, 0x39, flags: [], timestamp: 310))
                  && tap.deliver(keyEvent(.keyUp, 0x39, flags: [], timestamp: 320)),
                  "trailing Caps keyboard edges remain consumed during the tail")
            check(captured.isEmpty && failures.isEmpty,
                  "Caps target stays buffered without timeout or phantom failure")
            check(!tap.deliver(keyEvent(.keyDown, 4, timestamp: 500)),
                  "next independent key passes once instead of being swallowed")
            pump()
            check(captured == [.media(nxCaps)] && failures.isEmpty,
                  "NX4 Caps target commits promptly when the next key ends the tail")
            check(!tap.deliver(keyEvent(.keyUp, 4, timestamp: 510)) && captured.count == 1,
                  "next key release passes and cannot commit a second target")
        }
        do {
            // Isolated NX4 Caps down with only the metadata event and no
            // flagsChanged/NX up: still delivers once via the bounded tail and
            // never reports the old missing-release timeout.
            let installer = TapInstaller()
            var captured: [RecordedShortcut] = []
            var failures: [String] = []
            let fixture = makeFixture(installer: installer) { view in
                view.onCapture = { captured.append(.keyboard($0)) }
                view.onMediaCapture = { captured.append(.media($0)) }
                view.onFailure = { failures.append($0) }
            }
            defer { release(fixture) }
            guard let tap = installer.taps.last else {
                check(false, "NX4-only Caps fixture has active tap")
                return false
            }
            let metadata = NSEvent.otherEvent(
                with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 737582,
                windowNumber: 0, context: nil, subtype: 211, data1: 0x0, data2: 0
            )!.cgEvent!
            check(tap.deliver(systemEvent(.capsLock, down: true)),
                  "unpaired NX4 Caps down is consumed")
            check(!tap.deliver(metadata), "metadata event is passed without being interpreted")
            pump(0.6)
            check(captured == [.media(SystemMediaShortcut(key: .capsLock))] && failures.isEmpty,
                  "unpaired NX4 Caps commits once through the bounded tail without a timeout failure")
        }
        do {
            // The production main-queue drain timer completes Caps without
            // needing a later event to arrive.
            let installer = TapInstaller()
            var captured: [RecordedShortcut] = []
            let fixture = makeFixture(installer: installer) { view in
                view.onCapture = { captured.append(.keyboard($0)) }
                view.onMediaCapture = { captured.append(.media($0)) }
            }
            defer { release(fixture) }
            guard let tap = installer.taps.last else {
                check(false, "timer drain fixture has active tap")
                return false
            }
            check(tap.deliver(keyEvent(.flagsChanged, 0x39, flags: [.maskAlphaShift])),
                  "Caps toggle starts the timed drain")
            check(captured.isEmpty, "Caps target is buffered until its drain timer expires")
            pump(0.35)
            check(captured == [target(0x39)],
                  "production main-queue drain timer delivers the buffered Caps target once")
        }
        do {
            let installer = TapInstaller()
            var captured: [RecordedShortcut] = []
            let fixture = makeFixture(installer: installer) { view in
                view.onMediaCapture = { captured.append(.media($0)) }
                view.onCapture = { captured.append(.keyboard($0)) }
            }
            defer { release(fixture) }
            guard let tap = installer.taps.last else { return false }
            check(tap.deliver(systemEvent(.capsLock, down: true)), "slow Caps begins on NX4 A")
            pump(0.15)
            check(captured.isEmpty && tap.deliver(keyEvent(.flagsChanged, 0x39, flags: [.maskAlphaShift])),
                  "production timer keeps the tap for a 150 ms toggle")
            pump(0.03)
            check(captured.isEmpty && tap.deliver(systemEvent(.capsLock, down: false)),
                  "the same tap consumes B at 180 ms")
            check(!tap.deliver(keyEvent(.keyDown, 0)), "next A passes immediately after delayed B")
            pump()
            check(captured == [.media(SystemMediaShortcut(key: .capsLock))],
                  "slow B commits once without waiting for the fallback")
            fixture.1.requestRecordingFocus(1)
            guard let rearmed = installer.taps.last else { return false }
            check(rearmed.deliver(keyEvent(.keyDown, 0x39)), "keyboard-only Caps starts bounded capture")
            pump(0.2)
            check(!rearmed.deliver(keyEvent(.keyDown, 4)), "ordinary key passes at 200 ms")
            pump()
            check(captured.last == target(0x39) && captured.count == 2, "keyboard-only Caps commits once")
        }
        do {
            let installer = TapInstaller()
            var captured: [RecordedShortcut] = []
            let fixture = makeFixture(installer: installer) { view in
                view.onMediaCapture = { captured.append(.media($0)) }
                view.onCapture = { captured.append(.keyboard($0)) }
            }
            defer { release(fixture) }
            guard let tap = installer.taps.last else { return false }
            let view = fixture.1
            view.testReceiptTime = 0
            check(tap.deliver(systemEvent(.capsLock, down: true)), "original session owns NX4 A")
            view.testReceiptTime = 10_000_000
            check(tap.deliver(systemEvent(.capsLock, down: false)), "original session owns NX4 B")
            fixture.0.makeFirstResponder(nil)
            view.requestRecordingFocus(1)
            fixture.0.makeFirstResponder(view)
            guard let fresh = installer.taps.last, fresh !== tap else { return false }
            view.testReceiptTime = 20_000_000
            check(fresh.deliver(keyEvent(.flagsChanged, 0x39)), "rearmed tap absorbs stale keyboard toggle")
            view.testReceiptTime = 30_000_000
            check(fresh.deliver(keyEvent(.keyDown, 0)) && fresh.deliver(keyEvent(.keyUp, 0)),
                  "new tap owns the entire A key")
            pump(0.16)
            check(captured == [target(0)], "old timer and delayed Caps cannot replace A")
        }
        do {
            // Blur during the Caps tail cancels ownership and discards the
            // buffered target instead of delivering it later.
            let installer = TapInstaller()
            var captured: [RecordedShortcut] = []
            var cancellationCount = 0
            let fixture = makeFixture(installer: installer) { view in
                view.onCapture = { captured.append(.keyboard($0)) }
                view.onMediaCapture = { captured.append(.media($0)) }
                view.onRecordingCancelled = { cancellationCount += 1 }
            }
            defer { release(fixture) }
            guard let tap = installer.taps.last else {
                check(false, "blur drain fixture has active tap")
                return false
            }
            check(tap.deliver(keyEvent(.flagsChanged, 0x39, flags: [.maskAlphaShift])),
                  "Caps toggle starts ownership before blur")
            fixture.0.makeFirstResponder(nil)
            check(!tap.deliver(keyEvent(.keyDown, 0x39, flags: [.maskAlphaShift])),
                  "blur ends Caps ownership before residual edges")
            pump(0.32)
            check(captured.isEmpty && cancellationCount == 1,
                  "blur during Caps drain cancels without late target delivery")
        }
        do {
            // Missing physical UP is abandoned by the bounded view timeout,
            // reports failure, and cannot commit a phantom target.
            let installer = TapInstaller()
            var captured: [RecordedShortcut] = []
            var cancellationCount = 0
            var failureMessages: [String] = []
            let fixture = makeFixture(installer: installer) { view in
                view.onCapture = { captured.append(.keyboard($0)) }
                view.onMediaCapture = { captured.append(.media($0)) }
                view.onFailure = { failureMessages.append($0) }
                view.onRecordingCancelled = { cancellationCount += 1 }
            }
            defer { release(fixture) }
            guard let tap = installer.taps.last else {
                check(false, "missing UP fixture has active tap")
                return false
            }
            fixture.1.testReceiptTime = 0
            check(tap.deliver(keyEvent(.keyDown, 4, timestamp: 0)),
                  "missing UP starts an owned gesture")
            fixture.1.testReceiptTime = ShortcutRecordingTransaction.gestureTimeout
            check(!tap.deliver(keyEvent(.keyUp, 4, timestamp: ShortcutRecordingTransaction.gestureTimeout)),
                  "deadline-crossing edge ends the gesture before consuming")
            check(tap.stopCount == 0 && failureMessages.isEmpty && cancellationCount == 0,
                  "timeout cleanup and callbacks defer outside the tap callback")
            pump()
            check(captured.isEmpty && failureMessages.count == 1 && cancellationCount == 1,
                  "missing UP times out without inventing a completed target")
            check(tap.stopCount == 1 && !tap.isActive,
                  "missing UP timeout stops the tap and leaves no armed capture")
        }
        do {
            // Detailed diagnostics logging must not read keyboard-only NSEvent
            // properties from NX systemDefined events (would raise SIGABRT).
            let installer = TapInstaller()
            var captured: [RecordedShortcut] = []
            var logs: [String] = []
            let priorDetailed = Log.testDetailedDiagnostics
            let priorObserver = Log.testDetailObserver
            Log.testDetailedDiagnostics = true
            Log.testDetailObserver = { logs.append($0) }
            defer {
                Log.testDetailedDiagnostics = priorDetailed
                Log.testDetailObserver = priorObserver
            }
            let fixture = makeFixture(installer: installer) { view in
                view.onCapture = { captured.append(.keyboard($0)) }
                view.onMediaCapture = { captured.append(.media($0)) }
            }
            defer { release(fixture) }
            guard let tap = installer.taps.last else {
                check(false, "detailed logging fixture has active tap")
                return false
            }
            check(tap.deliver(systemEvent(.capsLock, down: true, timestamp: 100)),
                  "detailed diagnostics logs NX4 Caps without crashing")
            check(tap.deliver(systemEvent(.capsLock, down: false, timestamp: 200)),
                  "detailed diagnostics logs NX4 Caps release without crashing")
            pump(0.2)
            check(captured == [.media(SystemMediaShortcut(key: .capsLock))],
                  "detailed diagnostics does not corrupt NX4 Caps recording")
            let systemLogs = logs.filter { $0.contains("channel=systemDefined") }
            check(!systemLogs.isEmpty
                  && systemLogs.allSatisfy {
                      $0.contains("subtype=8") && $0.contains("data1=0x") && $0.contains("data2=") && !$0.contains(" code=")
                  },
                  "systemDefined detailed logs use subtype/data1/data2, never keyCode")
            fixture.1.requestRecordingFocus(1)
            pump()
            guard let keyTap = installer.taps.last else {
                check(false, "detailed logging keyboard fixture has tap")
                return false
            }
            check(keyTap.deliver(keyEvent(.keyDown, 4, timestamp: 300))
                  && keyTap.deliver(keyEvent(.keyUp, 4, timestamp: 400)),
                  "keyboard events still record with detailed diagnostics enabled")
            pump()
            check(captured == [.media(SystemMediaShortcut(key: .capsLock)), target(4)],
                  "keyboard target records while detailed diagnostics is active")
            check(logs.contains { $0.contains("channel=keyboard") && $0.contains("code=4") && $0.contains("flags=0x") },
                  "keyboard detailed logs retain keyCode and flags fields")
        }
        do {
            // Production callback wrapper and userInfo retain/release lifecycle.
            var delivered: [CGEventType] = []
            var disabled: [CGEventType] = []
            var consume = true
            var box: ShortcutRecordingTapCallbackBox? = ShortcutRecordingTapCallbackBox(
                ShortcutRecordingTapCallbacks(
                    deliver: { type, _ in delivered.append(type); return consume },
                    disabled: { disabled.append($0) }
                )
            )
            weak let weakBox = box
            let pointer = ShortcutRecordingTapCallbackBox.retainContext(box!)
            box = nil
            check(weakBox != nil, "production callback userInfo retains the callback box")
            let key = keyEvent(.keyDown, 4)
            let keyPointer = Unmanaged.passUnretained(key).toOpaque()
            let swallowed = SystemShortcutRecordingTap.eventCallback(
                proxy: nil, type: .keyDown, event: key, context: pointer)
            check(swallowed == nil && delivered == [.keyDown],
                  "production callback wrapper swallows a consumed event")
            consume = false
            let passed = SystemShortcutRecordingTap.eventCallback(
                proxy: nil, type: .keyDown, event: key, context: pointer)
            check(passed?.toOpaque() == keyPointer && delivered == [.keyDown, .keyDown],
                  "production callback wrapper passes a non-consumed event unchanged")
            let disabledPass = SystemShortcutRecordingTap.eventCallback(
                proxy: nil, type: .tapDisabledByTimeout, event: key, context: pointer)
            check(disabled == [.tapDisabledByTimeout] && disabledPass?.toOpaque() == keyPointer,
                  "production callback wrapper routes disabled notifications and passes the event")
            let nilContext = ShortcutRecordingTapCallbackBox.dispatch(type: .keyDown, event: key, context: nil)
            check(nilContext?.toOpaque() == keyPointer && delivered.count == 2,
                  "nil callback context safely passes the event without delivering it")
            ShortcutRecordingTapCallbackBox.releaseContext(pointer)
            check(weakBox == nil, "production callback userInfo is released exactly once")
        }
        FileHandle.standardOutput.write(Data("[SHORTCUT-VIEW] \(checks - failures)/\(checks); production view/tap lifecycle with fixture tap, no event posting\n".utf8))
        return failures == 0
    }
}
#endif
