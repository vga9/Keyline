#if DEBUG
import CoreBluetooth

/// Exercises the production handshake using endpoint objects, without a
/// central, peripheral, timers or hardware.
enum ATVVGATTSelfTest {
    static func run() -> Bool {
        func check(_ passed: @autoclosure () -> Bool, _ message: String) -> Bool {
            if passed() { return true }
            Swift.print("[ATVV-GATT-TEST] FAIL: \(message)")
            return false
        }
        func characteristic(_ uuid: CBUUID, _ properties: CBCharacteristicProperties) -> CBMutableCharacteristic {
            CBMutableCharacteristic(type: uuid, properties: properties, value: nil, permissions: [])
        }
        let service = CBMutableService(type: ATVVGATT.serviceUUID, primary: true)
        let audio = characteristic(ATVVGATT.audioUUID, [.read, .notify])
        let control = characteristic(ATVVGATT.controlUUID, .notify)
        let command = characteristic(ATVVGATT.commandUUID, .writeWithoutResponse)
        let extra = characteristic(CBUUID(string: "2A01"), .notify)
        let oldControl = characteristic(ATVVGATT.controlUUID, .notify)
        let unreadableAudio = characteristic(ATVVGATT.audioUUID, .read)
        guard check(ATVVGATT(service: service, characteristics: [command, audio]) == nil, "missing control"),
              check(ATVVGATT(service: service, characteristics: [command, unreadableAudio, control]) == nil, "missing notify"),
              check(ATVVGATT(service: service, characteristics: [extra, audio, control]) == nil, "missing command"),
              check(ATVVGATT.diagnosticLayout([command, unreadableAudio]) == "command:present,audio:unsupported,control:missing",
                    "diagnostics distinguish missing and unsupported endpoints"),
              let initial = ATVVGATT(service: service, characteristics: [command, extra, control, audio]) else { return false }
        var gatt = initial
        guard check(gatt.subscriptions.elementsEqual([audio, control], by: { $0 === $1 }), "G9 subscription list"),
              check(gatt.writeType == .withoutResponse, "G9 write type"),
              check(gatt.subscriptionChanged(oldControl, enabled: true) == .ignored, "stale endpoint subscription"),
              check(gatt.route(oldControl) == nil && gatt.route(extra) == nil, "stale/unknown notifications"),
              check(gatt.subscriptionChanged(audio, enabled: true) == .changed, "audio ack"),
              check(gatt.subscriptionChanged(control, enabled: false) == .requiredFailed, "failed initial control subscription"),
              check(gatt.requestCapabilities() == nil && gatt.route(audio) == nil, "no requests or audio before both acks"),
              check(gatt.subscriptionChanged(control, enabled: true) == .changed, "control ack"),
              check(gatt.requestCapabilities() == 1, "send after acks"),
              check(gatt.route(control) == .control && gatt.route(audio) == nil, "control can reply but PCM still gated"),
              check(gatt.requestCapabilities() == nil, "duplicate ack cannot send another request"),
              check(gatt.requestCapabilities(retryOf: 1) == 2, "one timeout retry"),
              check(gatt.requestCapabilities(retryOf: 1) == nil && gatt.requestCapabilities(retryOf: 2) == nil, "stale or exhausted retry"),
              check(gatt.acceptsCapabilities, "late capabilities can still complete handshake") else { return false }
        gatt.capabilitiesAccepted()
        guard check(gatt.ready && !gatt.acceptsCapabilities && gatt.route(audio) == .audio, "ready exposes only negotiated PCM"),
              check(gatt.subscriptionChanged(audio, enabled: false) == .audioLost && !gatt.ready && gatt.route(audio) == nil && gatt.route(control) == .control,
                    "notification loss revokes readiness"),
              check(!initial.ready && initial.route(audio) == nil && !initial.acceptsCapabilities, "fresh connection starts empty") else { return false }

        guard check(gatt.subscriptionChanged(audio, enabled: true) == .changed && gatt.ready && gatt.requestCapabilities() == nil,
                    "restoring just the audio notification keeps the current control handshake") else { return false }

        let duplex = characteristic(ATVVGATT.commandUUID, [.write, .indicate])
        guard let alternative = ATVVGATT(service: service, characteristics: [duplex, control, audio]) else { return false }
        var optional = alternative
        _ = optional.subscriptionChanged(control, enabled: true)
        _ = optional.subscriptionChanged(audio, enabled: true)
        guard check(optional.writeType == .withResponse && optional.subscriptions.last === duplex, "duplex command endpoint"),
              check(optional.requestCapabilities() == nil, "wait for optional reply channel to settle") else { return false }
        _ = optional.subscriptionChanged(duplex, enabled: false)
        guard check(optional.requestCapabilities() == 1 && optional.route(duplex) == nil && optional.route(control) == .control,
                    "control path works when optional subscription fails") else { return false }
        optional = alternative
        _ = optional.subscriptionChanged(audio, enabled: true)
        _ = optional.subscriptionChanged(control, enabled: true)
        _ = optional.subscriptionChanged(duplex, enabled: true)
        guard check(optional.requestCapabilities() == 1 && optional.route(duplex) == .commandResponse,
                    "keep command response compatibility") else { return false }
        var rejectedAudio = initial
        guard check(rejectedAudio.subscriptionChanged(audio, enabled: false) == .changed,
                    "initial AUDIO failure does not abort while CONTROL acknowledgement is pending"),
              check(rejectedAudio.subscriptionChanged(control, enabled: true) == .changed &&
                    rejectedAudio.route(control) == .control && rejectedAudio.requestCapabilities() == nil &&
                    rejectedAudio.subscriptionsExpired() == .requiredMissing,
                    "control key is available during bounded audio subscription failure") else { return false }

        guard check(rejectedAudio.terminate(keepingControl: true) && rejectedAudio.route(control) == .control,
                    "exhausted audio setup retains the live control endpoint"),
              check(rejectedAudio.subscriptionChanged(oldControl, enabled: false) == .ignored && rejectedAudio.route(control) == .control,
                    "stale subscription loss cannot disable retained control"),
              check(rejectedAudio.subscriptionChanged(control, enabled: false) == .controlLost && rejectedAudio.route(control) == nil,
                    "retained control reports genuine subscription loss"),
              check(rejectedAudio.subscriptionChanged(control, enabled: true) == .ignored && rejectedAudio.route(control) == nil,
                    "terminal control loss cannot be revived by a late acknowledgement") else { return false }

        var missing = initial
        _ = missing.subscriptionChanged(audio, enabled: true)
        guard check(missing.subscriptionsExpired() == .requiredMissing, "missing required acknowledgement is not optional") else { return false }
        missing.terminate()
        guard check(missing.subscriptionChanged(control, enabled: true) == .ignored && missing.requestCapabilities() == nil,
                    "expired binding ignores late required acknowledgement") else { return false }

        var slowCommand = alternative
        _ = slowCommand.subscriptionChanged(control, enabled: true)
        _ = slowCommand.subscriptionChanged(audio, enabled: true)
        guard check(slowCommand.subscriptionsExpired() == .optionalFallback && slowCommand.requestCapabilities() == 1,
                    "missing optional acknowledgement falls back to control at deadline"),
              check(slowCommand.subscriptionChanged(duplex, enabled: true) == .changed && slowCommand.requestCapabilities() == nil,
                    "late optional acknowledgement can route replies without restarting") else { return false }
        _ = slowCommand.requestCapabilities(retryOf: 1)
        slowCommand.terminate()
        slowCommand.capabilitiesAccepted()
        guard check(!slowCommand.ready && !slowCommand.acceptsCapabilities && slowCommand.route(control) == nil,
                    "expired capabilities cannot revive binding") else { return false }
        Swift.print("[ATVV-GATT-TEST] known endpoints, subscription order, bounded retry, late/stale events and optional command responses pass")
        return true
    }
}
#endif
