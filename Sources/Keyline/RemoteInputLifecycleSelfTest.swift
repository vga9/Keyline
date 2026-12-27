#if DEBUG
import AppKit
import CoreGraphics

/// Uses the production scheme router and CGEvent builder, with an in-memory sink.
/// No event tap, HID, BLE, TCC request or actual key posting is started.
@MainActor
enum RemoteInputLifecycleSelfTest {
    static func run() -> Bool {
        var checks = 0, failures = 0
        func check(_ condition: @autoclosure () -> Bool, _ name: String) {
            checks += 1
            if !condition() { failures += 1; FileHandle.standardError.write(Data("[INPUT-TEST] FAIL \(name)\n".utf8)) }
        }
        let suite = "local.keyline.input-test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let priorStore = RemoteSchemeRuntime.store
        let priorProvider = RemoteSchemeRuntime.foregroundBundleProvider
        let priorPermission = RemoteSchemeRuntime.canPostKeyboard
        let priorOutput = RemoteSchemeRuntime.keyboardOutput
        let priorReport = RemoteSchemeRuntime.reportAction
        let priorTiming = RemoteSchemeRuntime.repeatTiming
        RemoteSchemeRuntime.repeatTiming = { (0.04, 0.02) }
        RemoteSchemeRuntime.reportAction = { _ in }
        var events: [CGEvent] = []
        var bundle = "com.apple.Terminal"
        var permission = true
        RemoteSchemeRuntime.keyboardOutput = RemoteKeyboardOutput { events.append($0) }
        RemoteSchemeRuntime.foregroundBundleProvider = { bundle }
        RemoteSchemeRuntime.canPostKeyboard = { permission }
        defer {
            RemoteSchemeRuntime.releaseInputs()
            RemoteSchemeRuntime.store = priorStore
            RemoteSchemeRuntime.foregroundBundleProvider = priorProvider
            RemoteSchemeRuntime.canPostKeyboard = priorPermission
            RemoteSchemeRuntime.keyboardOutput = priorOutput
            RemoteSchemeRuntime.reportAction = priorReport
            RemoteSchemeRuntime.repeatTiming = priorTiming
            defaults.removePersistentDomain(forName: suite)
        }
        // Real launch opens the scheme library before registering startup preferences.
        check(defaults.persistentDomain(forName: suite)?.isEmpty ?? true, "first launch has no old preference data")
        let store = RemoteSchemeStore(defaults: defaults, preferenceDomain: suite)
        AppStorage.preparePreferences(defaults)
        check(!defaults.bool(forKey: AppStorage.keylineAudioEnabledKey)
              && !defaults.bool(forKey: AppStorage.remoteInputEnabledKey)
              && !defaults.bool(forKey: AppStorage.loggingEnabledKey), "empty preferences launch with audio consent, forwarding and logs off")
        let audioIO = FixtureOutputIO()
        let audio = AudioPipe(output: audioIO, endpoint: { $0.endpoint(in: [])?.id },
                              remoteEnabled: defaults.bool(forKey: AppStorage.remoteInputEnabledKey),
                              persistRemoteEnabled: { defaults.set($0, forKey: AppStorage.remoteInputEnabledKey) },
                              diagnosticsEnabled: false)
        check(!audio.isRemoteInputEnabled && !audio.isOutputDeviceAvailable && !audio.setRemoteActive(true)
              && !audio.hasOutputIO && audioIO.starts == 0, "no BlackHole cannot appear available or allocate I/O on first launch")
        let missingCache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("peer.txt")
        check(BLEPeerCache(file: missingCache).load() == nil && !FileManager.default.fileExists(atPath: missingCache.path),
              "absent peer cache is not an error or a requirement")
        let reloaded = RemoteSchemeStore(defaults: defaults, preferenceDomain: suite)
        check(store.error == nil && !store.schemes.isEmpty && reloaded.error == nil && reloaded.schemes == store.schemes,
              "fresh scheme library saves and reloads without an old archive")
        RemoteSchemeRuntime.store = store
        store.onDidChange = { RemoteSchemeRuntime.reconcileBindings() }
        let global = store.global!.id
        let codex = store.schemes.first { $0.preset == .codex }!.id
        let button = RemoteProfiles.buttons(for: .chromecast).first { $0.id == "03" }!
        func bind(_ key: RemoteCustomShortcut) {
            check(store.setBinding(.shortcut(key), button: button.id, remote: .chromecast, scheme: global), "store accepts \(key.label)")
        }
        func edge(_ down: Bool) { RemoteSchemeRuntime.post(button: button, remote: .chromecast, down: down) }
        func code(_ event: CGEvent) -> Int64 { event.getIntegerValueField(.keyboardEventKeycode) }
        check(store.global?.enabled == true, "first install already has an enabled Global scheme")
        permission = false
        edge(true); edge(false)
        check(events.isEmpty, "ungranted keyboard permissions do not fake readiness or output")
        permission = true
        edge(true); edge(false)
        check(events.map(\.type) == [.keyDown, .keyUp] && events.map(code) == [126, 126],
              "default first-install mapping works once permissions are granted, without a loopback driver")
        events.removeAll()
        audio.setRemoteInputEnabled(true)
        check(!audio.setRemoteActive(true) && !audio.isOutputDeviceAvailable && !audio.hasOutputIO && audioIO.starts == 0,
              "explicit audio opt-in without driver still cannot forward or start I/O")
        edge(true); edge(false)
        check(events.map(\.type) == [.keyDown, .keyUp] && events.map(code) == [126, 126],
              "missing driver and failed forwarding still let mapped keys through")
        events.removeAll()
        // An old route flag is not opt-in; an explicit opt-in must survive launch.
        AppStorage.preparePreferences(defaults)
        check(!defaults.bool(forKey: AppStorage.remoteInputEnabledKey), "old input flag does not enable first-run audio")
        defaults.set(true, forKey: AppStorage.keylineAudioEnabledKey)
        AppStorage.preparePreferences(defaults)
        check(defaults.bool(forKey: AppStorage.remoteInputEnabledKey), "explicit upgrade consent survives startup")
        check(store.clear(global), "clear fixture")
        check(store.update(global) { $0.enabled = true }, "enable global fixture")
        bind(ShortcutRecordingSupport.make(keyCode: 36, flags: .maskCommand))
        edge(true)
        check(events.count == 2 && events[0].type == .flagsChanged && events[1].type == .keyDown, "Cmd Return remains held, not an instant tap")
        edge(true)
        check(events.count == 2, "duplicate down ignored")
        bundle = "com.apple.Safari"
        edge(false)
        check(events.count == 4 && code(events[2]) == 36 && events[2].type == .keyUp, "foreground switch releases original key")
        check(events.last?.type == .flagsChanged && events.last?.flags.contains(.maskCommand) == false, "modifier released last")
        check(events.allSatisfy { $0.getIntegerValueField(.eventSourceUserData) == SyntheticInputEvent.marker }, "every edge marked synthetic")

        // Application changes cancel output, but do not invent a physical UP.
        // Even switching back must not replay the still-held physical button.
        events.removeAll()
        edge(true)
        check(events.count == 2, "foreground cancellation fixture holds Cmd Return")
        bundle = "com.apple.Terminal"
        RemoteSchemeRuntime.foregroundDidChange()
        check(events.count == 4 && events[2].type == .keyUp && code(events[2]) == 36,
              "external-to-external focus change immediately releases original key")
        check(events.last?.type == .flagsChanged && events.last?.flags.contains(.maskCommand) == false,
              "external focus change immediately releases original modifier")
        let canceledCount = events.count
        RunLoop.current.run(until: Date().addingTimeInterval(0.12))
        check(events.count == canceledCount, "foreground cancellation stops scheduled repeat")
        edge(true)
        bundle = "com.apple.Safari"
        RemoteSchemeRuntime.foregroundDidChange()
        edge(true)
        check(events.count == canceledCount, "duplicate down and returning focus cannot revive a canceled hold")
        edge(false)
        check(events.count == canceledCount, "real physical UP consumes canceled hold without duplicate release")
        edge(true); edge(false)
        check(events.count == canceledCount + 4, "fresh physical press acquires mapping after focus cancellation")

        // Missing current repository must fail closed, not execute old preferences.
        let oldRuntimeStore = RemoteSchemeRuntime.store
        RemoteSchemeRuntime.store = nil
        events.removeAll(); edge(true); edge(false)
        check(events.isEmpty, "missing scheme repository has no legacy action fallback")
        RemoteSchemeRuntime.store = oldRuntimeStore

        events.removeAll()
        bind(ShortcutRecordingSupport.make(keyCode: 0, flags: []))
        edge(true)
        check(events.count == 1 && code(events[0]) == 0, "plain letter is supported")
        check(store.update(global) { $0.name = "Fixture Global" }, "rename fixture")
        check(events.count == 1, "title edit does not interrupt held key")
        bind(ShortcutRecordingSupport.make(keyCode: 49, flags: []))
        check(events.count == 2 && events[1].type == .keyUp && code(events[1]) == 0, "binding change releases old letter")
        edge(true)
        check(events.count == 2, "new binding cannot enter a canceled hold")
        edge(false); edge(true); edge(false)
        check(events.count == 4 && code(events[2]) == 49 && code(events[3]) == 49, "next press uses Space")

        events.removeAll()
        check(store.update(global) { $0.enabled = false }, "disable global fixture")
        check(store.update(codex) { $0.enabled = true }, "enable explicit app mapping fixture")
        edge(true)
        bundle = "com.openai.codex"
        edge(true); edge(false)
        check(events.isEmpty, "unmatched down cannot acquire an app binding midway")
        check(store.setBinding(.shortcut(ShortcutRecordingSupport.make(keyCode: 36, flags: [])), button: button.id, remote: .chromecast, scheme: codex), "app-specific Return accepted")
        edge(true); edge(false)
        check(events.count == 2 && events[0].type == .keyDown && events[1].type == .keyUp, "Codex uses ordinary app resolution without purpose or signature policy")
        events.removeAll()
        check(store.update(codex) { $0.enabled = false }, "disable app fixture")
        edge(true); edge(false)
        check(events.isEmpty, "no enabled scheme produces no fallback events")

        check(store.update(global) { $0.enabled = true }, "re-enable global")
        check(store.setBinding(.media(SystemMediaShortcut(key: .volumeUp)), button: button.id, remote: .chromecast, scheme: global), "bind volume")
        edge(true)
        check(events.count == 1 && NSEvent(cgEvent: events[0])?.data1 == (0xA << 8), "media down uses consumer namespace")
        edge(false)
        check(events.count == 2 && NSEvent(cgEvent: events[1])?.data1 == (0xB << 8), "media up waits for physical release")
        events.removeAll()
        check(store.setBinding(.media(SystemMediaShortcut(key: .mute)), button: button.id, remote: .chromecast, scheme: global), "media fixture")
        edge(true)
        check(events.count == 1, "media uses owned hold lifecycle")
        edge(false)
        check(events.count == 2, "media releases once")

        // A single keyboard Caps press owns no Quartz output. Exercise the
        // production mapping router, including failed native requests.
        events.removeAll()
        var nativeLock: Bool? = false
        var nativeReady = true
        var nativeStatus: Int32 = 0
        var physicalFlags: CGEventFlags = []
        var requests: [Bool] = []
        var reports: [String] = []
        RemoteSchemeRuntime.reportAction = { reports.append($0) }
        RemoteSchemeRuntime.keyboardOutput = RemoteKeyboardOutput(
            capsLockState: { nativeLock }, prepareCapsLock: { nativeReady },
            setCapsLockState: { locked in
                requests.append(locked)
                if nativeStatus == 0 { nativeLock = locked }
                return nativeStatus
            }, hostFlags: { physicalFlags }) { events.append($0) }
        let listCaps = ShortcutInputCatalog.entry(for: .keyboard(0x39))!.shortcut
        var capsRecorder = ShortcutCaptureState()
        let recordedCaps = capsRecorder.flagsChanged(keyCode: 0x39, flags: .maskAlphaShift)!
        check(listCaps == .keyboard(recordedCaps), "list and flagsChanged capture choose the same standalone target")
        bind(RemoteCustomShortcut(keyCode: 0x39, flags: 0, label: "Old Caps"))
        edge(true); edge(true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.12))
        check(requests == [true] && events.isEmpty, "old Caps toggles once over duplicate downs and repeat timer window")
        bundle = "com.apple.Terminal"
        RemoteSchemeRuntime.foregroundDidChange()
        edge(true); edge(false)
        check(requests == [true] && events.isEmpty, "focus cancellation and physical UP issue neither lock request nor Quartz edge")
        nativeLock = false // An external action changed native state between remote presses.
        edge(true); edge(false)
        edge(true); edge(false)
        check(requests == [true, true, false], "each independent down negates a fresh native lock reading")
        nativeStatus = -536870207
        edge(true); edge(true); edge(false)
        check(requests == [true, true, false, true] && nativeLock == false && events.isEmpty
            && reports.last?.contains(String(nativeStatus)) == true, "native rejection is visible, without retry, fallback or cached transition")
        nativeStatus = 0
        bind(recordedCaps)
        edge(true); edge(false)
        check(requests.last == true && requests.count == 5, "fresh down after failure can retry using the actual recorded target")
        let requestCount = requests.count
        nativeReady = false
        edge(true); edge(false)
        check(reports.last?.contains("连接不可用") == true, "native preparation failure is visible")
        nativeReady = true
        nativeLock = nil
        edge(true); edge(false)
        check(reports.last?.contains("无法读取") == true, "unreadable native state does not guess a transition")
        nativeLock = false
        for modifier in [KeyboardModifier.leftShift, .rightShift, .function] {
            physicalFlags = modifier.flag.union(modifier.sideFlag)
            edge(true)
            physicalFlags = []
            edge(true); edge(false)
            check(reports.last?.contains("松开修饰键") == true, "held \(modifier) cannot become a standalone Caps request midway")
        }
        bundle = ProductIdentity.bundleIdentifier
        edge(true); edge(false)
        bundle = "com.apple.Terminal"
        permission = false
        edge(true); permission = true; edge(true); edge(false)
        check(requests.count == requestCount && events.isEmpty, "Keyline focus and unavailable accessibility suppress the entire Caps gesture")
        let other = RemoteProfiles.buttons(for: .chromecast).first { $0.id != button.id }!
        check(store.setBinding(.shortcut(ShortcutRecordingSupport.make(keyCode: KeyboardModifier.rightShift.keyCode, flags: [])),
            button: other.id, remote: .chromecast, scheme: global), "bind independently owned right Shift")
        RemoteSchemeRuntime.post(button: other, remote: .chromecast, down: true)
        edge(true); edge(false)
        RemoteSchemeRuntime.post(button: other, remote: .chromecast, down: false)
        check(requests.count == requestCount && events.count == 2, "simultaneously owned right Shift blocks the standalone lock request")
        events.removeAll()
        let chordFlags = KeyboardModifier.leftShift.flag.union(KeyboardModifier.leftShift.sideFlag)
            .union(KeyboardModifier.rightShift.sideFlag).union(.maskSecondaryFn)
        let chord = capsRecorder.flagsChanged(keyCode: 0x39, flags: chordFlags)!
        bind(chord)
        edge(true); edge(false)
        let capsEdges = events.filter { code($0) == 0x39 }
        check(requests.count == requestCount && capsEdges.map(\.type) == [.flagsChanged, .flagsChanged]
            && capsEdges.allSatisfy { $0.flags.contains(chordFlags) },
            "recorded Caps chord keeps both sides and Fn on the existing event preparation path")
        events.removeAll()
        check(store.setBinding(.media(SystemMediaShortcut(key: .capsLock)), button: button.id,
            remote: .chromecast, scheme: global), "bind actual NX4")
        edge(true); edge(true); edge(false)
        check(requests.count == requestCount && events.compactMap { NSEvent(cgEvent: $0)?.data1 } == [0x040A00, 0x040B00],
            "NX4 holds and releases its own identity without entering the lock-state adapter")
        RemoteSchemeRuntime.keyboardOutput = RemoteKeyboardOutput { events.append($0) }
        RemoteSchemeRuntime.reportAction = { _ in }

        events.removeAll()
        bind(ShortcutRecordingSupport.make(keyCode: KeyboardModifier.rightCommand.keyCode, flags: []))
        edge(true)
        permission = false
        RemoteSchemeRuntime.releaseInputs(remote: .chromecast)
        check(events.count == 2 && !events[1].flags.contains(.maskCommand), "permission loss releases held modifier")
        events.removeAll()
        edge(true); permission = true; edge(true); edge(false)
        check(events.isEmpty, "permission restoration cannot replay a blocked physical hold")

        check(ShortcutRecordingSupport.isStructurallyValid(RemoteCustomShortcut(keyCode: 0xFFFF, flags: 0, label: "unknown")), "CG UInt16 identity is not limited by the NX name table")
        check(!ShortcutRecordingSupport.isStructurallyValid(RemoteCustomShortcut(keyCode: 0, flags: UInt64.max, label: "invalid")), "unknown flags rejected structurally")
        // Actual production down/hold/up path. Pump the main run loop, never
        // post to macOS: the sink above is still an in-memory event array.
        permission = true
        bundle = "com.apple.Terminal"
        bind(ShortcutRecordingSupport.make(keyCode: 125, flags: []))
        events.removeAll()
        edge(true)
        let repeatWindow = 0.25
        RunLoop.main.run(until: Date().addingTimeInterval(repeatWindow))
        let repeated = events.filter { $0.type == .keyDown && $0.getIntegerValueField(.keyboardEventAutorepeat) == 1 }.count
        check(repeated >= 2, "holding Down must emit multiple repeat downs, observed \(repeated)")
        edge(false)
        let countAfterUp = events.count
        RunLoop.main.run(until: Date().addingTimeInterval(0.10))
        check(events.count == countAfterUp, "release must stop continuous output immediately")

        func pump() { RunLoop.main.run(until: Date().addingTimeInterval(0.15)) }
        events.removeAll()
        edge(true); edge(false); pump()
        check(events.count == 2, "short tap must not schedule delayed ghost repeats")

        bind(ShortcutRecordingSupport.make(keyCode: 124, flags: [.maskCommand, .maskAlternate]))
        events.removeAll(); edge(true); pump()
        let comboRepeats = events.filter { $0.getIntegerValueField(.keyboardEventAutorepeat) == 1 }
        check(comboRepeats.count >= 2 && comboRepeats.allSatisfy { code($0) == 124 && $0.flags.contains([.maskCommand, .maskAlternate]) }, "page-switch chord repeats only main key with held modifiers")
        check(events.filter { $0.type == .flagsChanged }.count == 2, "repeat must not re-press modifiers")
        bundle = "com.apple.Safari"; pump()
        let countAfterFocusChange = events.count
        bundle = "com.apple.Terminal"; pump()
        check(events.count == countAfterFocusChange, "foreground change ends repeat; returning does not replay hold")
        edge(false)
        check(events.suffix(3).map(\.type) == [.keyUp, .flagsChanged, .flagsChanged], "combo releases once in reverse order")

        events.removeAll(); edge(true); pump()
        bind(ShortcutRecordingSupport.make(keyCode: 125, flags: []))
        let countAfterChange = events.count; pump()
        check(events.count == countAfterChange, "rebinding stops scheduled repeats and does not start new binding")
        edge(false)
        events.removeAll(); edge(true); pump()
        RemoteSchemeRuntime.releaseInputs(remote: .chromecast)
        let countAfterDisconnect = events.count; pump()
        check(events.count == countAfterDisconnect && events.last?.type == .keyUp, "disconnect cancels timer and releases held key")

        events.removeAll(); edge(true); pump()
        permission = false; pump()
        let countWithoutPermission = events.count
        permission = true; pump()
        check(events.count == countWithoutPermission, "permission restoration does not resume repeat without a fresh down")
        edge(false)
        check(store.setBinding(.media(SystemMediaShortcut(key: .volumeDown)), button: button.id, remote: .chromecast, scheme: global), "volume repeat fixture")
        events.removeAll(); edge(true); pump(); edge(false)
        let consumerRepeats = events.compactMap { NSEvent(cgEvent: $0) }.filter { ($0.data1 & 1) == 1 }
        check(consumerRepeats.count >= 2 && consumerRepeats.allSatisfy { ($0.data1 >> 16) == 1 && (($0.data1 >> 8) & 0xFF) == 0xA }, "volume repeat retains consumer code and repeat bit")
        let countAfterMediaUp = events.count; pump()
        check(events.count == countAfterMediaUp, "media release cancels repeat")
        check(events.allSatisfy { $0.timestamp > 0 } && zip(events, events.dropFirst()).allSatisfy { $0.timestamp <= $1.timestamp }, "media edges carry fresh monotonic timestamps")
        let choices = ShortcutChoiceGroup.groups().flatMap(\.choices)
        check(choices.allSatisfy { choice in
            switch choice {
            case let .keyboard(key): return RemoteKeyboardOutput.outputs(for: key) != nil
            case let .media(key): return RemoteKeyboardOutput.outputs(for: key) != nil
            }
        }, "every alternate picker choice has a supported output construction")
        check(store.setBinding(.media(SystemMediaShortcut(key: .mute)), button: button.id, remote: .chromecast, scheme: global), "mute fixture")
        events.removeAll(); edge(true); pump(); edge(false)
        check(events.count == 2, "native toggle media controls must not oscillate while held")
        bind(ShortcutRecordingSupport.make(keyCode: KeyboardModifier.leftCommand.keyCode, flags: []))
        events.removeAll(); edge(true); pump(); edge(false)
        check(events.count == 2 && events.allSatisfy { $0.type == .flagsChanged }, "standalone modifier holds without repeated flagsChanged events")

        let voiceButton = RemoteProfiles.chromecastButtons.first { $0.id == "voice" }!
        let fn = ShortcutRecordingSupport.make(keyCode: 63, flags: [])
        var recorder = ShortcutCaptureState()
        check(recorder.flagsChanged(keyCode: 63, flags: .maskSecondaryFn) == nil, "first Fn down waits for release during recording")
        check(recorder.flagsChanged(keyCode: 63, flags: []) == fn, "first Fn release records exact supported modifier")
        check(store.setBinding(.shortcut(fn), button: "voice", remote: .chromecast, scheme: global), "first recorded Fn saves without an IME policy")
        events.removeAll()
        RemoteSchemeRuntime.post(button: voiceButton, remote: .chromecast, down: true)
        pump()
        RemoteSchemeRuntime.post(button: voiceButton, remote: .chromecast, down: false)
        check(events.count == 2 && events.allSatisfy { $0.type == .flagsChanged && code($0) == 63 }, "microphone Fn faithfully holds one down/up, no IME toggles")
        check(events.first?.flags.contains(.maskSecondaryFn) == true && events.last?.flags.contains(.maskSecondaryFn) == false, "Fn down/up flags balanced")
        for flags: CGEventFlags in [.maskControl, [.maskControl, .maskShift]] {
            let tab = ShortcutRecordingSupport.make(keyCode: 48, flags: flags)
            check(store.setBinding(.shortcut(tab), button: "0E", remote: .chromecast, scheme: global), "Tab combination saves")
            let tabButton = RemoteProfiles.chromecastButtons.first { $0.id == "0E" }!
            events.removeAll()
            RemoteSchemeRuntime.post(button: tabButton, remote: .chromecast, down: true)
            RemoteSchemeRuntime.post(button: tabButton, remote: .chromecast, down: false)
            let downs = events.filter { $0.type == .keyDown && code($0) == 48 }
            check(downs.count == 1 && downs[0].flags.intersection(KeyboardModifier.semanticFlags) == flags, "Tab pair emits exact Ctrl/Shift flags")
            check(events.last?.flags.intersection(SystemMediaShortcut.supportedFlags).isEmpty == true, "Tab modifiers fully released")
        }

        RemoteSchemeRuntime.releaseInputs(); events.removeAll()
        _ = store.update(global) { $0.enabled = true }
        bind(ShortcutRecordingSupport.make(keyCode: 36, flags: .maskCommand))
        bundle = Bundle.main.bundleIdentifier ?? ProductIdentity.bundleIdentifier
        edge(true); edge(false)
        check(events.isEmpty, "Keyline foreground suppresses global mapped output")
        check(RemoteSchemeRuntime.binding(remote: .chromecast, button: button.id) == .disabled, "Keyline binding lookup is disabled, not an implicit global fallback")
        bundle = "com.apple.Terminal"
        edge(true); edge(false)
        check(events.count == 4, "leaving Keyline restores configured mapping")
        events.removeAll(); edge(true)
        check(!events.isEmpty, "external application begins a held shortcut")
        bundle = Bundle.main.bundleIdentifier ?? ProductIdentity.bundleIdentifier
        RemoteSchemeRuntime.foregroundDidChange()
        let afterFocus = events.count
        check(events.last?.type == .flagsChanged && events.last?.flags.contains(.maskCommand) == false, "entering Keyline releases held modifiers immediately")
        edge(false)
        check(events.count == afterFocus, "physical release after self-suspension does not duplicate release")
        FileHandle.standardOutput.write(Data("[INPUT-TEST] \(checks - failures)/\(checks); production router, in-memory event sink; no hardware acceptance claimed\n".utf8))
        return failures == 0
    }
}
#endif
