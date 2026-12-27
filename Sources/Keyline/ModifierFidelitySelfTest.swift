#if DEBUG
import AppKit
import CoreGraphics
import KeylineInput

/// Production recording, validation, storage and output; in-memory event sink only.
@MainActor
enum ModifierFidelitySelfTest {
    static func run() -> Bool {
        var checks = 0, failures = 0
        func check(_ condition: @autoclosure () -> Bool, _ name: String) {
            checks += 1
            if !condition() { failures += 1; FileHandle.standardError.write(Data("[MODIFIER-TEST] FAIL \(name)\n".utf8)) }
        }
        do {
            // Numeric fixtures are the persisted key/flag identities, independent of
            // the implementation's SDK lookup and reduced output ledger.
            let keys: [(KeyboardModifier, UInt16, UInt64)] = [
                (.leftControl, 0x3B, 0x40001), (.rightControl, 0x3E, 0x42000),
                (.leftOption, 0x3A, 0x80020), (.rightOption, 0x3D, 0x80040),
                (.leftShift, 0x38, 0x20002), (.rightShift, 0x3C, 0x20004),
                (.leftCommand, 0x37, 0x100008), (.rightCommand, 0x36, 0x100010),
                (.function, 0x3F, 0x800000),
            ]
            for (modifier, code, flags) in keys {
                check(KeyboardModifier.from(keyCode: code) == modifier && modifier.keyCode == code
                    && modifier.flag.union(modifier.sideFlag).rawValue == flags, "stored modifier identity: \(modifier)")
            }
            for subset in 0..<(1 << keys.count) {
                var state = KeyboardModifier.HeldFlags()
                var expected: UInt64 = 0
                for (index, key) in keys.enumerated() where subset & (1 << index) != 0 {
                    state.update(key.0, down: true)
                    expected |= key.2
                }
                check(state.eventFlags.rawValue == expected, "all concrete modifier subsets project correctly: \(subset)")
                for (index, key) in keys.enumerated() where subset & (1 << index) != 0 {
                    state.update(key.0, down: false)
                    let remaining = subset & ~(1 << index)
                    let wanted = keys.enumerated().reduce(UInt64(0)) { flags, item in
                        remaining & (1 << item.offset) == 0 ? flags : flags | item.element.2
                    }
                    check(state.eventFlags.rawValue == wanted, "one release preserves siblings and independent families: \(subset)/\(index)")
                    state.update(key.0, down: true)
                }
            }
        }
        do {
            var events: [CGEvent] = []
            let output = RemoteKeyboardOutput(makeKeyboardEvent: { source, code, down in
                code == 0x0B ? nil : CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            }, sink: { events.append($0) })
            let held = HeldInputController<RemoteInputID, RemoteOutput>(dispatch: output.dispatch)
            let stable = RemoteInputID(remote: .chromecast, button: "01")
            let failing = RemoteInputID(remote: .chromecast, button: "02")
            let probe = RemoteInputID(remote: .chromecast, button: "03")
            check(held.press(stable, outputs: [.keyboard(0x38)]), "fixture holds left shift")
            check(!held.press(failing, outputs: [.keyboard(0x3C), .keyboard(0x0B)]) && events.count == 1,
                  "failed multi-output batch emits nothing")
            check(held.press(probe, outputs: [.keyboard(0)]) && events.last?.flags.rawValue == 0x20002,
                  "failed batch never commits tentative right shift")
            check(held.release(probe) && held.release(failing) && held.release(stable) && events.last?.flags.isEmpty == true,
                  "ownership and event flags return to idle")
        }
        do {
            let groups = ShortcutChoiceGroup.groups()
            func has(_ title: String, _ code: UInt16) -> Bool {
                groups.first(where: { $0.title == title })?.choices.contains(.keyboard(ShortcutRecordingSupport.make(keyCode: code, flags: []))) == true
            }
            check(has("常规按键", 0x00), "letter A is discoverable under regular keys")
            check(has("小键盘与特殊键", 0x53), "keypad 1 has an explicit category, not an other-keys catch-all")
        }
        do {
            let groups = ShortcutChoiceGroup.groups()
            let f5 = RecordedShortcut.keyboard(ShortcutRecordingSupport.make(keyCode: 0x60, flags: []))
            let filtered = ShortcutChoiceGroup.filtered(groups, matching: " f5 ")
            check(filtered.flatMap(\.choices) == [f5], "case-insensitive name search finds exactly F5")
            check(ShortcutChoiceGroup.filtered(groups, matching: "no-such-key-xyz").isEmpty, "unmatched search yields an empty list, not a fallback binding")
            check(ShortcutChoiceGroup.filtered(groups, matching: "   ") == groups, "clearing search restores the entire catalog")
            check(ShortcutChoiceGroup.filtered(groups, matching: "0x03E7").isEmpty, "search excludes uncataloged system keys")
        }
        do {
            let suite = "local.keyline.mapping-identity-test.\(UUID())"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let store = RemoteSchemeStore(defaults: defaults)
            let id = store.global!.id
            let historical: [String: SchemeBinding] = [
                "k52": .shortcut(ShortcutRecordingSupport.make(keyCode: 0x7E, flags: [])),
                "voice": .media(SystemMediaShortcut(key: .mute))
            ]
            check(store.update(id) { $0.bindings["historical-remote"] = historical }, "seed nonempty historical remote map")
            let sourceKeys = store.scheme(id)!.bindings.mapValues { Set($0.keys) }
            let otherRemote = store.scheme(id)!.bindings["historical-remote"]
            check(otherRemote == historical, "historical fixture exists before rebinding")
            let a = ShortcutRecordingSupport.make(keyCode: 0x00, flags: [])
            let catalogA = ShortcutInputCatalog.entry(for: .keyboard(0x00))!
            var recorder = ShortcutCaptureState()
            let fixture = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0x00)!
            check(recorder.capture(fixture) == catalogA.shortcut, "recording and catalog choice fill the same target identity")
            check(store.setBinding(.shortcut(a), button: "03", remote: .chromecast, scheme: id), "source button accepts selected keyboard target")
            let mute = SystemMediaShortcut(key: .mute)
            check(store.setBinding(.media(mute), button: "03", remote: .chromecast, scheme: id), "same source button can be rebound to a system target")
            check(store.update(id) { $0.name = "My Controls" }, "rename fixture scheme")
            check(store.scheme(id)!.bindings.mapValues { Set($0.keys) } == sourceKeys, "target reassignment and rename do not change any source-button identities")
            check(store.scheme(id)!.bindings["historical-remote"] == otherRemote, "rebinding one remote type leaves the other type intact")
            let reopened = RemoteSchemeStore(defaults: defaults)
            check(reopened.scheme(id)?.bindings["historical-remote"] == historical, "nonempty historical map survives persistence and reload")
            check(reopened.scheme(id)?.binding("03", remote: .chromecast) == .media(mute), "reopening configuration needs no recording-device identity or connection handle")
            check(ShortcutInputCatalog.entry(for: .keyboard(0x00))?.title == "A", "keyboard zero means A")
            check(ShortcutInputCatalog.entry(for: .system(.volumeUp))?.title == "系统音量＋", "system zero remains volume up, not keyboard A")
            check(ShortcutInputCatalog.entries.count == 136, "named inventory retains 117 keyboard/modifier entries and 19 system entries")
        }
        // Ordinary and keypad identities stay available independently of external modules.
        do {
            let expected: Set<UInt16> = [0x59, 0x5B, 0x5C, 0x56, 0x58, 0x53, 0x54, 0x55, 0x57, 0x52, 0x41]
            let regular: Set<UInt16> = [0x1A, 0x1C, 0x19, 0x20, 0x1F, 0x26, 0x28, 0x25, 0x22, 0x2E, 0x2F]
            let groups = ShortcutChoiceGroup.groups()
            for code in expected.union(regular) {
                var recorder = ShortcutCaptureState()
                let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
                let key = ShortcutRecordingSupport.make(keyCode: code, flags: [])
                check(recorder.capture(event) == .keyboard(key), "ordinary and keypad inputs remain recordable without enablement: \(code)")
                check(RemoteKeyboardOutput.outputs(for: key) == [.keyboard(code)], "ordinary and keypad output identities are not substituted: \(code)")
                check(groups.flatMap(\.choices).contains(.keyboard(key)), "ordinary and keypad catalog retains: \(code)")
            }
            let keypad4 = RecordedShortcut.keyboard(ShortcutRecordingSupport.make(keyCode: 0x56, flags: []))
            check(ShortcutChoiceGroup.filtered(groups, matching: "0x56").flatMap(\.choices) == [keypad4],
                  "explicit keypad code search preserves its identity")
            // Real recorder trace: code=86 flags=0x200100. Do not invert a
            // transformed event back to a guessed physical U position.
            let translated = CGEvent(keyboardEventSource: nil, virtualKey: 0x56, keyDown: true)!
            translated.flags = CGEventFlags(rawValue: 0x200100)
            var recorder = ShortcutCaptureState()
            check(recorder.capture(NSEvent(cgEvent: translated)!) == keypad4,
                  "captured transformed keypad-4 event preserves the received target identity")
            var ordinaryRecorder = ShortcutCaptureState()
            let ordinary = CGEvent(keyboardEventSource: nil, virtualKey: 0x20, keyDown: true)!
            ordinary.flags = []
            check(ordinaryRecorder.capture(NSEvent(cgEvent: ordinary)!) == .keyboard(ShortcutRecordingSupport.make(keyCode: 0x20, flags: [])),
                  "received ordinary U remains U, not a keypad alias")
        }
        // A display-name catalog is not an input admission policy.
        do {
            check(ShortcutRecordingSupport.isStructurallyValid(ShortcutRecordingSupport.make(keyCode: 0xFFFF, flags: [])),
                  "CGKeyCode UInt16 and NX_NOSPECIALKEY belong to different namespaces")
            let key = ShortcutRecordingSupport.make(keyCode: 0x34, flags: .maskCommand)
            check(ShortcutRecordingSupport.isStructurallyValid(key), "unlisted virtual key is not rejected by the name catalog")
            check(RemoteKeyboardOutput.outputs(for: key) == [.keyboard(0x37), .keyboard(0x34)], "unlisted virtual key resolves without substitution")
            var recorder = ShortcutCaptureState()
            let event = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, subtype: 8, data1: (999 << 16) | (0xA << 8), data2: -1)!
            let captured = recorder.capture(event)
            check(captured != nil, "unnamed system event remains recordable in its own namespace")
            if case let .media(media) = captured {
                check(media.key.rawValue == 999, "recording preserves raw system identity")
                let data = try? JSONEncoder().encode(media)
                check(data.flatMap { try? JSONDecoder().decode(SystemMediaShortcut.self, from: $0) } == media,
                      "unnamed system event roundtrips without a guessed name or shortcut")
                check(RemoteKeyboardOutput.outputs(for: media) == [.media(999)], "unnamed system event is not converted to a keyboard key")
            }
        }
        do {
            let suite = "local.keyline.raw-input-test.\(UUID())"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let store = RemoteSchemeStore(defaults: defaults)
            let id = store.global!.id
            let keyboard = ShortcutRecordingSupport.make(keyCode: 0x34, flags: [])
            let system = SystemMediaShortcut(key: .init(rawValue: 999)!, flags: CGEventFlags.maskShift.rawValue)
            check(store.setBinding(.shortcut(keyboard), button: "03", remote: .chromecast, scheme: id), "unnamed keyboard identity saves")
            check(store.setBinding(.media(system), button: "voice", remote: .chromecast, scheme: id), "unnamed system identity saves")
            let reload = RemoteSchemeStore(defaults: defaults)
            check(reload.scheme(id)?.binding("03", remote: .chromecast) == .shortcut(keyboard), "reload retains unnamed keyboard identity")
            check(reload.scheme(id)?.binding("voice", remote: .chromecast) == .media(system), "reload retains unnamed system identity")
            do {
                guard let data = defaults.data(forKey: RemoteSchemeStore.storageKey) else {
                    throw SchemeStoreError.invalid("fixture library was not persisted")
                }
                let decoded = try SchemeArchiveCodec.decodeLibrary(data)
                try RemoteSchemeStore.validate(decoded.archive, requireGlobal: true)
                check(decoded.archive.schemes == store.schemes && decoded.archive.builtInDefaultID == id &&
                      decoded.archive.selectedDefaultID == id && !decoded.requiresRewrite,
                      "persisted archive retains both raw identities and the default metadata without migration")
            } catch { check(false, "unnamed input archive roundtrip: \(error)") }
            check((try? JSONEncoder().encode(SystemMediaShortcut.Key.volumeUp)) == Data("0".utf8), "known system-key wire format stays a JSON number")
            for invalid in ["-1", "65535", "65536", "{\"rawValue\":999}"] {
                check((try? JSONDecoder().decode(SystemMediaShortcut.Key.self, from: Data(invalid.utf8))) == nil,
                      "malformed NX representation rejected: \(invalid)")
            }
            let retryNotice = "请重新录入或从列表选择。"
            check(RecordedShortcut.keyboard(keyboard).recordingNotice == retryNotice, "unnamed keyboard key has only the short retry notice")
            check(RecordedShortcut.media(system).recordingNotice == retryNotice, "unnamed system key has only the short retry notice")
            let knownKeyboard = ShortcutRecordingSupport.make(keyCode: 0x00, flags: [])
            check(RecordedShortcut.keyboard(knownKeyboard).recordingNotice == nil, "known keyboard key has no unnamed-key notice")
            check(RecordedShortcut.media(SystemMediaShortcut(key: .mute)).recordingNotice == nil, "known name does not produce an unnamed-key notice")
            let choice = RecordedShortcut.media(system)
            check(!ShortcutChoiceGroup.groups().flatMap(\.choices).contains(choice), "picker excludes uncataloged shortcuts")
            let draft = SchemeBindingDraft(.media(system))
            check(draft.canCommit && draft.value == .media(system), "lack of target verification never disables Done")
            var events = [CGEvent]()
            let output = RemoteKeyboardOutput { events.append($0) }
            let held = HeldInputController<RemoteInputID, RemoteOutput>(dispatch: output.dispatch)
            let input = RemoteInputID(remote: .chromecast, button: "voice")
            check(held.press(input, outputs: RemoteKeyboardOutput.outputs(for: system)!), "unnamed NX DOWN prepares through existing output backend")
            check(!held.repeatLastOutput(input), "unknown repeat semantics are not invented")
            check(held.release(input), "unnamed NX UP releases owned modifier and main key")
            let mediaEvents = events.compactMap { NSEvent(cgEvent: $0) }.filter { $0.type == .systemDefined }
            check(mediaEvents.count == 2 && mediaEvents.allSatisfy { (($0.data1 >> 16) & 0xFFFF) == 999 }, "memory sink receives the same NX identity on DOWN and UP")
            check(mediaEvents.map { ($0.data1 >> 8) & 0xFF } == [0xA, 0xB], "memory replay preserves paired phases, not a substitute shortcut")
        }
        let caps = ShortcutRecordingSupport.make(keyCode: 0x39, flags: [])
        check(ShortcutRecordingSupport.isStructurallyValid(caps), "Caps Lock is a supported key, not a product restriction")
        check(RemoteKeyboardOutput.outputs(for: caps) == [.keyboard(0x39)], "Caps Lock resolves through the normal output path")
        check(!RemoteOutput.keyboard(0x39).supportsRepeat, "Caps Lock must not toggle repeatedly during a hold")
        var capsRecorder = ShortcutCaptureState()
        check(capsRecorder.flagsChanged(keyCode: 0x39, flags: .maskAlphaShift) == caps, "Caps Lock on transition records key identity, not lock state")
        check(capsRecorder.flagsChanged(keyCode: 0x39, flags: []) == caps, "Caps Lock off transition is also recordable")
        do {
            var lock = false
            var events = [CGEvent]()
            let output = RemoteKeyboardOutput(capsLockState: { lock }) { event in
                events.append(event)
                if event.getIntegerValueField(.keyboardEventKeycode) == 0x39 { lock = event.flags.contains(.maskAlphaShift) }
            }
            let held = HeldInputController<RemoteInputID, RemoteOutput>(dispatch: output.dispatch)
            let input = RemoteInputID(remote: .chromecast, button: "voice")
            check(held.press(input, outputs: [.keyboard(0x39)]), "Caps DOWN dispatches")
            check(lock, "Caps DOWN requests native lock on")
            check(!held.repeatLastOutput(input) && lock, "Caps hold never repeats/toggles")
            check(held.release(input) && lock, "Caps UP preserves host lock rather than clearing it")
            check(events.count == 2 && events.allSatisfy { $0.type == .flagsChanged && $0.flags.contains(.maskAlphaShift) }, "Caps pair carries the same lock state")
            events.removeAll()
            _ = held.press(input, outputs: [.keyboard(0)]); _ = held.release(input)
            check(events.count == 2 && events.allSatisfy { $0.flags.contains(.maskAlphaShift) }, "ordinary keys preserve native Caps state")
            events.removeAll()
            _ = held.press(input, outputs: [.media(7)]); _ = held.release(input)
            check(events.count == 2 && events.allSatisfy { $0.flags.contains(.maskAlphaShift) }, "media keys also preserve native Caps state")
            _ = held.press(input, outputs: [.keyboard(0x39)]); _ = held.release(input)
            check(!lock, "second distinct Caps press unlocks")
            // A physical keyboard can change the host state between remote presses.
            lock = true
            _ = held.press(input, outputs: [.keyboard(0x39)]); _ = held.release(input)
            check(!lock, "read host state again, never trust a stored toggle boolean")
            let bad = RemoteKeyboardOutput(capsLockState: { nil }) { _ in check(false, "failed preparation sends nothing") }
            let failed = HeldInputController<RemoteInputID, RemoteOutput>(dispatch: bad.dispatch)
            _ = failed.press(input, outputs: [.keyboard(0x37), .keyboard(0x39)])
            check(failed.release(input), "missing native state fails before posting any modifier")
            var intrinsicEvents = [CGEvent]()
            let intrinsicOutput = RemoteKeyboardOutput { intrinsicEvents.append($0) }
            let intrinsicHeld = HeldInputController<RemoteInputID, RemoteOutput>(dispatch: intrinsicOutput.dispatch)
            for (code, flag): (UInt16, CGEventFlags) in [(0x52, .maskNumericPad), (0x72, .maskHelp)] {
                intrinsicEvents.removeAll()
                _ = intrinsicHeld.press(input, outputs: [.keyboard(code)]); _ = intrinsicHeld.release(input)
                check(intrinsicEvents.count == 2 && intrinsicEvents.allSatisfy { $0.flags.contains(flag) }, "keypad/Help identity flag survives output")
            }
        }
        do {
            // Framework constructors may inherit flags from an earlier keypad/Help
            // event. Replay that boundary condition without changing host flags.
            var events = [CGEvent]()
            let output = RemoteKeyboardOutput(makeKeyboardEvent: { source, code, down in
                let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
                event?.flags.formUnion([.maskNumericPad, .maskHelp])
                return event
            }) { events.append($0) }
            let held = HeldInputController<RemoteInputID, RemoteOutput>(dispatch: output.dispatch)
            let input = RemoteInputID(remote: .chromecast, button: "0A")
            check(held.press(input, outputs: [.keyboard(63), .keyboard(4)]), "Fn+H dispatch accepts inherited-constructor fixture")
            check(held.repeatLastOutput(input), "Fn+H repeat dispatches the same H target")
            check(held.release(input), "Fn+H releases original targets")
            let letters = events.filter { $0.getIntegerValueField(.keyboardEventKeycode) == 4 }
            check(letters.count == 3 && letters.allSatisfy { $0.flags.contains(.maskSecondaryFn) }, "Fn+H DOWN/repeat/UP retain Fn")
            check(events.allSatisfy { $0.flags.intersection([.maskNumericPad, .maskHelp]).isEmpty }, "ordinary H and Fn never inherit keypad/Help identity flags")
            events.removeAll()
            _ = held.press(input, outputs: [.keyboard(0x52)]); _ = held.release(input)
            check(events.count == 2 && events.allSatisfy { $0.flags.contains(.maskNumericPad) && !$0.flags.contains(.maskHelp) }, "keypad identity remains explicit under poisoned constructor")
            events.removeAll()
            _ = held.press(input, outputs: [.keyboard(0x72)]); _ = held.release(input)
            check(events.count == 2 && events.allSatisfy { $0.flags.contains(.maskHelp) && !$0.flags.contains(.maskNumericPad) }, "Help identity remains explicit under poisoned constructor")
        }
        for (raw, code): (Int, UInt16) in [(5, 0x72), (8, 0x7E), (9, 0x7D), (10, 0x47)] {
            var state = ShortcutCaptureState()
            let event = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, subtype: 8, data1: (raw << 16) | (0xA << 8), data2: -1)!
            check(state.capture(event) == .keyboard(ShortcutRecordingSupport.make(keyCode: code, flags: [])), "NX keyboard alias records in keyboard namespace: \(raw)")
        }
        var nxCapsRecorder = ShortcutCaptureState()
        let nxCaps = SystemMediaShortcut(key: .capsLock)
        check(nxCapsRecorder.capture(nxCaps.makeNSEvent(down: true)!) == .media(nxCaps),
              "standalone NX4 records as the received system key")
        check(nxCapsRecorder.capture(nxCaps.makeNSEvent(down: true, isRepeat: true)!) == nil
            && nxCapsRecorder.capture(nxCaps.makeNSEvent(down: false)!) == nil,
              "NX4 repeat and release cannot replace the capture")
        let rightShift = KeyboardModifier.rightShift
        let nxCapsChord = SystemMediaShortcut(key: .capsLock, flags: rightShift.flag.union(rightShift.sideFlag).rawValue)
        var chordRecorder = ShortcutCaptureState()
        check(chordRecorder.capture(nxCapsChord.makeNSEvent(down: true)!) == .keyboard(
            ShortcutRecordingSupport.make(keyCode: 0x39, flags: rightShift.flag.union(rightShift.sideFlag))),
              "NX4 chord recording keeps the released keyboard alias")
        let suite = "local.keyline.modifier-test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RemoteSchemeStore(defaults: defaults)
        let global = store.global!.id
        check(store.setBinding(.shortcut(caps), button: "voice", remote: .chromecast, scheme: global), "Caps saves as an ordinary binding")
        if let data = try? store.exportScheme(global), let preview = try? RemoteSchemeStore.previewImport(data) {
            check(preview.first?.binding("voice", remote: .chromecast) == .shortcut(caps), "Caps exports/imports without lock state")
        } else { check(false, "Caps export/import") }
        let families: [(KeyboardModifier, KeyboardModifier)] = [
            (.leftControl, .rightControl), (.leftOption, .rightOption),
            (.leftShift, .rightShift), (.leftCommand, .rightCommand)
        ]
        for (left, right) in families {
            for modifier in [left, right] {
                let flags = modifier.flag.union(modifier.sideFlag)
                var recorder = ShortcutCaptureState()
                _ = recorder.flagsChanged(keyCode: modifier.keyCode, flags: flags)
                let key = recorder.keyDown(keyCode: 0, flags: flags)
                check(key.flags == flags.rawValue, "record \(modifier.rawValue) + A without dropping side")
                check(ShortcutRecordingSupport.isStructurallyValid(key), "validate side-aware chord")
                let outputs = RemoteKeyboardOutput.outputs(for: key) ?? []
                check(outputs == [.keyboard(modifier.keyCode), .keyboard(0)], "resolve exact modifier side")
                check(store.setBinding(.shortcut(key), button: "03", remote: .chromecast, scheme: global), "persist side-aware chord")
                let reread = RemoteSchemeStore(defaults: defaults)
                check(reread.global?.binding("03", remote: .chromecast) == .shortcut(key), "reload exact chord, no rewrite to left")
                var events = [CGEvent]()
                let output = RemoteKeyboardOutput { events.append($0) }
                let held = HeldInputController<RemoteInputID, RemoteOutput>(dispatch: output.dispatch)
                let input = RemoteInputID(remote: .chromecast, button: "03")
                held.press(input, outputs: outputs); held.release(input)
                check(events.count == 4 && events.first?.getIntegerValueField(.keyboardEventKeycode) == Int64(modifier.keyCode), "emit exact modifier down")
                check(events.first(where: { $0.type == .keyDown })?.flags.contains(modifier.sideFlag) == true, "main key carries modifier side")
                check(events.last?.flags.isEmpty == true, "release all modifier flags")
            }
            let both = left.flag.union(left.sideFlag).union(right.sideFlag)
            let combined = ShortcutRecordingSupport.make(keyCode: 0, flags: both)
            check(RemoteKeyboardOutput.outputs(for: combined) == [.keyboard(left.keyCode), .keyboard(right.keyCode), .keyboard(0)], "retain both physical sides of one family")
            let rightKey = ShortcutRecordingSupport.make(keyCode: 0, flags: right.flag.union(right.sideFlag))
            let leftKey = ShortcutRecordingSupport.make(keyCode: 0, flags: left.flag.union(left.sideFlag))
            check(rightKey.label != leftKey.label, "labels distinguish left/right")
            let old = ShortcutRecordingSupport.make(keyCode: 0, flags: left.flag)
            check(old.flags == left.flag.rawValue, "old side-unspecified flags remain unspecified")
            check(RemoteKeyboardOutput.outputs(for: old) == [.keyboard(left.keyCode), .keyboard(0)], "old semantic-only output remains compatible")
            let malformed = RemoteCustomShortcut(keyCode: 0, flags: right.sideFlag.rawValue, label: "invalid")
            check(!ShortcutRecordingSupport.isStructurallyValid(malformed), "orphan side bit rejected")
        }
        // A chord consisting only of modifiers is input, not an ambiguous action.
        for (first, second) in [(KeyboardModifier.leftControl, KeyboardModifier.rightOption),
                                (.leftCommand, .leftShift), (.leftShift, .rightShift),
                                (.function, .rightControl)] {
            let firstFlags = first.flag.union(first.sideFlag)
            let bothFlags = firstFlags.union(second.flag).union(second.sideFlag)
            var state = ShortcutCaptureState()
            _ = state.flagsChanged(keyCode: first.keyCode, flags: firstFlags)
            _ = state.flagsChanged(keyCode: second.keyCode, flags: bothFlags)
            _ = state.flagsChanged(keyCode: second.keyCode, flags: firstFlags)
            let captured = state.flagsChanged(keyCode: first.keyCode, flags: [])
            check(captured != nil, "modifier-only chord commits on last release")
            let direct = ShortcutRecordingSupport.make(keyCode: second.keyCode, flags: bothFlags)
            check(ShortcutRecordingSupport.isStructurallyValid(direct), "modifier-only chord validates")
            check(direct.flags == bothFlags.rawValue, "modifier-only flags not discarded")
            check(captured?.flags == bothFlags.rawValue, "record peak chord, not last remaining key")
            let expected = KeyboardModifier.outputModifiers(bothFlags).map { RemoteOutput.keyboard($0.keyCode) }
            check(RemoteKeyboardOutput.outputs(for: direct) == expected, "modifier-only output includes every side exactly once")
            check(store.setBinding(.shortcut(direct), button: "03", remote: .chromecast, scheme: global), "modifier-only chord persists")
            check(RemoteSchemeStore(defaults: defaults).global?.binding("03", remote: .chromecast) == .shortcut(direct), "modifier-only chord reloads")
        }
        for first in KeyboardModifier.allCases {
            for second in KeyboardModifier.allCases where first != second {
                let firstFlags = first.flag.union(first.sideFlag)
                let both = firstFlags.union(second.flag).union(second.sideFlag)
                var state = ShortcutCaptureState()
                _ = state.flagsChanged(keyCode: first.keyCode, flags: firstFlags)
                _ = state.flagsChanged(keyCode: second.keyCode, flags: both)
                _ = state.flagsChanged(keyCode: second.keyCode, flags: firstFlags)
                guard let key = state.flagsChanged(keyCode: first.keyCode, flags: []) else {
                    check(false, "all modifier pairs record: \(first)/\(second)"); continue
                }
                check(key.flags == both.rawValue, "all modifier pairs preserve side flags")
                let outputs = RemoteKeyboardOutput.outputs(for: key) ?? []
                var events = [CGEvent]()
                let output = RemoteKeyboardOutput { events.append($0) }
                let held = HeldInputController<RemoteInputID, RemoteOutput>(dispatch: output.dispatch)
                let input = RemoteInputID(remote: .chromecast, button: "03")
                check(held.press(input, outputs: outputs) && held.release(input), "modifier pair DOWN/UP dispatches")
                check(events.count == outputs.count * 2 && events.allSatisfy { $0.type == .flagsChanged }, "modifier pair emits each DOWN/UP exactly once")
                check(events.last?.flags.isEmpty == true && outputs.allSatisfy { !$0.supportsRepeat }, "modifier pair fully releases and never autorepeats")
                check(store.setBinding(.shortcut(key), button: "03", remote: .chromecast, scheme: global), "all modifier pairs persist")
                if let data = try? store.exportScheme(global), let preview = try? RemoteSchemeStore.previewImport(data) {
                    check(preview.first?.binding("03", remote: .chromecast) == .shortcut(key), "modifier pair export/import preserves identity")
                } else { check(false, "modifier pair export/import succeeds") }
            }
        }
        for code: UInt16 in [0x6E, 0x72] {
            let shortcut = ShortcutRecordingSupport.make(keyCode: code, flags: [])
            check(ShortcutRecordingSupport.isStructurallyValid(shortcut), "SDK keyboard key admitted: \(code)")
            check(RemoteKeyboardOutput.outputs(for: shortcut) == [.keyboard(code)], "SDK keyboard key resolves: \(code)")
        }
        for raw in [6, 11, 12, 13, 14, 15] {
            guard let key = SystemMediaShortcut.Key(rawValue: raw) else {
                check(false, "documented consumer key admitted: \(raw)"); continue
            }
            let shortcut = SystemMediaShortcut(key: key)
            check(RemoteKeyboardOutput.outputs(for: shortcut) == [.media(raw)], "consumer key resolves without a script: \(raw)")
            check(shortcut.makeEvent(down: true) != nil && shortcut.makeEvent(down: false) != nil,
                  "consumer DOWN/UP constructs (not posted): \(raw)")
            check(store.setBinding(.media(shortcut), button: "03", remote: .chromecast, scheme: global), "consumer key persists: \(raw)")
        }
        let choices = ShortcutChoiceGroup.groups().flatMap(\.choices)
        let pickerCodes = choices.compactMap { choice -> UInt16? in
            if case let .keyboard(key) = choice { return key.keyCode }; return nil
        }
        let pickerMedia = choices.compactMap { choice -> Int? in
            if case let .media(key) = choice { return key.key.rawValue }; return nil
        }
        check(Set(pickerCodes) == Set(ShortcutInputCatalog.keyboardEntries.compactMap { if case let .keyboard(code) = $0.identity { return code }; return nil }), "fallback picker covers every named keyboard key")
        check(Set(pickerMedia) == Set(SystemMediaShortcut.Key.namedKeys.map(\.rawValue)), "fallback picker covers every named system key")
        check(pickerCodes.count == Set(pickerCodes).count && pickerMedia.count == Set(pickerMedia).count, "picker has no duplicate keys")
        do {
            func event(_ type: CGEventType, key: UInt16, flags: UInt64) -> NSEvent {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: type != .keyUp)!
                event.type = type
                event.flags = CGEventFlags(rawValue: flags)
                return NSEvent(cgEvent: event)!
            }
            let fnDown = event(.flagsChanged, key: 63, flags: 0x800100)
            let fnUp = event(.flagsChanged, key: 63, flags: 0x100)
            let b3Down = event(.keyDown, key: 179, flags: 0x100)
            let b3Up = event(.keyUp, key: 179, flags: 0x100)
            var capture = ShortcutCaptureState()
            let fn = RecordedShortcut.keyboard(ShortcutRecordingSupport.make(keyCode: 63, flags: [.maskSecondaryFn]))
            let independent = RecordedShortcut.keyboard(ShortcutRecordingSupport.make(keyCode: 179, flags: []))
            let commits = [fnDown, fnUp, b3Down, b3Up].compactMap { capture.capture($0) }
            // Recorder lifetime is tested in the native window fixture. No key
            // filter: an identical event stream can contain a deliberate 179.
            check(commits == [fn, independent], "ambiguous trace retains each distinct reported target")
            capture = ShortcutCaptureState()
            check([fnDown, fnUp].compactMap { capture.capture($0) } == [fn], "unaccompanied Fn records on release")
            capture = ShortcutCaptureState()
            check(capture.capture(b3Down) == independent, "standalone key code 179 is a legal target")
        }
        let right = KeyboardModifier.rightCommand
        let flags = right.flag.union(right.sideFlag)
        var recorder = ShortcutCaptureState()
        if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .init(rawValue: UInt(flags.rawValue)), timestamp: 0, windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0),
           case let .keyboard(key) = recorder.capture(event) {
            check(key.flags == flags.rawValue, "actual NSEvent recording preserves side")
        } else { check(false, "NSEvent fixture captured") }
        let media = SystemMediaShortcut(key: .volumeUp, flags: flags.rawValue)
        check(media.isValid, "media chord accepts side-aware flags")
        check(RemoteKeyboardOutput.outputs(for: media) == [.keyboard(right.keyCode), .media(0)], "media chord resolves right modifier")
        var events = [CGEvent]()
        let output = RemoteKeyboardOutput { events.append($0) }
        let held = HeldInputController<RemoteInputID, RemoteOutput>(dispatch: output.dispatch)
        let input = RemoteInputID(remote: .chromecast, button: "0C")
        held.press(input, outputs: RemoteKeyboardOutput.outputs(for: media) ?? []); held.release(input)
        check(events.first(where: { $0.type.rawValue == 14 })?.flags.contains(right.sideFlag) == true, "media event retains side bits")
        check(events.last?.flags.isEmpty == true, "media chord releases flags")
        check(store.setBinding(.media(media), button: "0C", remote: .chromecast, scheme: global), "persist side-aware media chord")
        check(RemoteSchemeStore(defaults: defaults).global?.binding("0C", remote: .chromecast) == .media(media), "reload exact media flags")
        if let event = media.makeNSEvent(down: true), case let .media(recorded) = recorder.capture(event) {
            check(recorded.flags == flags.rawValue, "system-defined media recording preserves side")
        } else { check(false, "capture media event fixture") }
        let before = store.global
        let orphan = RemoteCustomShortcut(keyCode: 0, flags: KeyboardModifier.rightControl.sideFlag.rawValue, label: "invalid")
        check(!store.setBinding(.shortcut(orphan), button: "03", remote: .chromecast, scheme: global), "invalid orphan side cannot be saved")
        check(store.global == before, "invalid binding does not alter current scheme")
        check(!SystemMediaShortcut(key: .volumeUp, flags: KeyboardModifier.rightControl.sideFlag.rawValue).isValid, "media orphan side rejected")
        // Independently owned left/right modifiers must survive another button's UP.
        events.removeAll()
        let rightChord = ShortcutRecordingSupport.make(keyCode: 0, flags: flags)
        let left = KeyboardModifier.leftCommand
        let leftChord = ShortcutRecordingSupport.make(keyCode: 11, flags: left.flag.union(left.sideFlag))
        let otherInput = RemoteInputID(remote: .chromecast, button: "04")
        held.press(input, outputs: RemoteKeyboardOutput.outputs(for: rightChord) ?? [])
        held.press(otherInput, outputs: RemoteKeyboardOutput.outputs(for: leftChord) ?? [])
        check(events.last?.flags.contains(left.sideFlag) == true && events.last?.flags.contains(right.sideFlag) == true, "concurrent input retains both owned sides")
        held.release(otherInput)
        check(events.last?.flags.contains(right.sideFlag) == true && events.last?.flags.contains(left.sideFlag) == false, "one input release keeps other side held")
        held.release(input)
        check(events.last?.flags.isEmpty == true, "last input releases remaining side")
        FileHandle.standardOutput.write(Data("[MODIFIER-TEST] \(checks - failures)/\(checks); production paths, isolated preferences and memory events; no hardware acceptance\n".utf8))
        return failures == 0
    }
}
#endif
