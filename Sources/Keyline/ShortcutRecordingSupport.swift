import AppKit
import CoreGraphics

/// Shared by live capture, manual entry and non-interactive tests.
enum ShortcutRecordingSupport {
    /// CGKeyCode is UInt16, already enforced by RemoteCustomShortcut's decoder.
    /// Do not impose the legacy NX table's 256-key size on the CG namespace.
    /// Validate modifier shape, NOT friendly-name or hardware-evidence membership.
    static func isStructurallyValid(_ shortcut: RemoteCustomShortcut) -> Bool {
        if let modifier = modifier(for: shortcut.keyCode) {
            let flags = CGEventFlags(rawValue: shortcut.flags)
            return KeyboardModifier.validFlags(flags) && flags.contains(modifier.flag.union(modifier.sideFlag))
        }
        return KeyboardModifier.validFlags(CGEventFlags(rawValue: shortcut.flags))
    }

    /// Legacy NX system events also carry keyboard keys. Keep their identity
    /// in the keyboard namespace instead of rejecting them as unknown media.
    static func systemKey(raw: Int, flags: CGEventFlags) -> RecordedShortcut? {
        // A standalone NX4 event is distinct from keyboard Caps Lock (0x39).
        if raw == SystemMediaShortcut.Key.capsLock.rawValue, KeyboardModifier.recordingFlags(flags).isEmpty {
            return .media(SystemMediaShortcut(key: .capsLock))
        }
        // Keep the existing capture path for Caps combinations.
        let aliases: [Int: UInt16] = [4: 0x39, 5: 0x72, 8: 0x7E, 9: 0x7D, 10: 0x47]
        if let code = aliases[raw] { return .keyboard(make(keyCode: code, flags: flags)) }
        return SystemMediaShortcut.Key(rawValue: raw).map {
            .media(SystemMediaShortcut(key: $0, flags: KeyboardModifier.recordingFlags(flags).rawValue))
        }
    }

    static func mediaKey(forVirtualKey code: UInt16) -> SystemMediaShortcut.Key? {
        switch code { case 0x48: .volumeUp; case 0x49: .volumeDown; case 0x4A: .mute; default: nil }
    }
    static func modifier(for keyCode: UInt16) -> KeyboardModifier? {
        KeyboardModifier.from(keyCode: keyCode)
    }

    static func make(keyCode: UInt16, flags: CGEventFlags, characters: String? = nil) -> RemoteCustomShortcut {
        if let modifier = modifier(for: keyCode) {
            let combined = KeyboardModifier.recordingFlags(flags).union(modifier.flag).union(modifier.sideFlag)
            return RemoteCustomShortcut(keyCode: keyCode, flags: combined.rawValue,
                label: KeyboardModifier.outputModifiers(combined).map(\.title).joined(separator: " + "))
        }
        let flags = KeyboardModifier.recordingFlags(flags)
        let prefix = modifierPrefix(flags)
        let name = characters.flatMap { $0.isEmpty ? nil : $0.uppercased() }
            ?? ShortcutInputCatalog.entry(for: .keyboard(keyCode))?.title ?? String(format: "Key 0x%02X", keyCode)
        return RemoteCustomShortcut(keyCode: keyCode, flags: flags.rawValue, label: prefix + name)
    }

    static func modifierPrefix(_ flags: CGEventFlags) -> String {
        var prefix = ""
        let families: [(KeyboardModifier, KeyboardModifier, String)] = [
            (.leftControl, .rightControl, "⌃"), (.leftOption, .rightOption, "⌥"),
            (.leftShift, .rightShift, "⇧"), (.leftCommand, .rightCommand, "⌘")
        ]
        for (left, right, symbol) in families where flags.contains(left.flag) {
            let hasLeft = flags.contains(left.sideFlag), hasRight = flags.contains(right.sideFlag)
            if hasLeft { prefix += L10n.text("左", "L") + symbol }
            if hasRight { prefix += L10n.text("右", "R") + symbol }
            if !hasLeft && !hasRight { prefix += symbol }
        }
        if flags.contains(.maskSecondaryFn) { prefix += "Fn+" }
        return prefix
    }
}

/// A modifier alone commits on release; releasing a shortcut must not overwrite it.
struct ShortcutCaptureState {
    private var candidate: RemoteCustomShortcut?
    private var usedMainKey = false

    /// Shared by the actual NSView monitor and the event-fixture regression test.
    mutating func capture(_ event: NSEvent) -> RecordedShortcut? {
        let eventFlags: CGEventFlags
        if event.type == .systemDefined {
            eventFlags = event.cgEvent?.flags ?? []
        } else {
            eventFlags = event.cgEvent?.flags ?? CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
        }
        switch event.type {
        case .keyDown:
            guard !event.isARepeat else { return nil }
            if let media = ShortcutRecordingSupport.mediaKey(forVirtualKey: event.keyCode) {
                candidate = nil; usedMainKey = true
                return .media(SystemMediaShortcut(key: media, flags: KeyboardModifier.recordingFlags(eventFlags).rawValue))
            }
            return .keyboard(keyDown(keyCode: event.keyCode, flags: eventFlags))
        case .flagsChanged:
            return flagsChanged(keyCode: event.keyCode, flags: eventFlags).map(RecordedShortcut.keyboard)
        case .systemDefined:
            guard event.subtype.rawValue == 8,
                  ((event.data1 >> 8) & 0xFF) == 0xA, event.data1 & 1 == 0,
                  let key = ShortcutRecordingSupport.systemKey(raw: (event.data1 >> 16) & 0xFFFF, flags: eventFlags) else { return nil }
            // Releasing modifiers after a media chord must not overwrite it with a lone modifier.
            candidate = nil; usedMainKey = true
            return key
        default: return nil
        }
    }

    mutating func keyDown(keyCode: UInt16, flags: CGEventFlags) -> RemoteCustomShortcut {
        let supported: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand, .maskSecondaryFn]
        usedMainKey = !flags.intersection(supported).isEmpty
        return ShortcutRecordingSupport.make(keyCode: keyCode, flags: flags)
    }

    mutating func flagsChanged(keyCode: UInt16, flags: CGEventFlags) -> RemoteCustomShortcut? {
        if keyCode == 0x39 {
            candidate = nil
            usedMainKey = !flags.intersection(KeyboardModifier.semanticFlags).isEmpty
            return ShortcutRecordingSupport.make(keyCode: keyCode, flags: flags)
        }
        guard let key = ShortcutRecordingSupport.modifier(for: keyCode) else { return nil }
        var active = KeyboardModifier.recordingFlags(flags)
        // Some AppKit sources omit side bits. Keep the sides already observed
        // while that family remains active; never invent a side in persisted old data.
        if let previous = candidate {
            let previousFlags = CGEventFlags(rawValue: previous.flags)
            for modifier in KeyboardModifier.allCases where active.contains(modifier.flag) {
                let family = KeyboardModifier.allCases.filter { $0.flag == modifier.flag }
                    .reduce(into: CGEventFlags()) { $0.formUnion($1.sideFlag) }
                if active.intersection(family).isEmpty { active.formUnion(previousFlags.intersection(family)) }
            }
        }
        if active.intersection(KeyboardModifier.semanticFlags).isEmpty { return finishModifierGesture() }
        // A release can leave the opposite side of the same family down.
        let familySides = KeyboardModifier.allCases.filter { $0.flag == key.flag }
            .reduce(into: CGEventFlags()) { $0.formUnion($1.sideFlag) }
        let isDown = active.contains(key.flag) &&
            (familySides.isEmpty || active.intersection(familySides).isEmpty || active.contains(key.sideFlag))
        if isDown {
            let snapshot = ShortcutRecordingSupport.make(keyCode: keyCode, flags: active)
            let oldCount = candidate.map { KeyboardModifier.outputModifiers(CGEventFlags(rawValue: $0.flags)).count } ?? 0
            if KeyboardModifier.outputModifiers(CGEventFlags(rawValue: snapshot.flags)).count >= oldCount {
                candidate = snapshot
            }
        }
        return nil
    }

    /// Finishes the best observed modifier target. A transaction can stop on
    /// its last owned UP even when unrelated, previously held flags remain.
    mutating func finishModifierGesture() -> RemoteCustomShortcut? {
        defer { candidate = nil; usedMainKey = false }
        return usedMainKey ? nil : candidate
    }
}
