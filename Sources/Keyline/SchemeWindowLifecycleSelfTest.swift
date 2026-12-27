#if DEBUG || RECORDING_VALIDATION
import AppKit
import CoreGraphics
import SwiftUI

/// Exercises the native workbench window and the production runtime connection,
/// without constructing the app delegate (which starts CoreBluetooth on init).
@MainActor
enum SchemeWindowLifecycleSelfTest {
    private final class RecordingFixtureWindow: NSWindow {
        // Exercise focus gating without actually becoming the user's key window.
        override var isKeyWindow: Bool { true }
    }

    static func run() -> Bool {
        var checks = 0, failures = 0
        func check(_ condition: @autoclosure () -> Bool, _ name: String) {
            checks += 1
            if !condition() {
                failures += 1
                FileHandle.standardError.write(Data("[SCHEME-WINDOW] FAIL \(name)\n".utf8))
            }
        }
        _ = NSApplication.shared
        let suite = "local.keyline.scheme-window.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RemoteSchemeStore(defaults: defaults)
        let priorStore = RemoteSchemeRuntime.store
        let priorForeground = RemoteSchemeRuntime.foregroundBundleProvider
        let priorPermission = RemoteSchemeRuntime.canPostKeyboard
        let priorOutput = RemoteSchemeRuntime.keyboardOutput
        let priorReport = RemoteSchemeRuntime.reportAction
        var events: [CGEvent] = []
        RemoteSchemeRuntime.foregroundBundleProvider = { "example.editor" }
        RemoteSchemeRuntime.canPostKeyboard = { true }
        RemoteSchemeRuntime.keyboardOutput = RemoteKeyboardOutput { events.append($0) }
        RemoteSchemeRuntime.reportAction = { _ in }
        defer {
            RemoteSchemeRuntime.releaseInputs()
            RemoteSchemeRuntime.store = priorStore
            RemoteSchemeRuntime.foregroundBundleProvider = priorForeground
            RemoteSchemeRuntime.canPostKeyboard = priorPermission
            RemoteSchemeRuntime.keyboardOutput = priorOutput
            RemoteSchemeRuntime.reportAction = priorReport
        }
        guard let global = store.global?.id,
              let button = RemoteProfiles.buttons(for: .chromecast).first(where: { $0.id == "03" }) else {
            check(false, "fixture scheme and button exist")
            return false
        }
        check(store.update(global) { $0.enabled = false }, "begin with a disabled fixture scheme")
        var refreshes = 0
        AppController.connectSchemeRuntime(to: store) { refreshes += 1 }
        check(store.update(global) { $0.enabled = true }, "enable fixture scheme")
        let first = ShortcutRecordingSupport.make(keyCode: 0, flags: [])
        let second = ShortcutRecordingSupport.make(keyCode: 1, flags: [])
        let controller = DebugWindowController(store: store)
        guard let window = controller.window,
              let host = window.contentView as? NSHostingView<RemoteWorkspaceView> else {
            check(false, "real controller hosts the native workbench")
            return false
        }
        window.alphaValue = 0 // Order the fixture window without taking focus or presenting visible UI.
        defer { window.close() }
        window.orderFrontRegardless()
        check(window.isVisible, "workbench is ordered in")
        check(host.rootView.store === store && RemoteSchemeRuntime.store === store,
              "workbench and runtime share the application-owned instance")
        check(host.rootView.store.setBinding(.shortcut(first), button: button.id, remote: .chromecast, scheme: global),
              "edit through the hosted workbench store")
        check(refreshes == 2 && RemoteSchemeRuntime.binding(remote: .chromecast, button: button.id) == .shortcut(first),
              "the runtime resolves the edit immediately; exactly one refresh per mutation")
        let revision = store.revision
        window.close()
        check(!window.isVisible, "native workbench closes")
        check(RemoteSchemeRuntime.store === store && RemoteSchemeRuntime.revision == revision && refreshes == 2,
              "closing does not detach, reload or refresh the running configuration")
        RemoteSchemeRuntime.post(button: button, remote: .chromecast, down: true)
        check(events.map(\.type) == [.keyDown] && events.first?.getIntegerValueField(.keyboardEventKeycode) == 0,
              "the closed workbench does not stop mapped input")
        window.orderFrontRegardless()
        check(window.isVisible && (window.contentView as? NSHostingView<RemoteWorkspaceView>)?.rootView.store === store,
              "reopened native workbench still hosts the same store")
        check(RemoteSchemeRuntime.revision == revision && refreshes == 2 && events.map(\.type) == [.keyDown],
              "reopening does not rewrite configuration or synthesize a release")
        check(host.rootView.store.setBinding(.shortcut(second), button: button.id, remote: .chromecast, scheme: global),
              "edit through the reopened workbench")
        check(refreshes == 3 && events.map(\.type) == [.keyDown, .keyUp] && events.last?.getIntegerValueField(.keyboardEventKeycode) == 0,
              "edit reconciles the held old binding exactly once")
        RemoteSchemeRuntime.post(button: button, remote: .chromecast, down: false)
        check(events.count == 2, "physical up does not release the old mapping twice")
        RemoteSchemeRuntime.post(button: button, remote: .chromecast, down: true)
        RemoteSchemeRuntime.post(button: button, remote: .chromecast, down: false)
        check(events.map(\.type) == [.keyDown, .keyUp, .keyDown, .keyUp] &&
              events.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [0, 0, 1, 1],
              "the next press and release use the newly edited binding")
        if let copy = store.duplicate(global) {
            check(store.setBinding(.shortcut(first), button: button.id, remote: .chromecast, scheme: copy),
                  "prepare and edit a standby default in the hosted store")
            RemoteSchemeRuntime.post(button: button, remote: .chromecast, down: true)
            let beforeSwitch = events.count
            check(events.last?.type == .keyDown && events.last?.getIntegerValueField(.keyboardEventKeycode) == 1,
                  "editing a standby default leaves the old route in use")
            check(store.update(copy) { $0.enabled = true }, "switch defaults through the hosted store")
            check(events.count == beforeSwitch + 1 && events.last?.type == .keyUp &&
                  events.last?.getIntegerValueField(.keyboardEventKeycode) == 1,
                  "switch releases the held old binding through the production callback")
            RemoteSchemeRuntime.post(button: button, remote: .chromecast, down: false)
            check(events.count == beforeSwitch + 1 && RemoteSchemeRuntime.binding(remote: .chromecast, button: button.id) == .shortcut(first),
                  "the old up is absorbed and the next lookup uses the new default")
        } else { check(false, "create the standby default") }
        do {
            let fixture = RecordingFixtureWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 180),
                                                 styleMask: [.titled], backing: .buffered, defer: false)
            fixture.isReleasedWhenClosed = false
            fixture.alphaValue = 0
            fixture.orderFrontRegardless()
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            defer { fixture.close() }
            var submissions: [String?] = []
            var keyboardCompletions = 0
            func startRename(_ name: String = "Original") -> (NSTextField, InlineSchemeNameField.Editor) {
                let field = NSTextField(string: name)
                field.frame = NSRect(x: 16, y: 100, width: 180, height: 26)
                fixture.contentView?.addSubview(field)
                let editor = InlineSchemeNameField.Editor { submissions.append($0) }
                editor.onKeyboardFinish = { keyboardCompletions += 1 }
                field.delegate = editor
                editor.start(field)
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
                return (field, editor)
            }
            func click(at point: NSPoint, field: NSTextField, editor: InlineSchemeNameField.Editor) {
                let event = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                                               timestamp: 0, windowNumber: fixture.windowNumber,
                                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                editor.handleClick(event, in: field)
            }
            let (blurField, blurEditor) = startRename()
            check(blurField.currentEditor()?.selectedRange.location == "Original".utf16.count,
                  "inline rename starts with a visible input caret at the end")
            blurField.currentEditor()?.string = "  Click away  "
            click(at: blurField.convert(NSPoint(x: 9, y: 9), to: nil), field: blurField, editor: blurEditor)
            check(submissions.isEmpty, "clicking inside the name field keeps editing")
            click(at: blurField.convert(NSPoint(x: 300, y: -50), to: nil), field: blurField, editor: blurEditor)
            check(submissions.count == 1 && submissions[0] == "Click away", "clicking outside saves the live trimmed draft")
            check(keyboardCompletions == 0, "click-away save leaves focus with the clicked destination")
            blurField.removeFromSuperview()
            let (escapeField, escapeEditor) = startRename()
            if let nativeEditor = escapeField.currentEditor() as? NSTextView {
                nativeEditor.string = "Discard me"
                _ = escapeEditor.control(escapeField, textView: nativeEditor, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
            }
            check(submissions.count == 2 && submissions[1] == nil, "Escape discards the draft without saving")
            check(keyboardCompletions == 1, "Escape requests focus restoration")
            escapeField.removeFromSuperview()
            let (returnField, returnEditor) = startRename()
            if let nativeEditor = returnField.currentEditor() as? NSTextView {
                nativeEditor.string = "Save with Return"
                _ = returnEditor.control(returnField, textView: nativeEditor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
            }
            check(submissions.count == 3 && submissions[2] == "Save with Return", "Return saves the live draft")
            check(keyboardCompletions == 2, "Return restores focus once after saving")
            returnField.removeFromSuperview()
            let suffix = " Copy 1"
            let fullTitle = String(repeating: "旧", count: RemoteScheme.maximumNameLength - suffix.count) + suffix
            let (legacyField, legacyEditor) = startRename(fullTitle)
            if let nativeEditor = legacyField.currentEditor() as? NSTextView {
                let changed = "新" + fullTitle.dropFirst()
                nativeEditor.string = changed
                legacyEditor.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: legacyField))
                check(nativeEditor.string == changed, "editing the first character preserves the entire 80-character name and suffix")
                _ = legacyEditor.control(legacyField, textView: nativeEditor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
                check(submissions.count == 4 && submissions[3] == changed, "Return saves all 80 characters")
            } else { check(false, "80-character fixture has a native editor") }
            legacyField.removeFromSuperview()
            let (pasteField, pasteEditor) = startRename()
            pasteEditor.save = { name in store.update(global) { $0.name = name } }
            if let nativeEditor = pasteField.currentEditor() as? NSTextView {
                let overlong = String(repeating: "👩🏻‍💻", count: RemoteScheme.maximumNameLength + 1)
                nativeEditor.string = overlong
                pasteEditor.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: pasteField))
                _ = pasteEditor.control(pasteField, textView: nativeEditor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
                check(submissions.count == 4 && pasteField.currentEditor() === nativeEditor && nativeEditor.string == overlong &&
                      store.error == "方案名称需要 1–80 个字符", "overlong paste retains draft and focus and reports the storage limit")
                let corrected = String(overlong.dropLast())
                nativeEditor.string = corrected
                _ = pasteEditor.control(pasteField, textView: nativeEditor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
                check(submissions.count == 5 && submissions[4] == corrected, "corrected paste saves every composed character")
            } else { check(false, "long-paste fixture has a native editor") }
            pasteField.removeFromSuperview()
            let (retryField, retryEditor) = startRename()
            let priorSubmissions = submissions.count
            retryEditor.save = { !$0.isEmpty && $0 != "Duplicate" }
            if let nativeEditor = retryField.currentEditor() as? NSTextView {
                for invalid in ["Duplicate", " "] {
                    nativeEditor.string = invalid
                    _ = retryEditor.control(retryField, textView: nativeEditor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
                    check(submissions.count == priorSubmissions && retryField.currentEditor() === nativeEditor &&
                          nativeEditor.string == invalid, "rejected Return keeps the same focused draft")
                }
                nativeEditor.string = "Valid edit"
                _ = retryEditor.control(retryField, textView: nativeEditor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
                check(submissions.count == priorSubmissions + 1 && submissions.last == "Valid edit",
                      "valid correction completes the original edit once")
                submissions.removeLast()
            } else { check(false, "retry fixture has a native field editor") }
            retryField.removeFromSuperview()
            let delayed = InlineSchemeNameField.NativeField(string: "Delayed sidebar row")
            delayed.frame = NSRect(x: 16, y: 100, width: 180, height: 26)
            let delayedEditor = InlineSchemeNameField.Editor { submissions.append($0) }
            delayed.delegate = delayedEditor
            delayedEditor.start(delayed)
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            check(delayed.currentEditor() == nil, "an unattached list row does not take keyboard focus")
            fixture.contentView?.addSubview(delayed)
            RunLoop.current.run(until: Date().addingTimeInterval(0.04))
            check(delayed.currentEditor() != nil, "a row attached after the rename command acquires the field editor")
            click(at: delayed.convert(NSPoint(x: 300, y: -50), to: nil), field: delayed, editor: delayedEditor)
            check(submissions.count == 6 && submissions[5] == nil, "clicking away from a delayed row restores navigation")
            delayed.removeFromSuperview()
            func nameField(in view: NSView) -> NSTextField? {
                if let field = view as? NSTextField { return field }
                for child in view.subviews {
                    if let field = nameField(in: child) { return field }
                }
                return nil
            }
            for management in [false, true] {
                guard let scheme = store.scheme(global) else { break }
                let updated = management ? "Renamed from management" : "Renamed from sidebar"
                let row = NSHostingView(rootView: SchemeListRow(scheme: scheme, editSession: SchemeRenameSession(schemeID: scheme.id), showsEnabledLabel: management,
                                                               onOpen: { check(false, "editing must not open the scheme") },
                                                               onCommit: { value in
                    if let value { _ = store.update(scheme.id) { $0.name = value } }
                }))
                row.frame = NSRect(x: 0, y: 0, width: 215, height: 48)
                fixture.contentView?.addSubview(row)
                row.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.04))
                let idleRow = NSHostingView(rootView: SchemeListRow(scheme: scheme, editSession: nil,
                                                                   showsEnabledLabel: management, onOpen: {}, onCommit: { _ in }))
                idleRow.frame = row.frame
                idleRow.layoutSubtreeIfNeeded()
                check(abs(idleRow.fittingSize.height - row.fittingSize.height) < 0.5,
                      "inline edit keeps the idle scheme row height")
                if let field = nameField(in: row), let nativeEditor = field.currentEditor() as? NSTextView,
                   let delegate = field.delegate as? InlineSchemeNameField.Editor {
                    check(field.frame.width > 0 && field.frame.width < 215, "list edit field stays inside its row")
                    nativeEditor.string = updated
                    _ = delegate.control(field, textView: nativeEditor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
                    check(store.scheme(global)?.name == updated && store.scheme(global)?.bindings == scheme.bindings,
                          "inline list edit renames the same scheme without touching bindings")
                } else { check(false, "inline list row hands focus to the native editor") }
                row.removeFromSuperview()
            }
        }
        do {
            // Host the actual binding editor and invoke its Button action
            // without taking key-window focus, posting clicks or installing a
            // real Mach-port tap. Production view/tap callbacks still run.
            let priorInstaller = KeyboardCaptureNSView.testTapInstaller
            var fixtureTaps: [RecordingFixtureTap] = []
            KeyboardCaptureNSView.testTapInstaller = { generation, callbacks in
                let tap = RecordingFixtureTap(generation: generation, callbacks: callbacks)
                fixtureTaps.append(tap)
                return tap
            }
            defer { KeyboardCaptureNSView.testTapInstaller = priorInstaller }
            let fixture = RecordingFixtureWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 440),
                                   styleMask: [.titled], backing: .buffered, defer: false)
            fixture.isReleasedWhenClosed = false
            defer { fixture.close() }
            func findRecorder(in view: NSView) -> KeyboardCaptureNSView? {
                if let recorder = view as? KeyboardCaptureNSView { return recorder }
                for child in view.subviews {
                    if let recorder = findRecorder(in: child) { return recorder }
                }
                return nil
            }
            func pumpLayout() {
                for _ in 0..<5 {
                    fixture.contentView?.layoutSubtreeIfNeeded()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                }
            }
            func activeTap() -> RecordingFixtureTap? { fixtureTaps.last(where: { $0.isActive }) }
            var click: (() -> Void)?
            var recorded: [RecordedShortcut] = []
            var save: (() -> Void)?
            let beforeRecording = store.revision
            defer { click = nil; save = nil }
            var editor = SchemeBindingEditor(store: store, schemeID: global, remote: .chromecast, button: button, onClose: {})
            editor.observeSaveAction = { save = $0 }
            editor.observeRecordingButtonAction = { click = $0 }
            editor.observeRecordedShortcut = { recorded.append($0) }
            let host = NSHostingView(rootView: editor.background(Color(nsColor: .windowBackgroundColor)))
            fixture.contentView = host
            pumpLayout()
            guard let click, let initial = findRecorder(in: host), let initialTap = activeTap() else {
                check(false, "hosted binding has the recording Button and active native recorder tap")
                return false
            }
            func snapshot(_ name: String) {
                guard let path = ProcessInfo.processInfo.environment["KEYLINE_RECORDING_EVIDENCE"] else { return }
                host.layoutSubtreeIfNeeded()
                guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                    check(false, "native editor bitmap available")
                    return
                }
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let url = URL(fileURLWithPath: path).appendingPathComponent(name + ".png")
                do { try bitmap.representation(using: .png, properties: [:])?.write(to: url) }
                catch { check(false, "could not save editor screenshot") }
            }
            snapshot("01-armed")
            check(fixture.firstResponder === initial, "initial binding focuses the recorder")
            check(initialTap.isActive && KeyboardCaptureNSView.isFocusedRecordingActive,
                  "focused production recorder installs an active enabled tap")
            click()
            pumpLayout()
            check(findRecorder(in: host) === initial && fixture.firstResponder === initial,
                  "click request preserves the same focused recorder")
            fixture.makeFirstResponder(nil)
            click()
            pumpLayout()
            check(findRecorder(in: host) === initial && fixture.firstResponder === initial,
                  "a new request restores focus without replacing the recorder")

            func event(_ type: CGEventType, _ key: UInt16, _ flags: CGEventFlags = [], stamp: UInt64 = 0) -> NSEvent {
                let raw = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: type != .keyUp)!
                raw.type = type; raw.flags = flags; raw.timestamp = stamp
                return NSEvent(cgEvent: raw)!
            }
            let fn = KeyboardModifier.function.keyCode
            let fnTarget = RecordedShortcut.keyboard(ShortcutRecordingSupport.make(keyCode: fn, flags: []))
            let unknown: UInt16 = 179
            let unknownTarget = RecordedShortcut.keyboard(ShortcutRecordingSupport.make(keyCode: unknown, flags: []))
            guard let fnTap = activeTap() else {
                check(false, "active tap exists for Fn regression")
                return false
            }
            check(fnTap.deliverNSEvent(event(.flagsChanged, fn, [.maskSecondaryFn])) && recorded.isEmpty,
                  "the production recorder has not accepted Fn until it releases")
            check(fnTap.deliverNSEvent(event(.flagsChanged, fn, stamp: 4_000_000)) && recorded.isEmpty,
                  "production Fn release completes but defers editor delivery asynchronously")
            check(!fnTap.deliverNSEvent(event(.keyDown, unknown, stamp: 4_000_000)) && recorded.isEmpty,
                  "the same callback stream cannot overwrite Fn before SwiftUI detaches")
            pumpLayout()
            snapshot("02-fn")
            check(recorded == [fnTarget], "production Fn release commits once to the editor draft")
            check(findRecorder(in: host) == nil, "completed target exits the production recording UI")
            click()
            pumpLayout()
            guard findRecorder(in: host) != nil, let rearmedTap = activeTap() else {
                check(false, "recording Button rearms the production editor after a completed gesture")
                return false
            }
            check(rearmedTap.deliverNSEvent(event(.keyDown, unknown)) && recorded == [fnTarget],
                  "a new 179 DOWN is owned but not yet committed")
            check(rearmedTap.deliverNSEvent(event(.keyUp, unknown)) && recorded == [fnTarget],
                  "a legitimate independent 179 UP waits for asynchronous delivery")
            pumpLayout()
            check(recorded == [fnTarget, unknownTarget],
                  "a legitimate independent 179 is accepted on matching UP")
            click()
            pumpLayout()
            guard let next = findRecorder(in: host), let nextTap = activeTap() else {
                check(false, "third session has a recorder and active tap")
                return false
            }
            check(nextTap.deliverNSEvent(event(.keyDown, 4)), "the next session has an owned pending DOWN")
            fixture.makeFirstResponder(nil)
            fixture.makeFirstResponder(next)
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: fixture)
            check(!nextTap.deliverNSEvent(event(.keyUp, 4)) && recorded == [fnTarget, unknownTarget],
                  "focus loss cancels draining without committing the old key")
            let afterFocusDown = activeTap()?.deliverNSEvent(event(.keyDown, 12)) ?? false
            let afterFocusUp = activeTap()?.deliverNSEvent(event(.keyUp, 12)) ?? false
            check(!afterFocusDown && !afterFocusUp && recorded == [fnTarget, unknownTarget],
                  "regaining key window and first responder never rearms without a click")
            pumpLayout()
            check(findRecorder(in: host) == nil, "losing recording focus exits the recording UI")
            click()
            pumpLayout()
            guard findRecorder(in: host) != nil, let clickedTap = activeTap() else {
                check(false, "click explicitly starts after cancellation")
                return false
            }
            check(clickedTap.deliverNSEvent(event(.keyDown, 1)), "explicit refocus starts again after cancellation")
            fixture.makeFirstResponder(nil)
            click() // The old resignation callback is still queued.
            pumpLayout()
            guard findRecorder(in: host) != nil, let latestTap = activeTap() else {
                check(false, "queued cancellation cannot hide a later explicit click")
                return false
            }
            check(store.revision == beforeRecording, "finishing or abandoning recording only changes the draft")
            guard let oldRecorder = findRecorder(in: host) else { return false }
            oldRecorder.testReceiptTime = 0
            let oldCaps = SystemMediaShortcut(key: .capsLock).makeNSEvent(down: true)!
            check(latestTap.deliverNSEvent(oldCaps), "queued cancellation preserves the new explicit recording")
            fixture.makeFirstResponder(nil)
            pumpLayout()
            click()
            pumpLayout()
            guard let replacement = findRecorder(in: host), let replacementTap = activeTap() else { return false }
            replacement.testReceiptTime = 20_000_000
            check(replacement !== oldRecorder && replacementTap.deliverNSEvent(event(.flagsChanged, 0x39)),
                  "replacement view consumes a cancelled Caps echo")
            check(replacementTap.deliverNSEvent(event(.keyDown, 1)) && replacementTap.deliverNSEvent(event(.keyUp, 1)),
                  "replacement still records the next ordinary key")
            pumpLayout()
            check(recorded.last == .keyboard(second) && recorded.count == 3, "cancelled Caps never overwrites fresh input")
            let caps = SystemMediaShortcut(key: .capsLock)
            // Repeat through a SwiftUI teardown after both NX phases have
            // arrived. The old release must not erase the keyboard echo guard.
            click()
            pumpLayout()
            guard let paired = findRecorder(in: host), let pairTap = activeTap() else { return false }
            paired.testReceiptTime = 0
            check(pairTap.deliverNSEvent(oldCaps), "paired session receives NX4 A")
            paired.testReceiptTime = 10_000_000
            check(pairTap.deliverNSEvent(caps.makeNSEvent(down: false)!), "paired session receives NX4 B")
            fixture.makeFirstResponder(nil)
            pumpLayout()
            click()
            pumpLayout()
            guard let fresh = findRecorder(in: host), let freshTap = activeTap() else { return false }
            fresh.testReceiptTime = 20_000_000
            check(fresh !== paired && freshTap.deliverNSEvent(event(.flagsChanged, 0x39)),
                  "replacement view drains the keyboard echo even after an NX4 pair")
            fresh.testReceiptTime = 30_000_000
            check(freshTap.deliverNSEvent(event(.keyDown, 0)) && freshTap.deliverNSEvent(event(.keyUp, 0)),
                  "replacement records A at 30 ms after paired cancellation")
            pumpLayout()
            check(recorded.last == .keyboard(first) && recorded.count == 4 && store.revision == beforeRecording,
                  "only A reaches the draft after paired cancellation")
            snapshot("02b-paired-rearm-a")
            let cases: [(String, [NSEvent], SchemeBinding)] = [
                ("03-a", [event(.keyDown, 0), event(.keyUp, 0)], .shortcut(first)),
                ("04-fn", [event(.flagsChanged, fn, [.maskSecondaryFn]), event(.flagsChanged, fn)],
                 .shortcut(ShortcutRecordingSupport.make(keyCode: fn, flags: []))),
                ("05-caps", [caps.makeNSEvent(down: true)!, event(.flagsChanged, 0x39)], .media(caps))
            ]
            for (name, edges, expected) in cases {
                click()
                pumpLayout()
                guard let tap = activeTap(), let save else { check(false, "editor rearmed for saving"); return false }
                check(edges.allSatisfy { tap.deliverNSEvent($0) }, "editor owns all edges for \(name)")
                check(!tap.deliverNSEvent(event(.keyDown, 4)), "next key passes after \(name)")
                pumpLayout()
                snapshot(name)
                save()
                let reloaded = RemoteSchemeStore(defaults: defaults)
                check(reloaded.scheme(global)?.binding(button.id, remote: .chromecast) == expected,
                      "editor saves and reloads \(name) in isolated defaults")
            }
            click()
            pumpLayout()
            guard let closingTap = activeTap() else { return false }
            let previous = recorded
            let savedRevision = store.revision
            check(closingTap.deliverNSEvent(event(.keyDown, 1)), "close fixture owns a pending key")
            fixture.close()
            check(!closingTap.deliverNSEvent(event(.keyUp, 1)) && recorded == previous && store.revision == savedRevision,
                  "window close cancels a pending target without finishing or saving")
        }
        do {
            // The hosted editor must leave recording visibly on tap failure,
            // never remain in an apparently armed local-monitor fallback.
            let priorInstaller = KeyboardCaptureNSView.testTapInstaller
            KeyboardCaptureNSView.testTapInstaller = { _, _ in nil }
            defer { KeyboardCaptureNSView.testTapInstaller = priorInstaller }
            let fixture = RecordingFixtureWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 440),
                                   styleMask: [.titled], backing: .buffered, defer: false)
            fixture.isReleasedWhenClosed = false
            defer { fixture.close() }
            func containsRecorder(_ view: NSView) -> Bool {
                if view is KeyboardCaptureNSView { return true }
                return view.subviews.contains(where: containsRecorder)
            }
            func pumpFailure() {
                for _ in 0..<4 {
                    fixture.contentView?.layoutSubtreeIfNeeded()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                }
            }
            var recorded: [RecordedShortcut] = []
            var failures: [String] = []
            var failureDraftKinds: [SchemeBindingDraft.Kind] = []
            check(store.setBinding(.disabled, button: button.id, remote: .chromecast, scheme: global),
                  "prepare disabled binding for unavailable-tap draft restoration")
            let beforeFailure = store.revision
            var click: (() -> Void)?
            var editor = SchemeBindingEditor(store: store, schemeID: global, remote: .chromecast, button: button, onClose: {})
            editor.observeRecordingButtonAction = { click = $0 }
            editor.observeRecordedShortcut = { recorded.append($0) }
            editor.observeRecordingFailure = { failures.append($0) }
            editor.observeRecordingFailureDraft = { failureDraftKinds.append($0) }
            let host = NSHostingView(rootView: editor)
            fixture.contentView = host
            pumpFailure()
            click?()
            pumpFailure()
            check(failures.count == 1 && !failures[0].isEmpty,
                  "editor surfaces the unavailable-tap failure notice")
            check(!containsRecorder(host), "editor exits the recording UI instead of showing an unisolated local fallback")
            check(failureDraftKinds == [.disabled],
                  "unavailable tap restores the previous draft kind instead of leaving a fake custom selection")
            check(recorded.isEmpty && store.revision == beforeFailure,
                  "unavailable tap never changes the draft binding")
        }
        FileHandle.standardOutput.write(Data("[SCHEME-WINDOW] \(checks - failures)/\(checks); native fixture window, isolated defaults, in-memory input only\n".utf8))
        return failures == 0
    }
}
#endif
