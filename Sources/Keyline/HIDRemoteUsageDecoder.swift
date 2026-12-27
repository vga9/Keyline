import Foundation

/// Usage-page-aware decoder for element-level HID input values forwarded by
/// the root helper. The legacy Consumer raw report path remains separate in
/// `HIDRemoteReportDecoder`; unsupported values here are safely ignored and
/// counted, never reinterpreted as Consumer index bytes.
enum HIDRemoteUsageDecoder {
    static let genericDesktopPage: UInt32 = 0x01
    static let keyboardPage: UInt32 = 0x07
    static let consumerPage: UInt32 = 0x0C

    enum Classification: Equatable {
        case button(String)
        case modifier
        case unsupported
    }

    private static let keyboardTable: [UInt32: String] = [
        0x28: "07", // Return -> Select
        0x58: "07", // Keypad Enter -> Select
        0x29: "0B", // Escape -> Back
        0x4A: "0A", // Home
        0x4F: "06", // Right Arrow
        0x50: "05", // Left Arrow
        0x51: "04", // Down Arrow
        0x52: "03", // Up Arrow
        0x7F: "08", // Keyboard Mute
        0x80: "0C", // Keyboard Volume Up
        0x81: "0D"  // Keyboard Volume Down
    ]

    /// Generic Desktop system-control usages only. Page 0x01 usage 0x30 is
    /// the X axis (NOT Power) and is deliberately never mapped; Power is
    /// Consumer page 0x0C usage 0x30. System Power Down 0x01:0x81 is the only
    /// Generic Desktop power semantic mapped to button "01".
    private static let genericDesktopTable: [UInt32: String] = [
        0x81: "01" // System Power Down
    ]

    /// G9N9N legacy Consumer usage numbers plus standard Consumer Control
    /// aliases. Standard media volume/mute navigate to the same existing
    /// Keyline button identities; unsupported usages fall through to ignore.
    private static let consumerTable: [UInt32: String] = [
        // Legacy G9N9N Consumer report usages / existing Keyline identities.
        0x01: "01", 0x03: "03", 0x04: "04", 0x05: "05", 0x06: "06",
        0x07: "07", 0x08: "08", 0x0A: "0A", 0x0B: "0B", 0x0C: "0C",
        0x0D: "0D", 0x0E: "0E", 0x0F: "0F", 0x11: "11",
        // Standard HID Consumer page aliases.
        0x30: "01", // Power
        0x41: "07", // Menu Pick
        0x42: "03", // Menu Up
        0x43: "04", // Menu Down
        0x44: "05", // Menu Left
        0x45: "06", // Menu Right
        0x80: "07", // Selection
        0xE2: "08", // Mute
        0xE9: "0C", // Volume Increment
        0xEA: "0D", // Volume Decrement
        0x223: "0A", // AC Home
        0x224: "0B"  // AC Back
    ]

    static func classify(usagePage: UInt32, usage: UInt32) -> Classification {
        switch usagePage {
        case keyboardPage:
            if (0xE0...0xE7).contains(usage) { return .modifier }
            if let button = keyboardTable[usage] { return .button(button) }
            return .unsupported
        case consumerPage:
            if let button = consumerTable[usage] { return .button(button) }
            return .unsupported
        case genericDesktopPage:
            if let button = genericDesktopTable[usage] { return .button(button) }
            return .unsupported
        default:
            return .unsupported
        }
    }

    static func buttonID(usagePage: UInt32, usage: UInt32) -> String? {
        guard case .button(let id) = classify(usagePage: usagePage, usage: usage) else { return nil }
        return id
    }

    static func isModifier(usagePage: UInt32, usage: UInt32) -> Bool {
        classify(usagePage: usagePage, usage: usage) == .modifier
    }

    /// Pure helper documenting the modifier bitmap positions that are decoded
    /// as flags (Keyboard page usages 0xE0...0xE7), never as button indices.
    static func modifierFlags(usages: [UInt32]) -> UInt8 {
        var flags: UInt8 = 0
        for usage in usages where (0xE0...0xE7).contains(usage) {
            flags |= UInt8(1 << (usage - 0xE0))
        }
        return flags
    }
}
