import AppKit
import CoreGraphics
import IOKit.hidsystem

/// The macOS output adapter. The host, not a scheme or controller, owns lock state.
/// Standalone keyboard Caps Lock requests a native lock-state change.
final class MacKeyboardEventPoster {
    private var connection: io_connect_t = 0
    deinit { if connection != 0 { IOServiceClose(connection) } }

    private func open() -> Bool {
        if connection != 0 { return true }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        return IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connection) == KERN_SUCCESS
    }

    func capsLockState() -> Bool? {
        guard open() else { return nil }
        var locked = false
        guard IOHIDGetModifierLockState(connection, Int32(kIOHIDCapsLockState), &locked) == KERN_SUCCESS else { return nil }
        return locked
    }

    /// Check existing permission only; never prompt from a physical key callback.
    func prepareCapsLock() -> Bool {
        open() && IOHIDCheckAccess(kIOHIDRequestTypePostEvent) == kIOHIDAccessTypeGranted
    }

    func setCapsLockState(_ locked: Bool) -> kern_return_t {
        guard open() else { return KERN_FAILURE }
        return IOHIDSetModifierLockState(connection, Int32(kIOHIDCapsLockState), locked)
    }

    /// Existing event path for Caps Lock chords. Character effects are unverified.
    func post(_ event: CGEvent) {
        guard event.type == .flagsChanged, event.getIntegerValueField(.keyboardEventKeycode) == 0x39 else {
            event.post(tap: .cghidEventTap)
            return
        }
        guard prepareCapsLock() else {
            print("[KEY-OUTPUT-ERROR] Caps Lock native output unavailable; no event posted")
            return
        }
        // Preserve unrelated host flags, including physically held modifiers.
        // The prepared event supplies only this Caps transition and owned keys.
        var flags = CGEventSource.flagsState(.hidSystemState).subtracting(.maskAlphaShift)
        flags.formUnion(event.flags)
        var data = NXEventData()
        data.key.keyCode = 0x39
        // Preserve the existing compatibility API for keyboard Caps chords.
        let result = IOHIDPostEvent(connection, UInt32(NX_FLAGSCHANGED), IOGPoint(x: 0, y: 0),
            &data, UInt32(kNXEventDataVersion), UInt32(truncatingIfNeeded: flags.rawValue), IOOptionBits(kIOHIDSetGlobalEventFlags))
        if result != KERN_SUCCESS { print("[KEY-OUTPUT-ERROR] Caps Lock native request failed status=\(result)") }
        Log.detail("[KEY-NATIVE] code=57 flags=0x\(String(flags.rawValue, radix: 16)) status=\(result); target-response=unverified")
    }
}
