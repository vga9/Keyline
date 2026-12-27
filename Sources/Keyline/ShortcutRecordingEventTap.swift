import CoreGraphics
import Foundation

/// Minimal lifecycle surface for the recording event tap. Tests replace only
/// the Mach-port installation; production event delivery still goes through
/// KeyboardCaptureNSView's focused recorder and transaction.
protocol ShortcutRecordingTapHandle: AnyObject {
    var isActive: Bool { get }
    func enable() -> Bool
    func stop()
}

struct ShortcutRecordingTapCallbacks {
    let deliver: (CGEventType, CGEvent) -> Bool
    let disabled: (CGEventType) -> Void
}

enum ShortcutRecordingTapFactory {
    static func make(generation: Int, callbacks: ShortcutRecordingTapCallbacks) -> ShortcutRecordingTapHandle? {
        #if DEBUG || RECORDING_VALIDATION
        if let install = KeyboardCaptureNSView.testTapInstaller {
            return install(generation, callbacks)
        }
        guard KeyboardCaptureNSView.permitsSystemTap else { return nil }
        #endif
        return SystemShortcutRecordingTap(callbacks: callbacks)
    }
}

final class ShortcutRecordingTapCallbackBox {
    let callbacks: ShortcutRecordingTapCallbacks
    init(_ callbacks: ShortcutRecordingTapCallbacks) { self.callbacks = callbacks }

    static func retainContext(_ box: ShortcutRecordingTapCallbackBox) -> UnsafeMutableRawPointer {
        Unmanaged.passRetained(box).toOpaque()
    }

    static func releaseContext(_ pointer: UnsafeMutableRawPointer) {
        Unmanaged<ShortcutRecordingTapCallbackBox>.fromOpaque(pointer).release()
    }

    static func dispatch(type: CGEventType, event: CGEvent, context: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
        guard let context else { return Unmanaged.passUnretained(event) }
        let box = Unmanaged<ShortcutRecordingTapCallbackBox>.fromOpaque(context).takeUnretainedValue()
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            box.callbacks.disabled(type)
            return Unmanaged.passUnretained(event)
        }
        return box.callbacks.deliver(type, event) ? nil : Unmanaged.passUnretained(event)
    }
}

/// A default HID event tap inserted at the head of the HID tap list, before
/// normal application delivery and session/global shortcut taps. The callback
/// only filters synthetic input and invokes the recorder; it never blocks on
/// main-queue work itself.
final class SystemShortcutRecordingTap: ShortcutRecordingTapHandle {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var boxPointer: UnsafeMutableRawPointer?

    static func eventCallback(proxy: CGEventTapProxy?, type: CGEventType, event: CGEvent,
                              context: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
        ShortcutRecordingTapCallbackBox.dispatch(type: type, event: event, context: context)
    }

    init?(callbacks: ShortcutRecordingTapCallbacks) {
        let box = ShortcutRecordingTapCallbackBox(callbacks)
        let pointer = ShortcutRecordingTapCallbackBox.retainContext(box)
        let callback: CGEventTapCallBack = { proxy, type, event, context in
            SystemShortcutRecordingTap.eventCallback(proxy: proxy, type: type, event: event, context: context)
        }
        let mask = CGEventMask(
            (1 << 14) |
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)
        )
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: pointer
        ) else {
            ShortcutRecordingTapCallbackBox.releaseContext(pointer)
            return nil
        }
        guard let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
            CFMachPortInvalidate(tap)
            ShortcutRecordingTapCallbackBox.releaseContext(pointer)
            return nil
        }
        self.tap = tap
        self.source = source
        self.boxPointer = pointer
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    deinit { stop() }

    var isActive: Bool {
        guard let tap else { return false }
        return CFMachPortIsValid(tap) && CGEvent.tapIsEnabled(tap: tap)
    }

    func enable() -> Bool {
        guard let tap, CFMachPortIsValid(tap) else { return false }
        CGEvent.tapEnable(tap: tap, enable: true)
        return CFMachPortIsValid(tap) && CGEvent.tapIsEnabled(tap: tap)
    }

    func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap, CFMachPortIsValid(tap) { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
        if let boxPointer {
            ShortcutRecordingTapCallbackBox.releaseContext(boxPointer)
            self.boxPointer = nil
        }
    }
}
