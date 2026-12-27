import Foundation

/// Bluetooth Battery Level (0x2A19): one unsigned percentage byte.
/// Absence, reserved values, and malformed data are unknown, never an empty battery.
public struct RemoteBatteryLevel: Equatable, Sendable {
    public let percent: Int

    public init?(data: Data) {
        guard data.count == 1, let value = data.first, value <= 100 else { return nil }
        percent = Int(value)
    }

    public var symbolName: String {
        switch percent {
        case 0...12: "battery.0percent"
        case 13...37: "battery.25percent"
        case 38...62: "battery.50percent"
        case 63...87: "battery.75percent"
        default: "battery.100percent"
        }
    }
}
