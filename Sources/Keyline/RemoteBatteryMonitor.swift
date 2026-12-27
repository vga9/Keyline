import CoreBluetooth
import KeylineInput

/// Battery metadata on the provider's existing connection. Owns no central,
/// timer, microphone, or audio demand; callers forward the peripheral callbacks.
final class RemoteBatteryMonitor {
    static let serviceUUID = CBUUID(string: "180F")
    static let levelUUID = CBUUID(string: "2A19")

    private(set) var level: RemoteBatteryLevel?
    var onChange: ((RemoteBatteryLevel?) -> Void)?
    private weak var peripheral: CBPeripheral?
    private var characteristic: CBCharacteristic?

    func beginSession(_ peripheral: CBPeripheral) {
        reset()
        self.peripheral = peripheral
    }

    func reset() {
        peripheral = nil
        characteristic = nil
        update(nil)
    }

    @discardableResult
    func discover(on service: CBService, peripheral: CBPeripheral) -> Bool {
        guard service.uuid == Self.serviceUUID else { return false }
        guard self.peripheral === peripheral else { return true }
        peripheral.discoverCharacteristics([Self.levelUUID], for: service)
        return true
    }

    @discardableResult
    func discoveredCharacteristics(on service: CBService, peripheral: CBPeripheral, error: Error?) -> Bool {
        guard service.uuid == Self.serviceUUID else { return false }
        guard self.peripheral === peripheral else { return true }
        guard error == nil,
              let value = service.characteristics?.first(where: { $0.uuid == Self.levelUUID }) else {
            characteristic = nil
            update(nil)
            return true
        }
        characteristic = value
        if value.properties.contains(.read) { peripheral.readValue(for: value) }
        if value.properties.contains(.notify) || value.properties.contains(.indicate) {
            peripheral.setNotifyValue(true, for: value)
        }
        return true
    }

    @discardableResult
    func received(_ characteristic: CBCharacteristic, peripheral: CBPeripheral, error: Error?) -> Bool {
        guard characteristic.uuid == Self.levelUUID else { return false }
        guard self.peripheral === peripheral, self.characteristic === characteristic else { return true }
        update(error == nil ? characteristic.value.flatMap(RemoteBatteryLevel.init(data:)) : nil)
        return true
    }

    private func update(_ value: RemoteBatteryLevel?) {
        guard level != value else { return }
        if level == nil, let value { print("[BATTERY] firstRead batteryPercent=\(value.percent)") }
        level = value
        onChange?(value)
    }
}
