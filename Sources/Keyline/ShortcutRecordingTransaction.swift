import AppKit
import CoreGraphics

/// One arm records one complete target. Once the first event of a gesture is
/// owned, every keyboard/system edge of that gesture (including repeats,
/// releases and trailing Caps Lock edges) is consumed through a bounded tail,
/// so nothing leaks to applications or global shortcuts while recording.
struct ShortcutRecordingTransaction {
    struct Update {
        var consumed = false
        var completed: RecordedShortcut? = nil
        /// A pending gesture timed out before its release; ownership ended
        /// without inventing a completion.
        var timedOut = false
    }

    /// Upper bound for an owned gesture that never reports all releases.
    static let gestureTimeout: UInt64 = 5_000_000_000
    /// Tail for Caps toggles and duplicate releases from mixed input channels.
    static let drainTimeout: UInt64 = 120_000_000

    private static let nxCapsCode = SystemMediaShortcut.Key.capsLock.rawValue

    private enum Phase { case armed, tracking, draining, ended }
    private enum Key: Hashable {
        case keyboard(UInt16)
        case system(Int)

        static func physical(_ code: UInt16) -> Key {
            if let media = ShortcutRecordingSupport.mediaKey(forVirtualKey: code) {
                return .system(media.rawValue)
            }
            return .keyboard(code)
        }
    }
    private struct Pending {
        let key: Key
        let target: RecordedShortcut
        var released: Bool
    }

    private var phase: Phase = .armed
    var isArmed: Bool { phase == .armed || phase == .tracking }
    var isTracking: Bool { phase == .tracking }
    var isDraining: Bool { phase == .draining }
    var ownsGesture: Bool { phase == .tracking || phase == .draining }
    /// Changes whenever a timer deadline is installed or cleared, so a late
    /// timer callback cannot expire a newer gesture.
    private(set) var deadlineToken: UInt64 = 0

    private var parser = ShortcutCaptureState()
    private var heldModifiers: Set<KeyboardModifier> = []
    private var pending: Pending?
    private var physicalDowns: Set<Key> = []
    private var mixedModifiers: Set<UInt16> = []
    private var trailingReleases: Set<Key> = []
    private var activeDeadline: UInt64?
    private var drainDeadline: UInt64?
    // An explicit DOWN can still produce a slow release. This is an upper
    // bound on waiting for that edge, never a blackout for subsequent keys.
    static let releaseTimeout: UInt64 = 500_000_000
    private enum CapsEdge: Hashable {
        case keyboardPress, nxPress, repeatPress, release, toggle
        var isPress: Bool { self == .keyboardPress || self == .nxPress }
    }
    private struct CapsTail {
        var presses: Set<CapsEdge> = []
        var released = false
        let began: UInt64
        var echoUntil: UInt64 { began &+ ShortcutRecordingTransaction.drainTimeout }
        var releaseUntil: UInt64 { began &+ ShortcutRecordingTransaction.releaseTimeout }
        var awaitingRelease: Bool { !presses.isEmpty && !released }

        // While the original tap still owns an explicit DOWN, a toggle is
        // its companion, even after the short cross-channel echo interval.
        // A press has stronger evidence: another DOWN on the same channel,
        // or any DOWN after release, always starts a different gesture.
        func owns(_ edge: CapsEdge, at now: UInt64) -> Bool {
            switch edge {
            case .keyboardPress, .nxPress:
                return !released && !presses.contains(edge) && now < echoUntil
            case .toggle:
                return now < echoUntil || (awaitingRelease && now < releaseUntil)
            case .repeatPress, .release:
                return true // Already bounded by the active drain deadline.
            }
        }

        mutating func observe(_ edge: CapsEdge) {
            if edge.isPress { presses.insert(edge) }
            if edge == .release { released = true }
        }
    }
    private var caps: CapsTail?
    // Scoped to one editor, including SwiftUI replacement of its NSView.
    // No event tap or completion survives cancellation.
    final class RearmGuard {
        fileprivate var ignoreToggleUntil: UInt64 = 0
        fileprivate var ignoreReleaseUntil: UInt64 = 0
    }
    var rearmGuard = RearmGuard()

    private mutating func rememberCancelledCaps() {
        // A matched UP ends the physical press, but the keyboard channel
        // may still echo a toggle. Keep only the original deadlines, never
        // a pending target or ownership of a new explicit press.
        if let caps {
            rearmGuard.ignoreToggleUntil = caps.echoUntil
            rearmGuard.ignoreReleaseUntil = caps.awaitingRelease
                ? caps.releaseUntil : caps.echoUntil
        }
    }

    var deadline: UInt64? { drainDeadline ?? activeDeadline }

    mutating func restart() {
        // A focus request while still recording cannot discard an owned DOWN.
        guard phase != .tracking else { return }
        rememberCancelledCaps()
        reset(to: .armed)
    }

    mutating func cancel() {
        rememberCancelledCaps()
        reset(to: .ended)
    }

    /// Deterministic timeout hook for fixtures and the production view timer.
    mutating func expire(at now: UInt64) -> Update {
        switch phase {
        case .tracking:
            if let deadline = activeDeadline, now >= deadline {
                reset(to: .ended)
                return Update(consumed: false, timedOut: true)
            }
        case .draining:
            if let deadline = drainDeadline, now >= deadline {
                reset(to: .ended)
            }
        default: break
        }
        return Update()
    }

    /// Expires whichever deadline is currently installed, independent of the
    /// event timestamp base. Used by the view's main-queue timeout timer.
    mutating func expireNow() -> Update {
        switch phase {
        case .tracking:
            reset(to: .ended)
            return Update(consumed: false, timedOut: true)
        case .draining:
            reset(to: .ended)
        default: break
        }
        return Update()
    }

    mutating func capture(_ event: NSEvent, allowsSystemKeys: Bool = true, receivedAt: UInt64? = nil) -> Update {
        let now = receivedAt ?? Self.timestamp(of: event)
        if phase == .tracking, let deadline = activeDeadline, now >= deadline {
            reset(to: .ended)
            return Update(consumed: false, timedOut: true)
        }
        if phase == .draining, let deadline = drainDeadline, now >= deadline {
            reset(to: .ended)
            return Update()
        }
        let edge = Self.capsEdge(event)
        if phase == .armed, rearmGuard.ignoreReleaseUntil != 0 {
            if now < rearmGuard.ignoreReleaseUntil {
                if edge == .repeatPress || edge == .release ||
                    (edge == .toggle && now < rearmGuard.ignoreToggleUntil) {
                    return Update(consumed: true)
                }
                if Self.isPassiveSystemEvent(event) { return Update() }
            }
            rearmGuard.ignoreReleaseUntil = 0
        }
        if phase == .armed || phase == .tracking, let edge,
           event.type != .systemDefined || allowsSystemKeys {
            if caps == nil, edge.isPress || edge == .toggle {
                caps = CapsTail(began: now)
            }
            caps?.observe(edge)
        }
        switch phase {
        case .armed:
            return captureFresh(event, now: now, allowsSystemKeys: allowsSystemKeys)
        case .tracking:
            return captureTracking(event, now: now, allowsSystemKeys: allowsSystemKeys)
        case .draining:
            // Only consume known releases and Caps echoes. A fresh DOWN
            // (including the same media key) ends the tail immediately.
            if event.type == .systemDefined, event.subtype.rawValue == 8,
               (event.data1 >> 8) & 0xFF == 0xB,
               trailingReleases.contains(.system((event.data1 >> 16) & 0xFFFF)) {
                return Update(consumed: true)
            }
            if event.type == .keyUp, trailingReleases.contains(.physical(event.keyCode)) {
                return Update(consumed: true)
            }
            if var tail = caps, let edge {
                guard tail.owns(edge, at: now) else {
                    reset(to: .ended)
                    return Update()
                }
                tail.observe(edge)
                caps = tail
                if edge == .release {
                    if now >= tail.echoUntil {
                        reset(to: .ended)
                    } else if drainDeadline != tail.echoUntil {
                        drainDeadline = tail.echoUntil
                        deadlineToken &+= 1
                    }
                } else if edge.isPress && drainDeadline == tail.echoUntil {
                    drainDeadline = now &+ Self.releaseTimeout
                    deadlineToken &+= 1
                }
                return Update(consumed: true)
            }
            // Non-recordable system events (including the extra metadata event
            // observed around physical Caps Lock) pass through but do not end
            // the Caps tail before its documented trailing edges arrive.
            if Self.isPassiveSystemEvent(event) { return Update() }
            reset(to: .ended)
            return Update()
        case .ended:
            return Update()
        }
    }

    private mutating func captureFresh(_ event: NSEvent, now: UInt64, allowsSystemKeys: Bool) -> Update {
        switch event.type {
        case .keyDown:
            if !allowsSystemKeys, ShortcutRecordingSupport.mediaKey(forVirtualKey: event.keyCode) != nil { return Update() }
            guard !event.isARepeat else { return Update() }
            guard let target = parser.capture(event) else { return Update() }
            if event.keyCode == 0x39 { return finish(target, now: now) }
            pending = Pending(key: .physical(event.keyCode), target: target, released: false)
            physicalDowns.insert(.physical(event.keyCode))
            beginTracking(now: now)
            return Update(consumed: true)
        case .keyUp:
            return Update()
        case .flagsChanged:
            if event.keyCode == 0x39 {
                guard let target = parser.capture(event) else { return Update() }
                return finish(target, now: now)
            }
            guard let modifier = ShortcutRecordingSupport.modifier(for: event.keyCode) else { return Update() }
            guard Self.modifierIsDown(modifier, event: event, owned: false) else { return Update() }
            heldModifiers.insert(modifier)
            _ = parser.capture(event) // Sample only a DOWN; never read a partially released chord as a new peak.
            beginTracking(now: now)
            return Update(consumed: true)
        case .systemDefined:
            guard allowsSystemKeys, event.subtype.rawValue == 8 else { return Update() }
            let code = (event.data1 >> 16) & 0xFFFF
            let phase = (event.data1 >> 8) & 0xFF
            guard phase == 0xA, event.data1 & 1 == 0 else { return Update() } // UPs/repeats are not new inputs
            guard let target = parser.capture(event) else { return Update() }
            // NX4 is a lock toggle. A head tap may receive no further event.
            if code == Self.nxCapsCode { return finish(target, now: now) }
            pending = Pending(key: .system(code), target: target, released: false)
            physicalDowns.insert(.system(code))
            beginTracking(now: now)
            return Update(consumed: true)
        default:
            return Update()
        }
    }

    private mutating func captureTracking(_ event: NSEvent, now: UInt64, allowsSystemKeys: Bool) -> Update {
        switch event.type {
        case .keyDown:
            if !allowsSystemKeys, ShortcutRecordingSupport.mediaKey(forVirtualKey: event.keyCode) != nil { return Update() }
            let key = Key.physical(event.keyCode)
            if event.keyCode == 0x39 {
                if pending == nil, let target = parser.capture(event) {
                    pending = Pending(key: key, target: target, released: true)
                }
                return tryCompletePending(now: now)
            }
            if let modifier = ShortcutRecordingSupport.modifier(for: event.keyCode) {
                // Mixed flagsChanged + keyDown/keyUp hardware paths still belong
                // to the same physical modifier key.
                if heldModifiers.contains(modifier) {
                    mixedModifiers.insert(event.keyCode)
                } else {
                    physicalDowns.insert(key)
                }
                return Update(consumed: true)
            }
            if let current = pending {
                // Any secondary target edge while a gesture is owned is drained,
                // never leaked to the OS or a global shortcut. Repeats never
                // create or reopen a physical down after its release.
                if !event.isARepeat {
                    physicalDowns.insert(key)
                    if current.key == key { pending?.released = false }
                }
                return Update(consumed: true)
            }
            guard !event.isARepeat else { return Update(consumed: true) }
            if let target = parser.capture(event) {
                pending = Pending(key: key, target: target, released: false)
                physicalDowns.insert(key)
            }
            return Update(consumed: true)
        case .keyUp:
            if !allowsSystemKeys, ShortcutRecordingSupport.mediaKey(forVirtualKey: event.keyCode) != nil { return Update() }
            let key = Key.physical(event.keyCode)
            if physicalDowns.remove(key) != nil, case .system = key { trailingReleases.insert(key) }
            if pending?.key == key { pending?.released = true }
            mixedModifiers.remove(event.keyCode)
            if pending == nil, heldModifiers.isEmpty, physicalDowns.isEmpty,
               let target = parser.finishModifierGesture() {
                return finish(.keyboard(target), now: now)
            }
            return tryCompletePending(now: now)
        case .flagsChanged:
            if event.keyCode == 0x39 {
                if pending == nil, !heldModifiers.isEmpty {
                    guard let target = parser.capture(event) else { return Update(consumed: true) }
                    pending = Pending(key: .keyboard(0x39), target: target, released: true)
                }
                return tryCompletePending(now: now)
            }
            guard let modifier = ShortcutRecordingSupport.modifier(for: event.keyCode) else { return Update() }
            let owned = heldModifiers.contains(modifier)
            let down = Self.modifierIsDown(modifier, event: event, owned: owned)
            if down {
                if !owned {
                    heldModifiers.insert(modifier)
                    if pending == nil { _ = parser.capture(event) } // Sample only a new DOWN before a main target exists.
                }
                return Update(consumed: true)
            }
            let physical = physicalDowns.remove(.keyboard(event.keyCode)) != nil
            guard owned || physical else {
                // An upstream modifier release is consumed from the system but
                // never added to this gesture or allowed to edit its target.
                return Update(consumed: true)
            }
            heldModifiers.remove(modifier)
            if mixedModifiers.remove(event.keyCode) != nil || physical {
                trailingReleases.insert(.keyboard(event.keyCode))
            }
            if pending?.key == .keyboard(event.keyCode) {
                pending?.released = true
            }
            if pending == nil, heldModifiers.isEmpty {
                if physicalDowns.isEmpty, let target = parser.finishModifierGesture() {
                    return finish(.keyboard(target), now: now)
                }
                return Update(consumed: true)
            }
            if pending != nil { return tryCompletePending(now: now) }
            return Update(consumed: true)
        case .systemDefined:
            guard allowsSystemKeys, event.subtype.rawValue == 8 else { return Update() }
            let code = (event.data1 >> 16) & 0xFFFF
            let nxPhase = (event.data1 >> 8) & 0xFF
            guard nxPhase == 0xA || nxPhase == 0xB else { return Update() }
            let key = Key.system(code)
            if nxPhase == 0xA {
                let isRepeat = event.data1 & 1 != 0
                if isRepeat { return Update(consumed: true) }
                if code == Self.nxCapsCode {
                    // A toggle adds no outstanding UP. Existing keys still own
                    // their releases, including modifiers held across Caps.
                    if pending == nil, let target = parser.capture(event) {
                        pending = Pending(key: key, target: target, released: true)
                    }
                    return tryCompletePending(now: now)
                }
                if pending == nil {
                    if let target = parser.capture(event) {
                        pending = Pending(key: key, target: target, released: false)
                        physicalDowns.insert(key)
                    }
                } else {
                    physicalDowns.insert(key)
                    if pending?.key == key { pending?.released = false }
                }
                return Update(consumed: true)
            }
            if physicalDowns.remove(key) != nil { trailingReleases.insert(key) }
            if pending?.key == key { pending?.released = true }
            return tryCompletePending(now: now)
        default:
            return Update()
        }
    }

    private mutating func tryCompletePending(now: UInt64) -> Update {
        guard let pending, pending.released, heldModifiers.isEmpty, physicalDowns.isEmpty else {
            return Update(consumed: true)
        }
        return finish(pending.target, now: now)
    }

    private mutating func beginTracking(now: UInt64) {
        phase = .tracking
        activeDeadline = now &+ Self.gestureTimeout
        deadlineToken &+= 1
    }

    private mutating func finish(_ target: RecordedShortcut, now: UInt64) -> Update {
        if caps != nil || !trailingReleases.isEmpty {
            let releases = trailingReleases
            let tail = caps
            reset(to: .draining)
            trailingReleases = releases
            caps = tail
            let mixedModifier = releases.contains { key in
                if case .keyboard = key { return true }
                return false
            }
            drainDeadline = now &+ (tail?.awaitingRelease == true || mixedModifier ? Self.releaseTimeout : Self.drainTimeout)
            deadlineToken &+= 1
        } else {
            reset(to: .ended)
        }
        return Update(consumed: true, completed: target)
    }

    private mutating func reset(to newPhase: Phase) {
        phase = newPhase
        parser = ShortcutCaptureState()
        heldModifiers.removeAll()
        pending = nil
        physicalDowns.removeAll()
        mixedModifiers.removeAll()
        trailingReleases.removeAll()
        activeDeadline = nil
        drainDeadline = nil
        caps = nil
        deadlineToken &+= 1
    }

    private static func capsEdge(_ event: NSEvent) -> CapsEdge? {
        switch event.type {
        case .keyDown where event.keyCode == 0x39: return event.isARepeat ? .repeatPress : .keyboardPress
        case .keyUp where event.keyCode == 0x39: return .release
        case .flagsChanged where event.keyCode == 0x39: return .toggle
        case .systemDefined:
            guard event.subtype.rawValue == 8, (event.data1 >> 16) & 0xFFFF == nxCapsCode else { return nil }
            switch (event.data1 >> 8) & 0xFF {
            case 0xA: return event.data1 & 1 == 0 ? .nxPress : .repeatPress
            case 0xB: return .release
            default: return nil
            }
        default: return nil
        }
    }

    private static func isPassiveSystemEvent(_ event: NSEvent) -> Bool {
        // Do not inspect or interpret undocumented subtype/data fields; only
        // keep them outside the Caps tail decision while passing them through.
        event.type == .systemDefined && event.subtype.rawValue != 8
    }

    private static func modifierIsDown(_ modifier: KeyboardModifier, event: NSEvent, owned: Bool) -> Bool {
        let flags = event.cgEvent?.flags ?? CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
        let familySides = KeyboardModifier.allCases.filter { $0.flag == modifier.flag }
            .reduce(into: CGEventFlags()) { $0.formUnion($1.sideFlag) }
        if !flags.contains(modifier.flag) { return false }
        if modifier.sideFlag.isEmpty { return true }
        if !flags.intersection(familySides).isEmpty { return flags.contains(modifier.sideFlag) }
        return !owned // Side-less flagsChanged toggles the event's key, not its whole family.
    }

    private static func timestamp(of event: NSEvent) -> UInt64 {
        let seconds = event.timestamp
        if seconds > 0 { return UInt64(seconds * 1_000_000_000) }
        return event.cgEvent?.timestamp ?? 0
    }
}
