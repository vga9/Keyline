import Carbon.HIToolbox
import CoreGraphics
import IOKit.hidsystem

enum KeyboardModifier: String, CaseIterable, Identifiable {
    case leftOption
    case rightOption
    case leftCommand
    case rightCommand
    case leftControl
    case rightControl
    case leftShift
    case rightShift
    case function

    var id: String { rawValue }

    private struct Descriptor {
        let code: CGKeyCode
        let semantic: CGEventFlags
        let side: CGEventFlags

        init(_ code: Int, _ semantic: CGEventFlags, _ side: Int32 = 0) {
            self.code = CGKeyCode(code)
            self.semantic = semantic
            self.side = CGEventFlags(rawValue: UInt64(side))
        }
    }

    // macOS virtual-key IDs and device-dependent side flags come from the SDK.
    private static let descriptors: [Self: Descriptor] = [
        .leftControl: .init(kVK_Control, .maskControl, NX_DEVICELCTLKEYMASK),
        .rightControl: .init(kVK_RightControl, .maskControl, NX_DEVICERCTLKEYMASK),
        .leftOption: .init(kVK_Option, .maskAlternate, NX_DEVICELALTKEYMASK),
        .rightOption: .init(kVK_RightOption, .maskAlternate, NX_DEVICERALTKEYMASK),
        .leftShift: .init(kVK_Shift, .maskShift, NX_DEVICELSHIFTKEYMASK),
        .rightShift: .init(kVK_RightShift, .maskShift, NX_DEVICERSHIFTKEYMASK),
        .leftCommand: .init(kVK_Command, .maskCommand, NX_DEVICELCMDKEYMASK),
        .rightCommand: .init(kVK_RightCommand, .maskCommand, NX_DEVICERCMDKEYMASK),
        .function: .init(kVK_Function, .maskSecondaryFn),
    ]
    private static let byKeyCode = Dictionary(uniqueKeysWithValues: descriptors.map { ($0.value.code, $0.key) })
    static func from(keyCode: CGKeyCode) -> Self? { byKeyCode[keyCode] }

    private struct Family {
        let left: KeyboardModifier
        let right: KeyboardModifier
        let semantic: CGEventFlags
        let sides: CGEventFlags

        init(_ left: KeyboardModifier, _ right: KeyboardModifier) {
            self.left = left
            self.right = right
            semantic = left.flag
            sides = left.sideFlag.union(right.sideFlag)
        }
    }

    // Preserve the existing order for stored modifier-only chords.
    private static let families: [Family] = [
        .init(.leftControl, .rightControl), .init(.leftOption, .rightOption),
        .init(.leftShift, .rightShift), .init(.leftCommand, .rightCommand),
    ]
    static let semanticFlags = families.reduce(CGEventFlags.maskSecondaryFn) { $0.union($1.semantic) }
    static let sideFlags = families.reduce(CGEventFlags()) { $0.union($1.sides) }
    static let supportedFlags = semanticFlags.union(sideFlags)

    static func validFlags(_ flags: CGEventFlags) -> Bool { flags == recordingFlags(flags) }

    static func recordingFlags(_ flags: CGEventFlags) -> CGEventFlags {
        var result = flags.intersection(supportedFlags)
        for family in families where !result.contains(family.semantic) { result.subtract(family.sides) }
        return result
    }

    /// Expand for output only: a legacy family-only binding still sends its
    /// historical left key, without changing what is stored or recorded.
    static func outputModifiers(_ flags: CGEventFlags) -> [KeyboardModifier] {
        var keys: [KeyboardModifier] = []
        for family in families where flags.contains(family.semantic) {
            let right = flags.contains(family.right.sideFlag)
            if !right || flags.contains(family.left.sideFlag) { keys.append(family.left) }
            if right { keys.append(family.right) }
        }
        if flags.contains(.maskSecondaryFn) { keys.append(.function) }
        return keys
    }

    /// Output owns only concrete left/right keys (and the unsided Fn key).
    /// Project their bits to family flags, so one side can release while its
    /// sibling keeps the shared semantic flag active.
    struct HeldFlags {
        private var keys = CGEventFlags()

        mutating func update(_ key: KeyboardModifier, down: Bool) {
            let bit = key.sideFlag.isEmpty ? key.flag : key.sideFlag
            if down { keys.insert(bit) } else { keys.remove(bit) }
        }

        var eventFlags: CGEventFlags {
            var result = keys
            for family in KeyboardModifier.families where !keys.isDisjoint(with: family.sides) {
                result.insert(family.semantic)
            }
            return result
        }
    }

    var title: String {
        let key: String
        let isLeft: Bool
        switch self {
        case .function: return "Fn / Globe"
        case .leftOption, .rightOption: (key, isLeft) = ("Option (⌥)", self == .leftOption)
        case .leftCommand, .rightCommand: (key, isLeft) = ("Command (⌘)", self == .leftCommand)
        case .leftControl, .rightControl: (key, isLeft) = ("Control (⌃)", self == .leftControl)
        case .leftShift, .rightShift: (key, isLeft) = ("Shift (⇧)", self == .leftShift)
        }
        // The side markers are identical in Simplified and Traditional Chinese.
        let side = AppLanguage.selected.usesEnglish ? (isLeft ? "Left" : "Right") : (isLeft ? "左" : "右")
        return side + " " + key
    }

    private var descriptor: Descriptor { Self.descriptors[self]! }
    var keyCode: CGKeyCode { descriptor.code }
    var flag: CGEventFlags { descriptor.semantic }
    var sideFlag: CGEventFlags { descriptor.side }

}

/// Shared event-origin tag; not a recognition-session controller.
enum SyntheticInputEvent {
    static let marker: Int64 = 0x4D_49_52_42 // "MIRB"
}
