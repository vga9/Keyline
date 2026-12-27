import CoreBluetooth
import Foundation

/// Only explicit user intent can create a central manager before the first grant.
/// Once started, CoreBluetooth owns authorization updates and reconnection.
final class BluetoothConnectionAuthorization {
    enum Action: Equatable { case none, start, openSettings }
    private var started = false

    func resolve(_ authorization: CBManagerAuthorization, userInitiated: Bool = false) -> Action {
        if userInitiated && (authorization == .denied || authorization == .restricted) { return .openSettings }
        guard !started else { return .none }
        guard authorization == .allowedAlways || (userInitiated && authorization == .notDetermined) else { return .none }
        started = true
        return .start
    }
}

#if DEBUG
extension BluetoothConnectionAuthorization {
    static func selfTest() -> Bool {
        func check(_ passed: Bool, _ message: String) -> Bool {
            FileHandle.standardError.write(Data("[BLUETOOTH-WINDOW] \(passed ? "PASS" : "FAIL") \(message)\n".utf8))
            return passed
        }
        let clean = BluetoothConnectionAuthorization()
        let startup = clean.resolve(.notDetermined)
        let secondObservation = clean.resolve(.notDetermined)
        let first = check(startup == .none && secondObservation == .none,
                          "clean launch and permission refresh never prompt")
        let requested = clean.resolve(.notDetermined, userInitiated: true)
        let duplicate = clean.resolve(.notDetermined, userInitiated: true)
        let grant = clean.resolve(.allowedAlways)
        let click = check(requested == .start && duplicate == .none && grant == .none,
                          "click starts once; grant does not restart or request any presentation")
        let existing = BluetoothConnectionAuthorization()
        let autoStart = existing.resolve(.allowedAlways)
        let autoRepeat = existing.resolve(.allowedAlways)
        let normal = check(autoStart == .start && autoRepeat == .none, "existing authorization connects automatically once")
        let denied = BluetoothConnectionAuthorization()
        let noAuto = denied.resolve(.denied)
        let settings = denied.resolve(.denied, userInitiated: true)
        let restricted = denied.resolve(.restricted, userInitiated: true)
        let settingsGrant = denied.resolve(.allowedAlways)
        let settingsRepeat = denied.resolve(.allowedAlways)
        let recovery = check(noAuto == .none && settings == .openSettings && restricted == .openSettings && settingsGrant == .start && settingsRepeat == .none,
                             "denied access opens Settings only on click; granting there starts without reopening the window")
        return first && click && normal && recovery
    }
}
#endif
