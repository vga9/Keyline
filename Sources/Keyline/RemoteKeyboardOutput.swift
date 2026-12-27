import AppKit
import CoreGraphics
import KeylineInput

/// Platform translation only. Neither input-method state nor Codex focus belongs here.
enum RemoteOutput: Hashable {
    case keyboard(UInt16)
    case media(Int)

    var supportsRepeat: Bool {
        switch self {
        case let .keyboard(code): return code != 0x39 && ShortcutRecordingSupport.modifier(for: code) == nil
        case let .media(raw):
            // Native continuous controls, not toggle controls such as mute/play.
            guard let key = SystemMediaShortcut.Key(rawValue: raw) else { return false }
            return [.volumeUp, .volumeDown, .brightnessUp, .brightnessDown,
                    .fastForward, .rewind, .keyboardBrightnessUp, .keyboardBrightnessDown, .contrastUp, .contrastDown].contains(key)
        }
    }
}

final class RemoteKeyboardOutput {
    private var pressed = Set<RemoteOutput>()
    private var heldModifiers = KeyboardModifier.HeldFlags()
    private let source = CGEventSource(stateID: .privateState)
    private let sink: (CGEvent) -> Void
    private let makeKeyboardEvent: (CGEventSource, UInt16, Bool) -> CGEvent?
    private static func keyboardEvent(source: CGEventSource, code: UInt16, down: Bool) -> CGEvent? {
        CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
    }
    private let capsLockState: () -> Bool?
    private let prepareCapsLock: () -> Bool
    private let setCapsLockState: (Bool) -> kern_return_t
    private let hostFlags: () -> CGEventFlags

    init() {
        makeKeyboardEvent = Self.keyboardEvent
        let poster = MacKeyboardEventPoster()
        sink = poster.post
        capsLockState = poster.capsLockState
        prepareCapsLock = poster.prepareCapsLock
        setCapsLockState = poster.setCapsLockState
        hostFlags = { CGEventSource.flagsState(.hidSystemState) }
    }

    /// Isolated event tests use the same event preparation without touching I/O.
    init(capsLockState: @escaping () -> Bool? = { false },
         prepareCapsLock: @escaping () -> Bool = { true },
         setCapsLockState: @escaping (Bool) -> kern_return_t = { _ in KERN_FAILURE },
         hostFlags: @escaping () -> CGEventFlags = { [] },
         makeKeyboardEvent: ((CGEventSource, UInt16, Bool) -> CGEvent?)? = nil, sink: @escaping (CGEvent) -> Void) {
        self.makeKeyboardEvent = makeKeyboardEvent ?? Self.keyboardEvent
        self.sink = sink
        self.capsLockState = capsLockState
        self.prepareCapsLock = prepareCapsLock
        self.setCapsLockState = setCapsLockState
        self.hostFlags = hostFlags
    }

    enum CapsLockToggle {
        case modifiersHeld, unavailable, stateUnavailable
        case rejected(kern_return_t)
        case requested(Bool)

        var message: String {
            switch self {
            case .modifiersHeld: return "未切换大小写锁定：请先松开修饰键"
            case .unavailable: return "未切换大小写锁定：系统发键权限或原生连接不可用"
            case .stateUnavailable: return "未切换大小写锁定：无法读取系统锁定状态"
            case let .rejected(status): return "系统拒绝大小写锁定请求（错误码 \(status)）"
            case let .requested(locked): return locked ? "已请求系统开启大小写锁定" : "已请求系统关闭大小写锁定"
            }
        }
    }

    func toggleStandaloneCapsLock() -> CapsLockToggle {
        guard hostFlags().union(heldModifiers.eventFlags).intersection(KeyboardModifier.supportedFlags).isEmpty else {
            return .modifiersHeld
        }
        guard prepareCapsLock() else { return .unavailable }
        guard let locked = capsLockState() else { return .stateUnavailable }
        let status = setCapsLockState(!locked)
        return status == KERN_SUCCESS ? .requested(!locked) : .rejected(status)
    }

    static func outputs(for shortcut: RemoteCustomShortcut) -> [RemoteOutput]? {
        guard ShortcutRecordingSupport.isStructurallyValid(shortcut) else { return nil }
        if ShortcutRecordingSupport.modifier(for: shortcut.keyCode) != nil { return modifiers(CGEventFlags(rawValue: shortcut.flags)) }
        return modifiers(CGEventFlags(rawValue: shortcut.flags)) + [.keyboard(shortcut.keyCode)]
    }

    static func outputs(for shortcut: SystemMediaShortcut) -> [RemoteOutput]? {
        guard shortcut.isValid else { return nil }
        return modifiers(CGEventFlags(rawValue: shortcut.flags)) + [.media(shortcut.key.rawValue)]
    }

    private static func modifiers(_ flags: CGEventFlags) -> [RemoteOutput] {
        KeyboardModifier.outputModifiers(flags).map { .keyboard($0.keyCode) }
    }

    /// macOS identity metadata, not a support whitelist. Unknown codes still post.
    /// Arrow keys also carry numericPad in AppKit; F-keys and Fn do not.
    private static func identityFlags(for code: UInt16) -> CGEventFlags {
        switch code {
        case 0x41, 0x43, 0x45, 0x47, 0x4B, 0x4C, 0x4E, 0x51,
             0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59,
             0x5B, 0x5C, 0x5F, 0x7B...0x7E: return .maskNumericPad
        case 0x72: return .maskHelp
        default: return []
        }
    }

    /// Build the full batch before posting any event. Owned modifier state is
    /// derived from all still-held outputs, never from a timer or an IME session.
    func dispatch(_ changes: [HeldInputController<RemoteInputID, RemoteOutput>.Change]) -> Bool {
        let hasCaps = changes.contains { $0.output == .keyboard(0x39) }
        let hostLock = capsLockState()
        guard !hasCaps || (hostLock != nil && prepareCapsLock()) else {
            print("[KEY-OUTPUT-ERROR] Caps Lock preparation failed; batch not posted")
            return false
        }
        // Read once per dispatch, never retain a lock boolean between presses.
        var caps = hostLock ?? CGEventSource.flagsState(.hidSystemState).contains(.maskAlphaShift)
        var next = pressed
        var nextModifiers = heldModifiers
        var events: [CGEvent] = []
        for change in changes {
            if change.isRepeat {
                guard change.down, next.contains(change.output), change.output.supportsRepeat else { return false }
            } else if change.down { next.insert(change.output) } else { next.remove(change.output) }
            let modifier: KeyboardModifier?
            if case .keyboard(let code) = change.output { modifier = KeyboardModifier.from(keyCode: code) }
            else { modifier = nil }
            if !change.isRepeat, let modifier { nextModifiers.update(modifier, down: change.down) }
            if change.output == .keyboard(0x39), change.down { caps.toggle() }
            var flags = nextModifiers.eventFlags
            if caps { flags.insert(.maskAlphaShift) }
            let event: CGEvent?
            switch change.output {
            case let .keyboard(code):
                guard let source else { return false }
                event = makeKeyboardEvent(source, code, change.down)
                if code == 0x39 || modifier != nil { event?.type = .flagsChanged }
                // Constructors can inherit keypad/Help flags from previous events.
                // Derive identity from this target, never from that ambient state.
                event?.flags = flags.union(Self.identityFlags(for: code))
                event?.setIntegerValueField(.keyboardEventAutorepeat, value: change.isRepeat ? 1 : 0)
            case let .media(raw):
                guard let key = SystemMediaShortcut.Key(rawValue: raw) else { return false }
                event = SystemMediaShortcut(key: key, flags: flags.intersection(SystemMediaShortcut.supportedFlags).rawValue).makeEvent(down: change.down, isRepeat: change.isRepeat)
                if caps { event?.flags.insert(.maskAlphaShift) }
            }
            guard let event else { return false }
            event.setIntegerValueField(.eventSourceUserData, value: SyntheticInputEvent.marker)
            events.append(event)
        }
        for event in events {
            sink(event)
            Log.detail("[KEY-OUTPUT] type=\(event.type.rawValue) keyCode=\(event.type.rawValue == 14 ? -1 : event.getIntegerValueField(.keyboardEventKeycode)) flags=0x\(String(event.flags.rawValue, radix: 16)) repeat=\(event.getIntegerValueField(.keyboardEventAutorepeat)); sink-returned, target-response=unverified")
        }
        pressed = next
        heldModifiers = nextModifiers
        return true
    }
}

struct RemoteInputID: Hashable {
    let remote: SupportedRemoteID
    let button: String
}
