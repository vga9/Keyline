import AppKit

/// Friendly names, categories and lookup belong together. This is a discovery
/// catalog, not an input whitelist, output permission check or hardware claim.
enum ShortcutInputCatalog {
    enum Identity: Hashable {
        case keyboard(UInt16)
        case system(SystemMediaShortcut.Key)
    }

    enum Category: String, CaseIterable {
        case sound = "声音", playback = "播放", lighting = "亮度"
        case navigation = "导航与编辑", function = "功能键", modifier = "修饰键"
        case regular = "常规按键", keypadSpecial = "小键盘与特殊键", system = "系统"
    }

    struct Entry {
        let identity: Identity
        let category: Category
        private let name: String

        init(_ identity: Identity, category: Category, name: String) {
            self.identity = identity; self.category = category; self.name = name
        }

        var title: String {
            // Modifier labels follow the current display language, never the
            // language at the first initialization of this catalog.
            if case let .keyboard(code) = identity,
               let modifier = KeyboardModifier.allCases.first(where: { $0.keyCode == code }) {
                return modifier.title
            }
            return name
        }

        var shortcut: RecordedShortcut {
            switch identity {
            case let .keyboard(code): .keyboard(ShortcutRecordingSupport.make(keyCode: code, flags: []))
            case let .system(key): .media(SystemMediaShortcut(key: key))
            }
        }
    }

    private static func keyboard(_ category: Category, _ keys: [(UInt16, String)]) -> [Entry] {
        keys.map { Entry(.keyboard($0.0), category: category, name: $0.1) }
    }

    static let keyboardEntries: [Entry] =
        keyboard(.regular, [
            (0x00, "A"),
            (0x0B, "B"),
            (0x08, "C"),
            (0x02, "D"),
            (0x0E, "E"),
            (0x03, "F"),
            (0x05, "G"),
            (0x04, "H"),
            (0x22, "I"),
            (0x26, "J"),
            (0x28, "K"),
            (0x25, "L"),
            (0x2E, "M"),
            (0x2D, "N"),
            (0x1F, "O"),
            (0x23, "P"),
            (0x0C, "Q"),
            (0x0F, "R"),
            (0x01, "S"),
            (0x11, "T"),
            (0x20, "U"),
            (0x09, "V"),
            (0x0D, "W"),
            (0x07, "X"),
            (0x10, "Y"),
            (0x06, "Z"),
            (0x1D, "0"),
            (0x12, "1"),
            (0x13, "2"),
            (0x14, "3"),
            (0x15, "4"),
            (0x17, "5"),
            (0x16, "6"),
            (0x1A, "7"),
            (0x1C, "8"),
            (0x19, "9"),
            (0x32, "`"),
            (0x1B, "-"),
            (0x18, "="),
            (0x21, "["),
            (0x1E, "]"),
            (0x2A, "\\"),
            (0x29, ";"),
            (0x27, "'"),
            (0x2B, ","),
            (0x2F, "."),
            (0x2C, "/")
        ]) +
        keyboard(.navigation, [
            (0x24, "Return"),
            (0x30, "Tab"),
            (0x35, "Esc"),
            (0x31, "Space"),
            (0x33, "Delete"),
            (0x75, "Forward Delete"),
            (0x7B, "←"),
            (0x7C, "→"),
            (0x7D, "↓"),
            (0x7E, "↑"),
            (0x73, "Home"),
            (0x77, "End"),
            (0x74, "Page Up"),
            (0x79, "Page Down")
        ]) +
        keyboard(.function, [
            (0x7A, "F1"),
            (0x78, "F2"),
            (0x63, "F3"),
            (0x76, "F4"),
            (0x60, "F5"),
            (0x61, "F6"),
            (0x62, "F7"),
            (0x64, "F8"),
            (0x65, "F9"),
            (0x6D, "F10"),
            (0x67, "F11"),
            (0x6F, "F12"),
            (0x69, "F13"),
            (0x6B, "F14"),
            (0x71, "F15"),
            (0x6A, "F16"),
            (0x40, "F17"),
            (0x4F, "F18"),
            (0x50, "F19"),
            (0x5A, "F20")
        ]) +
        keyboard(.keypadSpecial, [
            (0x39, "Caps Lock"),
            (0x6E, "Menu"),
            (0x72, "Help"),
            (0x41, "小键盘 ."),
            (0x43, "小键盘 ×"),
            (0x45, "小键盘 +"),
            (0x47, "Clear"),
            (0x4B, "小键盘 ÷"),
            (0x4C, "小键盘 Enter"),
            (0x4E, "小键盘 −"),
            (0x51, "小键盘 ="),
            (0x52, "小键盘 0"),
            (0x53, "小键盘 1"),
            (0x54, "小键盘 2"),
            (0x55, "小键盘 3"),
            (0x56, "小键盘 4"),
            (0x57, "小键盘 5"),
            (0x58, "小键盘 6"),
            (0x59, "小键盘 7"),
            (0x5B, "小键盘 8"),
            (0x5C, "小键盘 9"),
            (0x0A, "§"),
            (0x5D, "¥"),
            (0x5E, "JIS _"),
            (0x5F, "小键盘 ,"),
            (0x66, "英数"),
            (0x68, "かな")
        ]) +
        KeyboardModifier.allCases.map { Entry(.keyboard($0.keyCode), category: .modifier, name: $0.rawValue) }

    static let systemEntries: [Entry] = [
        Entry(.system(.volumeUp), category: .sound, name: "系统音量＋"),
        Entry(.system(.volumeDown), category: .sound, name: "系统音量－"),
        Entry(.system(.mute), category: .sound, name: "系统静音"),
        Entry(.system(.playPause), category: .playback, name: "播放／暂停"),
        Entry(.system(.nextTrack), category: .playback, name: "下一曲"),
        Entry(.system(.previousTrack), category: .playback, name: "上一曲"),
        Entry(.system(.fastForward), category: .playback, name: "快进"),
        Entry(.system(.rewind), category: .playback, name: "快退"),
        Entry(.system(.brightnessUp), category: .lighting, name: "屏幕亮度＋"),
        Entry(.system(.brightnessDown), category: .lighting, name: "屏幕亮度－"),
        Entry(.system(.keyboardBrightnessUp), category: .lighting, name: "键盘亮度＋"),
        Entry(.system(.keyboardBrightnessDown), category: .lighting, name: "键盘亮度－"),
        Entry(.system(.keyboardLightToggle), category: .lighting, name: "键盘背光开关"),
        Entry(.system(.power), category: .system, name: "Power"),
        Entry(.system(.contrastUp), category: .system, name: "Contrast +"),
        Entry(.system(.contrastDown), category: .system, name: "Contrast −"),
        Entry(.system(.launchPanel), category: .system, name: "Launch Panel"),
        Entry(.system(.eject), category: .system, name: "Eject"),
        Entry(.system(.videoMirror), category: .system, name: "Display Mirroring")
    ]

    static let entries = keyboardEntries + systemEntries
    private static let byIdentity = Dictionary(uniqueKeysWithValues: entries.map { ($0.identity, $0) })

    static func entry(for identity: Identity) -> Entry? { byIdentity[identity] }
}
