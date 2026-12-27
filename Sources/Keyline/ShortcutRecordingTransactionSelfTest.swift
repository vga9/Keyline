#if DEBUG || RECORDING_VALIDATION
import AppKit
import CoreGraphics

@MainActor
enum ShortcutRecordingTransactionSelfTest {
    static func run() -> Bool {
        var checks = 0, failures = 0
        func check(_ result: @autoclosure () -> Bool, _ name: String) {
            checks += 1
            if !result() {
                failures += 1
                FileHandle.standardError.write(Data("[SHORTCUT-TRANSACTION] FAIL \(name)\n".utf8))
            }
        }
        func event(_ type: CGEventType, _ key: UInt16, _ flags: CGEventFlags = [], timestamp: UInt64 = 0,
                   isRepeat: Bool = false) -> NSEvent {
            let raw = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: type != .keyUp)!
            raw.type = type; raw.flags = flags; raw.timestamp = timestamp
            if type == .keyDown { raw.setIntegerValueField(.keyboardEventAutorepeat, value: isRepeat ? 1 : 0) }
            return NSEvent(cgEvent: raw)!
        }
        func target(_ key: UInt16, _ flags: CGEventFlags = []) -> RecordedShortcut {
            .keyboard(ShortcutRecordingSupport.make(keyCode: key, flags: flags))
        }
        let fn = KeyboardModifier.function.keyCode
        let fnFlags = CGEventFlags.maskSecondaryFn
        let coalesced = CGEventFlags(rawValue: 0x100)
        let unknown: UInt16 = 179
        do {
            var transaction = ShortcutRecordingTransaction()
            let down = transaction.capture(event(.flagsChanged, fn, fnFlags.union(coalesced), timestamp: 3_000_000))
            let up = transaction.capture(event(.flagsChanged, fn, coalesced, timestamp: 6_000_000))
            let extraDown = transaction.capture(event(.keyDown, unknown, coalesced, timestamp: 6_000_000))
            let extraUp = transaction.capture(event(.keyUp, unknown, coalesced, timestamp: 6_000_000))
            check(down.consumed && down.completed == nil && up.consumed && up.completed == target(fn),
                  "Fn-only completes on the original flags UP")
            check(!extraDown.consumed && !extraUp.consumed && extraDown.completed == nil && extraUp.completed == nil,
                  "same-timestamp subsequent key cannot overwrite a completed Fn transaction")
            transaction.restart()
            let orphanRepeat = transaction.capture(event(.keyDown, unknown, isRepeat: true))
            let secondDown = transaction.capture(event(.keyDown, unknown))
            let secondUp = transaction.capture(event(.keyUp, unknown))
            check(!orphanRepeat.consumed && orphanRepeat.completed == nil, "an orphan repeat is not an input")
            check(secondDown.consumed && secondDown.completed == nil && secondUp.consumed && secondUp.completed == target(unknown),
                  "explicit rearm records a legitimate standalone 179 after its UP")
        }
        do {
            var transaction = ShortcutRecordingTransaction()
            let h: UInt16 = 4
            let left = KeyboardModifier.leftShift, right = KeyboardModifier.rightShift
            let leftFlags = left.flag.union(left.sideFlag)
            let both = leftFlags.union(right.sideFlag)
            let all = both.union(fnFlags)
            _ = transaction.capture(event(.flagsChanged, fn, fnFlags))
            _ = transaction.capture(event(.flagsChanged, left.keyCode, leftFlags.union(fnFlags)))
            _ = transaction.capture(event(.flagsChanged, right.keyCode, all))
            let down = transaction.capture(event(.keyDown, h, all))
            let repeatDown = transaction.capture(event(.keyDown, h, all, isRepeat: true))
            let unrelated = transaction.capture(event(.keyDown, unknown, all))
            let unrelatedUp = transaction.capture(event(.keyUp, unknown, all))
            let hUp = transaction.capture(event(.keyUp, h, all))
            let rightUp = transaction.capture(event(.flagsChanged, right.keyCode, leftFlags.union(fnFlags)))
            let fnUp = transaction.capture(event(.flagsChanged, fn, leftFlags))
            let leftUp = transaction.capture(event(.flagsChanged, left.keyCode))
            check(down.consumed && repeatDown.consumed && unrelated.consumed && unrelatedUp.consumed
                  && hUp.consumed && rightUp.consumed && fnUp.consumed && leftUp.consumed,
                  "Fn+H with both sides consumes all DOWN/repeat/UP edges through final release")
            check(unrelated.completed == nil && unrelatedUp.completed == nil,
                  "a secondary key inside the owned gesture is drained without replacing the target")
            check([down, repeatDown, unrelated, unrelatedUp, hUp, rightUp, fnUp].allSatisfy { $0.completed == nil }
                  && leftUp.completed == target(h, all), "Fn+H and sides complete exactly once after all owned releases")
        }
        do {
            var transaction = ShortcutRecordingTransaction()
            let modifier = KeyboardModifier.rightCommand
            let flags = modifier.flag.union(modifier.sideFlag)
            let media = SystemMediaShortcut(key: .init(rawValue: 0x3E7)!, flags: flags.rawValue)
            let down = media.makeNSEvent(down: true)!, up = media.makeNSEvent(down: false)!
            check(!transaction.capture(down, allowsSystemKeys: false).consumed,
                  "inactive system recording path leaves the system key alone")
            _ = transaction.capture(event(.flagsChanged, modifier.keyCode, flags))
            let mediaDown = transaction.capture(down)
            let repeatDown = transaction.capture(media.makeNSEvent(down: true, isRepeat: true)!)
            let unrelatedUp = transaction.capture(SystemMediaShortcut(key: .volumeUp).makeNSEvent(down: false)!)
            let modifierUp = transaction.capture(event(.flagsChanged, modifier.keyCode))
            let mediaUp = transaction.capture(up)
            check(unrelatedUp.consumed && unrelatedUp.completed == nil
                  && mediaDown.consumed && repeatDown.consumed && modifierUp.consumed && mediaUp.consumed,
                  "system-key drain waits for the matching NX release and consumes unrelated NX edges/repeats")
            check([mediaDown, repeatDown, modifierUp].allSatisfy { $0.completed == nil } && mediaUp.completed == .media(media),
                  "unnamed system key and right modifier complete only when both released")
        }
        do {
            var transaction = ShortcutRecordingTransaction()
            _ = transaction.capture(event(.keyDown, 1))
            transaction.cancel()
            let staleUp = transaction.capture(event(.keyUp, 1))
            let off = transaction.capture(event(.keyDown, 4))
            check(!staleUp.consumed && staleUp.completed == nil && !off.consumed && off.completed == nil,
                  "cancel/blur clears drain and cannot commit stale edges")
            transaction.restart()
            let preheld = CGEventFlags.maskShift
            let newDown = transaction.capture(event(.keyDown, 4, preheld))
            let newUp = transaction.capture(event(.keyUp, 4, preheld))
            check(newDown.completed == nil && newUp.completed == target(4, preheld),
                  "explicit rearm does not wait for a modifier pressed before recording")
        }
        do {
            var transaction = ShortcutRecordingTransaction()
            let caps = transaction.capture(event(.flagsChanged, 0x39, [.maskAlphaShift]))
            check(caps.consumed && caps.completed == target(0x39), "Caps flagsChanged logical toggle completes atomically")
            transaction.restart()
            _ = transaction.capture(event(.flagsChanged, fn, fnFlags))
            let capsWithFn = transaction.capture(event(.flagsChanged, 0x39, [.maskAlphaShift, .maskSecondaryFn]))
            let fnUp = transaction.capture(event(.flagsChanged, fn))
            check(capsWithFn.consumed && capsWithFn.completed == nil && fnUp.completed == target(0x39, fnFlags),
                  "Caps chord still waits for an owned momentary modifier")
        }
        do {
            var transaction = ShortcutRecordingTransaction()
            let media = SystemMediaShortcut(key: .playPause)
            let down = transaction.capture(media.makeNSEvent(down: true)!)
            transaction.restart()
            let repeatDown = transaction.capture(media.makeNSEvent(down: true, isRepeat: true)!)
            check(down.consumed && down.completed == nil && repeatDown.consumed && repeatDown.completed == nil,
                  "missing UP and in-session clicks never auto-commit or abandon an owned edge")
            transaction.cancel()
            check(!transaction.capture(media.makeNSEvent(down: false)!).consumed,
                  "a no-UP source can be cancelled without inventing a release")
        }
        do {
            var transaction = ShortcutRecordingTransaction()
            let preheldCommand = KeyboardModifier.rightCommand
            let command = preheldCommand.flag.union(preheldCommand.sideFlag)
            let ownedShift = KeyboardModifier.leftShift
            let chord = command.union(ownedShift.flag).union(ownedShift.sideFlag)
            let shiftDown = transaction.capture(event(.flagsChanged, ownedShift.keyCode, chord))
            let shiftUp = transaction.capture(event(.flagsChanged, ownedShift.keyCode, command))
            let commandUp = transaction.capture(event(.flagsChanged, preheldCommand.keyCode))
            check(shiftDown.consumed && shiftDown.completed == nil && shiftUp.consumed
                  && shiftUp.completed == target(ownedShift.keyCode, chord),
                  "owned Shift UP completes a modifier chord even when a preheld Cmd is still down")
            check(!commandUp.consumed && commandUp.completed == nil,
                  "an upstream Cmd release is not owned and cannot edit the result")
        }
        do {
            let caps = SystemMediaShortcut(key: .capsLock)
            let a = caps.makeNSEvent(down: true)!
            let b = caps.makeNSEvent(down: false)!
            let ms: UInt64 = 1_000_000
            var fast = ShortcutRecordingTransaction()
            let first = fast.capture(a, receivedAt: 0)
            let up = fast.capture(b, receivedAt: 20 * ms)
            let second = fast.capture(a, receivedAt: 90 * ms)
            check(first.consumed && up.consumed && !second.consumed && second.completed == nil,
                  "NX4 A/B/A at 0/20/90 ms passes the next press")
            var slow = ShortcutRecordingTransaction()
            _ = slow.capture(a, receivedAt: 0)
            let delayed = slow.capture(b, receivedAt: 150 * ms)
            check(delayed.consumed && delayed.completed == nil,
                  "NX4 B at 150 ms still releases the owned A")
            var cancelled = ShortcutRecordingTransaction()
            _ = cancelled.capture(a, receivedAt: 0)
            cancelled.cancel()
            cancelled.restart()
            let echo = cancelled.capture(event(.flagsChanged, 0x39), receivedAt: 20 * ms)
            let fresh = cancelled.capture(event(.keyDown, 4), receivedAt: 30 * ms)
            let released = cancelled.capture(event(.keyUp, 4), receivedAt: 40 * ms)
            check(echo.consumed && echo.completed == nil && fresh.consumed && released.completed == target(4),
                  "cancel/rearm ignores a 20 ms Caps echo and records the next key")
            var afterPair = ShortcutRecordingTransaction()
            _ = afterPair.capture(a, receivedAt: 0)
            _ = afterPair.capture(b, receivedAt: 10 * ms)
            afterPair.cancel()
            afterPair.restart()
            let oldToggle = afterPair.capture(event(.flagsChanged, 0x39), receivedAt: 20 * ms)
            let newA = afterPair.capture(event(.keyDown, 0), receivedAt: 30 * ms)
            let newAUp = afterPair.capture(event(.keyUp, 0), receivedAt: 40 * ms)
            check(oldToggle.consumed && oldToggle.completed == nil && newA.consumed &&
                  newAUp.consumed && newAUp.completed == target(0),
                  "NX4 A/B then cancel/rearm drains a 20 ms echo and records A at 30 ms")
            var lateToggle = ShortcutRecordingTransaction()
            let nx = lateToggle.capture(a, receivedAt: 0)
            let toggle = lateToggle.capture(event(.flagsChanged, 0x39), receivedAt: 150 * ms)
            let lateB = lateToggle.capture(b, receivedAt: 180 * ms)
            let nextA = lateToggle.capture(event(.keyDown, 0), receivedAt: 190 * ms)
            check(nx.completed == .media(caps) && toggle.consumed && toggle.completed == nil &&
                  lateB.consumed && lateB.completed == nil && !nextA.consumed,
                  "owned NX4 A consumes its 150 ms toggle and 180 ms B, passes next A")
            for fresh in [a, event(.keyDown, 0x39)] {
                var newPress = ShortcutRecordingTransaction()
                _ = newPress.capture(a, receivedAt: 0)
                _ = newPress.capture(b, receivedAt: 10 * ms)
                newPress.cancel()
                newPress.restart()
                let explicit = newPress.capture(fresh, receivedAt: 20 * ms)
                check(explicit.consumed && explicit.completed != nil, "paired cancellation allows a fresh explicit Caps DOWN")
            }
            var ended = ShortcutRecordingTransaction()
            _ = ended.capture(a, receivedAt: 0)
            _ = ended.capture(b, receivedAt: 10 * ms)
            ended.cancel()
            ended.restart()
            let later = ended.capture(event(.flagsChanged, 0x39), receivedAt: 120 * ms)
            check(later.completed == target(0x39), "paired cancellation preserves the original echo deadline")
            var open = ShortcutRecordingTransaction()
            _ = open.capture(a, receivedAt: 0)
            _ = open.capture(event(.flagsChanged, 0x39), receivedAt: 150 * ms)
            check(!open.capture(a, receivedAt: 160 * ms).consumed,
                  "a slow toggle cannot hide a subsequent explicit press")
            var finite = ShortcutRecordingTransaction()
            _ = finite.capture(a, receivedAt: 0)
            _ = finite.capture(event(.flagsChanged, 0x39), receivedAt: 490 * ms)
            check(!finite.capture(b, receivedAt: 500 * ms).consumed && !finite.ownsGesture,
                  "a late toggle does not extend the original release deadline")
            var onlyDown = ShortcutRecordingTransaction()
            let raw = onlyDown.capture(event(.keyDown, 0x39), receivedAt: 0)
            let next = onlyDown.capture(event(.keyDown, 4), receivedAt: 200 * ms)
            check(raw.consumed && !next.consumed && (raw.completed ?? next.completed) == target(0x39)
                  && !onlyDown.expire(at: 5_000 * ms).timedOut,
                  "keyboard Caps DOWN alone passes a 200 ms ordinary press without timeout")
        }
        for nx in [false, true] {
            let caps = SystemMediaShortcut(key: .capsLock)
            let down = nx ? caps.makeNSEvent(down: true)! : event(.keyDown, 0x39)
            let up = nx ? caps.makeNSEvent(down: false)! : event(.keyUp, 0x39)
            let repeated = nx ? caps.makeNSEvent(down: true, isRepeat: true)! : event(.keyDown, 0x39, isRepeat: true)
            var tx = ShortcutRecordingTransaction()
            _ = tx.capture(down, receivedAt: 0)
            let rep = tx.capture(repeated, receivedAt: 130_000_000)
            let slow = tx.capture(up, receivedAt: 350_000_000)
            let next = tx.capture(down, receivedAt: 351_000_000)
            check(rep.consumed && slow.consumed && !next.consumed && slow.completed == nil,
                  "repeat does not replace a slow Caps release or consume a new press")
            tx.restart()
            _ = tx.capture(down, receivedAt: 0)
            _ = tx.capture(up, receivedAt: 20_000_000)
            check(!tx.capture(down, receivedAt: 90_000_000).consumed, "rapid second Caps press passes")
            tx.restart()
            _ = tx.capture(down, receivedAt: 0)
            tx.cancel()
            tx.restart()
            let newPress = tx.capture(down, receivedAt: 20_000_000)
            check(newPress.consumed && newPress.completed != nil, "rearm accepts an explicit new press")
            tx.cancel()
            tx.restart()
            let newToggle = tx.capture(event(.flagsChanged, 0x39), receivedAt: 200_000_000)
            check(newToggle.completed == target(0x39), "cancel echo guard expires for flags-only keyboards")
            var sameChannel = ShortcutRecordingTransaction()
            _ = sameChannel.capture(down, receivedAt: 0)
            check(!sameChannel.capture(down, receivedAt: 90_000_000).consumed,
                  "a non-repeat second press on the same channel is fresh even if UP was missing")
            var cancelled = ShortcutRecordingTransaction()
            _ = cancelled.capture(down, receivedAt: 0)
            cancelled.cancel()
            cancelled.restart()
            let stale = cancelled.capture(up, receivedAt: 150_000_000)
            check(stale.consumed && stale.completed == nil && cancelled.isArmed,
                  "late release after cancellation does not start a new recording")
            var bounded = ShortcutRecordingTransaction()
            _ = bounded.capture(down, receivedAt: 0)
            _ = bounded.capture(repeated, receivedAt: 450_000_000)
            let expiry = bounded.expire(at: ShortcutRecordingTransaction.releaseTimeout)
            check(!expiry.timedOut && !bounded.ownsGesture, "repeat cannot extend a missing Caps release indefinitely")
        }
        do {
            // Caps Lock flagsChanged logical toggle: complete once, then own
            // trailing keyDown/keyUp/flagsChanged edges for the bounded drain.
            var transaction = ShortcutRecordingTransaction()
            let caps = event(.flagsChanged, 0x39, [.maskAlphaShift], timestamp: 100)
            let first = transaction.capture(caps)
            check(first.consumed && first.completed == target(0x39) && transaction.isDraining && !transaction.isArmed,
                  "Caps flagsChanged completes once and enters whole-gesture drain")
            let trailingDown = transaction.capture(event(.keyDown, 0x39, [.maskAlphaShift], timestamp: 200))
            let trailingUp = transaction.capture(event(.keyUp, 0x39, [.maskAlphaShift], timestamp: 300))
            let trailingFlags = transaction.capture(event(.flagsChanged, 0x39, [.maskAlphaShift], timestamp: 400))
            check(trailingDown.consumed && trailingUp.consumed && trailingFlags.consumed
                  && [trailingDown, trailingUp, trailingFlags].allSatisfy { $0.completed == nil },
                  "Caps same-gesture trailing edges are consumed and never commit a second target")
            let afterDrain = transaction.capture(event(.keyDown, 1, timestamp: 100 + ShortcutRecordingTransaction.drainTimeout))
            check(!afterDrain.consumed && afterDrain.completed == nil,
                  "bounded Caps drain ends at its deadline and passes a later new event once")
            let staleCapsUp = transaction.capture(event(.keyUp, 0x39, timestamp: 200 + ShortcutRecordingTransaction.drainTimeout))
            check(!staleCapsUp.consumed && staleCapsUp.completed == nil,
                  "Caps residual after drain end is passed without a second commit")
        }
        do {
            // Caps drain owns only same-key trailing edges; the next independent
            // key ends the tail immediately and passes through unconsumed.
            var transaction = ShortcutRecordingTransaction()
            let first = transaction.capture(event(.flagsChanged, 0x39, [.maskAlphaShift], timestamp: 100))
            let drainingAfterToggle = transaction.isDraining
            let nextDown = transaction.capture(event(.keyDown, 4, timestamp: 200))
            let nextUp = transaction.capture(event(.keyUp, 4, timestamp: 300))
            let lateCaps = transaction.capture(event(.flagsChanged, 0x39, [], timestamp: 400))
            check(first.consumed && first.completed == target(0x39) && drainingAfterToggle,
                  "Caps toggle starts same-key drain")
            check(!nextDown.consumed && nextDown.completed == nil && !transaction.isDraining && !transaction.isArmed,
                  "next unrelated key within Caps tail is not swallowed and ends the drain")
            check(!nextUp.consumed && nextUp.completed == nil && !lateCaps.consumed && lateCaps.completed == nil,
                  "after drain ends, later key/Caps edges pass through without a second commit")

            var nx = ShortcutRecordingTransaction()
            _ = nx.capture(event(.flagsChanged, 0x39, [.maskAlphaShift], timestamp: 100))
            let nxNext = nx.capture(SystemMediaShortcut(key: .volumeUp).makeNSEvent(down: true)!)
            check(!nxNext.consumed && nxNext.completed == nil && !nx.isDraining,
                  "next NX system key within Caps tail is not swallowed either")
        }
        do {
            // Caps keyDown/keyUp pair and mixed flagsChanged sequence.
            var transaction = ShortcutRecordingTransaction()
            let down = transaction.capture(event(.keyDown, 0x39))
            let up = transaction.capture(event(.keyUp, 0x39))
            check(down.consumed && down.completed == target(0x39) && up.consumed && up.completed == nil
                  && transaction.isDraining, "Caps keyDown/keyUp records its keyboard identity and drains trailing edges")
            let mixedFlags = transaction.capture(event(.flagsChanged, 0x39, [.maskAlphaShift]))
            check(mixedFlags.consumed && mixedFlags.completed == nil, "Caps mixed flagsChanged after key pair is drained")

            var mixed = ShortcutRecordingTransaction()
            let flags = mixed.capture(event(.flagsChanged, 0x39, [.maskAlphaShift]))
            let mixedDown = mixed.capture(event(.keyDown, 0x39, [.maskAlphaShift]))
            let mixedUp = mixed.capture(event(.keyUp, 0x39, [.maskAlphaShift]))
            let mixedRepeat = mixed.capture(event(.flagsChanged, 0x39, [.maskAlphaShift]))
            check(flags.consumed && flags.completed == target(0x39) && mixedDown.consumed && mixedUp.consumed
                  && mixedRepeat.consumed && mixedDown.completed == nil && mixedUp.completed == nil && mixedRepeat.completed == nil,
                  "Caps flagsChanged followed by keyDown/keyUp pair stays one owned gesture")

            var paired = ShortcutRecordingTransaction()
            let pairA = paired.capture(event(.flagsChanged, 0x39, [.maskAlphaShift]))
            let pairB = paired.capture(event(.flagsChanged, 0x39, []))
            check(pairA.consumed && pairA.completed == target(0x39) && pairB.consumed && pairB.completed == nil,
                  "a paired Caps flagsChanged edge is drained without double completion")
        }
        do {
            // Pending ordinary key followed by Caps: consume the Caps edge
            // without replacing the pending target, then drain residual Caps.
            var transaction = ShortcutRecordingTransaction()
            let h: UInt16 = 4
            let down = transaction.capture(event(.keyDown, h))
            let capsDown = transaction.capture(event(.flagsChanged, 0x39, [.maskAlphaShift]))
            let capsKeyDown = transaction.capture(event(.keyDown, 0x39, [.maskAlphaShift]))
            let capsKeyUp = transaction.capture(event(.keyUp, 0x39, [.maskAlphaShift]))
            let hUp = transaction.capture(event(.keyUp, h))
            check(down.consumed && capsDown.consumed && capsDown.completed == nil
                  && capsKeyDown.consumed && capsKeyUp.consumed && capsKeyUp.completed == nil,
                  "Caps pressed while another key is pending is consumed without replacing the target")
            check(hUp.consumed && hUp.completed == target(h) && transaction.isDraining,
                  "pending key completes its own target only after its release, then drains Caps tail")
            let trailingCaps = transaction.capture(event(.flagsChanged, 0x39, []))
            check(trailingCaps.consumed && trailingCaps.completed == nil,
                  "Caps tail after pending key completion is still consumed")
        }
        do {
            // A new modifier down during pending belongs to the gesture and
            // delays completion until it is released.
            var transaction = ShortcutRecordingTransaction()
            let h: UInt16 = 4
            let shift = KeyboardModifier.leftShift
            let chord = shift.flag.union(shift.sideFlag)
            _ = transaction.capture(event(.keyDown, h))
            let shiftDown = transaction.capture(event(.flagsChanged, shift.keyCode, chord))
            let hUp = transaction.capture(event(.keyUp, h, chord))
            let shiftUp = transaction.capture(event(.flagsChanged, shift.keyCode, []))
            check(shiftDown.consumed && shiftDown.completed == nil && hUp.consumed && hUp.completed == nil,
                  "modifier pressed during pending is consumed and waits for its own release")
            check(shiftUp.consumed && shiftUp.completed == target(h),
                  "pending target completes after the late owned modifier releases")
        }
        do {
            // Missing UP: bounded gesture timeout abandons ownership without
            // inventing a completion and never wedges the transaction.
            let h: UInt16 = 4
            var transaction = ShortcutRecordingTransaction()
            let media = SystemMediaShortcut(key: .playPause)
            let down = transaction.capture(media.makeNSEvent(down: true)!)
            transaction.restart()
            let repeatDown = transaction.capture(media.makeNSEvent(down: true, isRepeat: true)!)
            let expired = transaction.expire(at: ShortcutRecordingTransaction.gestureTimeout)
            check(down.consumed && down.completed == nil && repeatDown.consumed && repeatDown.completed == nil,
                  "in-session restart cannot abandon an owned DOWN/repeat edge")
            check(expired.timedOut && expired.completed == nil && !expired.consumed && !transaction.isArmed && !transaction.ownsGesture,
                  "bounded timeout ends a missing-UP gesture without auto-committing")
            let staleUp = transaction.capture(media.makeNSEvent(down: false)!)
            check(!staleUp.consumed && staleUp.completed == nil,
                  "a late release after timeout passes through once and cannot complete")
            transaction.restart()
            let fresh = transaction.capture(event(.keyDown, h))
            check(fresh.consumed && transaction.isTracking, "explicit restart after timeout arms a fresh gesture")
        }
        do {
            // Cancel/blur during drain ends ownership; residual edges pass once
            // and cannot commit a second target.
            var transaction = ShortcutRecordingTransaction()
            let completed = transaction.capture(event(.flagsChanged, 0x39, [.maskAlphaShift]))
            transaction.cancel()
            let residual = transaction.capture(event(.keyUp, 0x39, [.maskAlphaShift]))
            let other = transaction.capture(event(.keyDown, 1))
            check(completed.completed == target(0x39) && !residual.consumed && residual.completed == nil
                  && !other.consumed && other.completed == nil,
                  "cancel during Caps drain stops consuming and cannot commit stale edges")
            transaction.restart()
            _ = transaction.capture(event(.keyDown, 4))
            transaction.restart()
            let repeatAfterRestart = transaction.capture(event(.keyDown, 4))
            check(repeatAfterRestart.consumed && repeatAfterRestart.completed == nil,
                  "focus request while owning a DOWN preserves the pending gesture")
        }
        do {
            // Fn regression and mixed flagsChanged/keyDown sequence.
            var transaction = ShortcutRecordingTransaction()
            let fn = KeyboardModifier.function.keyCode
            let fnFlags = CGEventFlags.maskSecondaryFn
            let down = transaction.capture(event(.flagsChanged, fn, fnFlags))
            let mixedDown = transaction.capture(event(.keyDown, fn, fnFlags))
            let mixedUp = transaction.capture(event(.keyUp, fn, fnFlags))
            let up = transaction.capture(event(.flagsChanged, fn, []))
            check(down.consumed && down.completed == nil && mixedDown.consumed && mixedUp.consumed
                  && mixedDown.completed == nil && mixedUp.completed == nil,
                  "Fn flagsChanged with mixed keyDown/keyUp edges remains one owned gesture")
            check(up.consumed && up.completed == target(fn), "Fn still commits on its original flags release")
        }
        for code: UInt16 in [0x48, 0x49, 0x4A] {
            let media = SystemMediaShortcut(key: ShortcutRecordingSupport.mediaKey(forVirtualKey: code)!)
            for nxFirst in [true, false] {
                var transaction = ShortcutRecordingTransaction()
                let down = transaction.capture(nxFirst ? media.makeNSEvent(down: true)! : event(.keyDown, code))
                let up = transaction.capture(nxFirst ? event(.keyUp, code) : media.makeNSEvent(down: false)!)
                let echo = transaction.capture(nxFirst ? media.makeNSEvent(down: false)! : event(.keyUp, code))
                let next = transaction.capture(event(.keyDown, code))
                check(down.consumed && up.consumed && up.completed == .media(media)
                      && echo.consumed && echo.completed == nil && !next.consumed,
                      "mixed volume channels pair once and allow a fresh press")
            }
        }
        for modifier in KeyboardModifier.allCases {
            var transaction = ShortcutRecordingTransaction()
            let flags = modifier.flag.union(modifier.sideFlag)
            let code = modifier.keyCode
            var reversed = ShortcutRecordingTransaction()
            let physical = reversed.capture(event(.keyDown, code, flags))
            let release = reversed.capture(event(.flagsChanged, code))
            check(physical.consumed && release.consumed && release.completed == target(code),
                  "modifier keyDown can release on flagsChanged for \(modifier)")
            let down = transaction.capture(event(.flagsChanged, code, flags))
            let mixed = transaction.capture(event(.keyDown, code, flags))
            let up = transaction.capture(event(.flagsChanged, code))
            let echo = transaction.capture(event(.keyUp, code), receivedAt: 150_000_000)
            let next = transaction.capture(event(.keyDown, 179), receivedAt: 151_000_000)
            check(down.consumed && mixed.consumed && up.consumed && up.completed == target(code)
                  && echo.consumed && echo.completed == nil && !next.consumed,
                  "modifier flags release drains a delayed keyUp for \(modifier)")
        }
        for modifier in KeyboardModifier.allCases {
            var transaction = ShortcutRecordingTransaction()
            let flags = modifier.flag.union(modifier.sideFlag)
            let down = transaction.capture(event(.flagsChanged, modifier.keyCode, flags))
            let nx = transaction.capture(SystemMediaShortcut(key: .capsLock, flags: flags.rawValue).makeNSEvent(down: true)!)
            let toggle = transaction.capture(event(.flagsChanged, 0x39, flags))
            let up = transaction.capture(event(.flagsChanged, modifier.keyCode))
            let next = transaction.capture(event(.keyDown, 4))
            check([down, nx, toggle].allSatisfy { $0.consumed && $0.completed == nil }
                  && up.consumed && up.completed == target(0x39, flags) && !next.consumed,
                  "Caps owns modifier release and passes next key for \(modifier)")
        }
        do {
            // NX4 Caps Lock remains .media(.capsLock) and pairs A/B; its
            // identity is distinct from keyboard 0x39.
            var transaction = ShortcutRecordingTransaction()
            let nxCaps = SystemMediaShortcut(key: .capsLock)
            let down = transaction.capture(nxCaps.makeNSEvent(down: true)!)
            let repeatDown = transaction.capture(nxCaps.makeNSEvent(down: true, isRepeat: true)!)
            let up = transaction.capture(nxCaps.makeNSEvent(down: false)!)
            let after = transaction.capture(event(.keyDown, 1))
            check(down.consumed && down.completed == .media(nxCaps) && repeatDown.consumed && repeatDown.completed == nil
                  && up.consumed && up.completed == nil,
                  "NX4 Caps Lock pairs A/B and completes as media identity")
            check(after.consumed == false && after.completed == nil,
                  "post-completion NX4 does not consume a later independent key")
            let keyboardCaps = ShortcutRecordingSupport.make(keyCode: 0x39, flags: [])
            let stored: [SchemeBinding] = [.shortcut(keyboardCaps), .media(nxCaps)]
            let data = try! JSONEncoder().encode(stored)
            let decoded = try! JSONDecoder().decode([SchemeBinding].self, from: data)
            check(decoded == stored && stored[0] != stored[1],
                  "keyboard Caps (0x39) and NX4 media Caps keep distinct saved identities")
        }
        do {
            // Real physical Caps Lock sequence captured by the head tap:
            // NX4 Caps down, then the keyboard Caps flagsChanged toggle, with
            // no paired NX4 up delivered while both edges are consumed.
            var transaction = ShortcutRecordingTransaction()
            let nxCaps = SystemMediaShortcut(key: .capsLock)
            let down = transaction.capture(nxCaps.makeNSEvent(down: true)!)
            let downDraining = transaction.isDraining
            let toggle = transaction.capture(event(.flagsChanged, 0x39, [.maskAlphaShift], timestamp: 200))
            let releaseFlags = transaction.capture(event(.flagsChanged, 0x39, [], timestamp: 300))
            let releaseKeyDown = transaction.capture(event(.keyDown, 0x39, [], timestamp: 310))
            let releaseKeyUp = transaction.capture(event(.keyUp, 0x39, [], timestamp: 320))
            let releaseNX = transaction.capture(nxCaps.makeNSEvent(down: false)!)
            check(down.consumed && down.completed == .media(nxCaps) && downDraining,
                  "NX4 Caps down owns the gesture while waiting for its real companion edge")
            check(toggle.consumed && toggle.completed == nil && transaction.isDraining,
                  "flagsChanged Caps toggle drains the owned NX4 Caps identity without waiting for a missing NX up")
            check(releaseFlags.consumed && releaseKeyDown.consumed && releaseKeyUp.consumed && releaseNX.consumed
                  && [releaseFlags, releaseKeyDown, releaseKeyUp, releaseNX].allSatisfy { $0.completed == nil },
                  "all trailing keyboard/NX Caps edges stay consumed without a second completion")
            let next = transaction.capture(event(.keyDown, 4, timestamp: 500))
            check(!next.consumed && next.completed == nil && !transaction.isDraining,
                  "next independent key passes once and ends the Caps tail")
            let usage = transaction.capture(event(.keyUp, 4, timestamp: 510))
            check(!usage.consumed && usage.completed == nil, "next key release also passes after the Caps tail")
        }
        do {
            // The isolated head tap may see only the undocumented metadata
            // event after NX4 Caps down (no flagsChanged and no NX up). The
            // locking target must still complete once without interpreting or
            // consuming that metadata event, and without timing out.
            var transaction = ShortcutRecordingTransaction()
            let nxCaps = SystemMediaShortcut(key: .capsLock)
            let metadataUp = NSEvent.otherEvent(
                with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, subtype: 211, data1: 0x0, data2: 0
            )!
            _ = transaction.capture(nxCaps.makeNSEvent(down: true)!)
            let closed = transaction.capture(metadataUp)
            check(!closed.consumed && closed.completed == nil && transaction.isDraining,
                  "passive system event leaves the NX4 tail intact")
            let expired = transaction.expire(at: 200 + ShortcutRecordingTransaction.releaseTimeout)
            check(!expired.timedOut && expired.completed == nil && !transaction.isDraining && !transaction.isTracking,
                  "NX4 Caps never reports missing key release after its logical toggle")
        }
        do {
            // If a genuine keyboard key follows an unpaired NX4 Caps down, the
            // Caps target commits and the next key is not swallowed or delayed.
            var transaction = ShortcutRecordingTransaction()
            let nxCaps = SystemMediaShortcut(key: .capsLock)
            _ = transaction.capture(nxCaps.makeNSEvent(down: true)!)
            let nextDown = transaction.capture(event(.keyDown, 4, timestamp: 200))
            let nextUp = transaction.capture(event(.keyUp, 4, timestamp: 210))
            check(!nextDown.consumed && nextDown.completed == nil && !transaction.isDraining
                  && !transaction.isTracking && !nextUp.consumed && nextUp.completed == nil,
                  "unpaired NX4 Caps commits its target when the next key arrives and passes that key once")
        }
        do {
            // Keyboard Caps toggle first: trailing NX4 Caps edges from the same
            // physical gesture remain consumed and never commit a second target.
            var transaction = ShortcutRecordingTransaction()
            let nxCaps = SystemMediaShortcut(key: .capsLock)
            let toggle = transaction.capture(event(.flagsChanged, 0x39, [.maskAlphaShift], timestamp: 100))
            let trailingNXDown = transaction.capture(nxCaps.makeNSEvent(down: true)!)
            let trailingNXUp = transaction.capture(nxCaps.makeNSEvent(down: false)!)
            check(toggle.consumed && toggle.completed == target(0x39) && transaction.isDraining
                  && trailingNXDown.consumed && trailingNXUp.consumed
                  && trailingNXDown.completed == nil && trailingNXUp.completed == nil,
                  "keyboard Caps toggle drains paired NX4 Caps edges as the same gesture")
        }
        do {
            // Cancel/blur ignores all later edges and a completion delivers once.
            var transaction = ShortcutRecordingTransaction()
            _ = transaction.capture(event(.keyDown, 1))
            transaction.cancel()
            let staleUp = transaction.capture(event(.keyUp, 1))
            let off = transaction.capture(event(.keyDown, 4))
            check(!staleUp.consumed && staleUp.completed == nil && !off.consumed && off.completed == nil,
                  "cancel/blur clears drain and cannot commit stale edges")
            transaction.restart()
            let preheld = CGEventFlags.maskShift
            let newDown = transaction.capture(event(.keyDown, 4, preheld))
            let newUp = transaction.capture(event(.keyUp, 4, preheld))
            check(newDown.completed == nil && newUp.completed == target(4, preheld),
                  "explicit rearm does not wait for a modifier pressed before recording")
        }
        FileHandle.standardOutput.write(Data("[SHORTCUT-TRANSACTION] \(checks - failures)/\(checks); NSEvent fixtures only, no event posting\n".utf8))
        return failures == 0
    }
}
#endif
