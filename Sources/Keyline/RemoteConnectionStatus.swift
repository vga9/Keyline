import Foundation

/// Read-only CoreBluetooth radio availability for presentation. Connection
/// policy remains inside BLEBridge/CoreBluetooth.
enum BluetoothRadioState: Equatable {
    case unknown
    case poweredOn
    case poweredOff
    case unsupported
}

/// Describes the app's actual transports, not macOS Bluetooth pairing state.
enum RemoteConnectionStatus: Equatable {
    case ready(streaming: Bool)
    case bluetoothPermissionRequired
    case bleReadyAwaitingPermissions
    case bleReadyAwaitingHID
    case hidReadyAwaitingBLE
    case awaitingPermissions
    case disconnected

    static func resolve(hid: Bool, ble: Bool, streaming: Bool,
                        permissions: RuntimePermissionState, bluetoothGranted: Bool) -> Self {
        if hid && ble { return .ready(streaming: streaming) }
        if !bluetoothGranted { return .bluetoothPermissionRequired }
        if ble { return permissions.isReady ? .bleReadyAwaitingHID : .bleReadyAwaitingPermissions }
        if hid { return .hidReadyAwaitingBLE }
        return permissions.isReady ? .disconnected : .awaitingPermissions
    }

    var text: String {
        switch self {
        case .ready(let streaming):
            return streaming ? L10n.text("HID · BLE · 语音流传输中", "HID · BLE · Streaming")
                : L10n.text("HID · BLE 已就绪", "HID · BLE ready")
        case .bluetoothPermissionRequired:
            return L10n.text("蓝牙访问未授权", "Bluetooth access not granted")
        case .bleReadyAwaitingPermissions:
            return L10n.text("BLE 已连接 · 按键等待授权", "BLE connected · Keys need permission")
        case .bleReadyAwaitingHID:
            return L10n.text("BLE 已连接 · HID 未就绪", "BLE connected · HID not ready")
        case .hidReadyAwaitingBLE:
            return L10n.text("HID 已连接 · BLE 未就绪", "HID connected · BLE not ready")
        case .awaitingPermissions:
            return L10n.text("按键等待授权 · BLE 未连接", "Keys need permission · BLE disconnected")
        case .disconnected:
            return L10n.text("HID 与 BLE 未连接", "HID and BLE disconnected")
        }
    }
}
