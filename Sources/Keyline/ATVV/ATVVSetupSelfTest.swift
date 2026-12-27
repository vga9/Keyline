#if DEBUG
import CoreBluetooth

/// Exercises the production setup ledger using SDK services but no BLE radio.
enum ATVVSetupSelfTest {
    static func run() -> Bool {
        guard serviceSelection(), deadlineOwnership() else {
            Swift.print("[BLE-DISCOVERY-TEST] FAIL: ATVV setup service or deadline ownership")
            return false
        }
        Swift.print("[BLE-DISCOVERY-TEST] cached services, replacement, stale/duplicate deadlines and audio recovery pass; no radio")
        return true
    }

    private static func serviceSelection() -> Bool {
        let old = CBMutableService(type: ATVVGATT.serviceUUID, primary: true)
        let replacement = CBMutableService(type: ATVVGATT.serviceUUID, primary: true)
        let battery = CBMutableService(type: RemoteBatteryMonitor.serviceUUID, primary: true)
        let cached: [CBService] = [battery, old, replacement]
        var setup = ATVVSetup()
        guard setup.pickService(from: cached) == nil else { return false }
        setup.enter(.discovery)
        guard setup.pickService(from: cached) === old else { return false }
        setup.reject(replacement) // Unrelated callback must not clear the current probe.
        guard setup.candidate === old, setup.pickService(from: cached) == nil else { return false }
        setup.reject(old)
        guard setup.pickService(from: cached) === replacement else { return false }
        setup.enter(.subscriptions)
        guard setup.candidate == nil, setup.pickService(from: cached) == nil else { return false }
        setup.clear(excluding: [old, battery])
        setup.enter(.discovery)
        guard setup.pickService(from: cached) === replacement else { return false }
        setup.clear()
        setup.enter(.discovery)
        return setup.pickService(from: cached) === old
    }

    private static func deadlineOwnership() -> Bool {
        var setup = ATVVSetup()
        guard let oldDiscovery = setup.enter(.discovery) else { return false }
        setup.clear()
        guard let currentDiscovery = setup.enter(.discovery),
              !setup.consume(oldDiscovery), setup.consume(currentDiscovery),
              !setup.consume(currentDiscovery) else { return false }
        guard let subscription = setup.enter(.subscriptions),
              let firstQuery = setup.enter(.capabilities(1)),
              !setup.consume(subscription), setup.consume(firstQuery),
              let retry = setup.enter(.capabilities(2)), !setup.consume(firstQuery) else { return false }
        setup.enter(.ready)
        guard !setup.consume(retry), let firstRecovery = setup.enter(.restoringAudio) else { return false }
        setup.enter(.ready)
        guard let laterRecovery = setup.enter(.restoringAudio),
              !setup.consume(firstRecovery), setup.consume(laterRecovery) else { return false }
        setup.enter(.failed)
        return !setup.consume(laterRecovery)
    }
}
#endif
