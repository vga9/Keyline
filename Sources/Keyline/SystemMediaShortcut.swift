import AppKit
import CoreGraphics
import Dispatch

private let mediaSyntheticMarker = SyntheticInputEvent.marker

/// A separate namespace from virtual keyboard codes (media 0 is volume-up, not A).
/// Values follow Apple's ev_keymap.h. These are explicit bindings, not actions
/// inferred from their purpose. Unnamed NX codes retain their identity; no HID usages are guessed.
struct SystemMediaShortcut: Codable, Equatable {
    struct Key: RawRepresentable, Codable, Hashable {
        let rawValue: Int
        // NX_NOSPECIALKEY (0xFFFF) is not an input. The remaining field is
        // a 16-bit NX system-key identity, not a USB usage or virtual keycode.
        init?(rawValue: Int) {
            guard (0..<0xFFFF).contains(rawValue) else { return nil }
            self.rawValue = rawValue
        }
        private init(known rawValue: Int) { self.rawValue = rawValue }
        static let volumeUp = Self(known: 0)
        static let volumeDown = Self(known: 1)
        static let brightnessUp = Self(known: 2)
        static let brightnessDown = Self(known: 3)
        static let capsLock = Self(known: 4)
        static let power = Self(known: 6)
        static let mute = Self(known: 7)
        static let contrastUp = Self(known: 11)
        static let contrastDown = Self(known: 12)
        static let launchPanel = Self(known: 13)
        static let eject = Self(known: 14)
        static let videoMirror = Self(known: 15)
        static let playPause = Self(known: 16)
        static let nextTrack = Self(known: 17)
        static let previousTrack = Self(known: 18)
        static let fastForward = Self(known: 19)
        static let rewind = Self(known: 20)
        static let keyboardBrightnessUp = Self(known: 21)
        static let keyboardBrightnessDown = Self(known: 22)
        static let keyboardLightToggle = Self(known: 23)
        static var namedKeys: [Self] {
            ShortcutInputCatalog.systemEntries.compactMap {
                if case let .system(key) = $0.identity { return key }; return nil
            }
        }
        var isNamed: Bool { self == .capsLock || ShortcutInputCatalog.entry(for: .system(self)) != nil }
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(Int.self)
            guard let key = Self(rawValue: raw) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid NX key field")
            }
            self = key
        }
        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }
        var title: String {
            if self == .capsLock { return "Caps Lock (NX4)" }
            return ShortcutInputCatalog.entry(for: .system(self))?.title
                ?? (L10n.text("系统键", "System Key") + String(format: " 0x%04X", rawValue))
        }
    }
    let key: Key
    var flags: UInt64 = 0
    static let supportedFlags = KeyboardModifier.supportedFlags
    var isValid: Bool { KeyboardModifier.validFlags(CGEventFlags(rawValue: flags)) }
    var title: String { ShortcutRecordingSupport.modifierPrefix(CGEventFlags(rawValue: flags)) + key.title }
    func makeNSEvent(down: Bool, isRepeat: Bool = false) -> NSEvent? {
        guard isValid else { return nil }
        let data = (key.rawValue << 16) | ((down ? 0xA : 0xB) << 8) | (isRepeat ? 1 : 0)
        guard let event = NSEvent.otherEvent(with: .systemDefined, location: .zero,
            modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(flags)), timestamp: 0,
            windowNumber: 0, context: nil, subtype: 8, data1: data, data2: -1) else { return nil }
        return event
    }
    func makeEvent(down: Bool, isRepeat: Bool = false) -> CGEvent? {
        guard let event = makeNSEvent(down: down, isRepeat: isRepeat)?.cgEvent else { return nil }
        event.flags = CGEventFlags(rawValue: flags)
        event.timestamp = DispatchTime.now().uptimeNanoseconds
        event.setIntegerValueField(.eventSourceUserData, value: mediaSyntheticMarker)
        return event
    }
    @discardableResult
    func post() -> Bool {
        // Never post half a pair if constructing the release failed.
        guard let down = makeEvent(down: true), let up = makeEvent(down: false) else { return false }
        down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap)
        return true
    }
}

enum RecordedShortcut: Equatable {
    case keyboard(RemoteCustomShortcut)
    case media(SystemMediaShortcut)

    /// Missing a friendly name is informational, never an admission policy.
    var recordingNotice: String? {
        switch self {
        case let .keyboard(key) where ShortcutInputCatalog.entry(for: .keyboard(key.keyCode)) == nil:
            return "请重新录入或从列表选择。"
        case let .media(key) where !key.key.isNamed:
            return "请重新录入或从列表选择。"
        default: return nil
        }
    }
}
