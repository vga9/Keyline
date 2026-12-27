import CoreBluetooth

/// The ATVV endpoints for one discovered service instance. Bluetooth link
/// ownership and PCM output are independent of this handshake.
struct ATVVGATT {
    static let serviceUUID = CBUUID(string: "AB5E0001-5A21-4F05-BC7D-AF01F617B664")
    static let commandUUID = CBUUID(string: "AB5E0002-5A21-4F05-BC7D-AF01F617B664")
    static let audioUUID = CBUUID(string: "AB5E0003-5A21-4F05-BC7D-AF01F617B664")
    static let controlUUID = CBUUID(string: "AB5E0004-5A21-4F05-BC7D-AF01F617B664")
    static let characteristicUUIDs = [commandUUID, audioUUID, controlUUID]

    enum Route { case audio, control, commandResponse }
    enum Subscription { case ignored, changed, requiredFailed, audioLost, controlLost }
    enum SubscriptionDeadline { case ignore, optionalFallback, requiredMissing }

    let service: CBService
    let command: CBCharacteristic
    let writeType: CBCharacteristicWriteType
    let audio: CBCharacteristic
    let control: CBCharacteristic
    private let commandCanReply: Bool
    private var audioSubscribed = false
    private var controlSubscribed = false
    private var commandSubscribed = false
    private var commandSubscriptionSettled: Bool
    private(set) var capabilitiesAttempt = 0
    private(set) var negotiated = false
    private(set) var failed = false

    init?(service: CBService, characteristics: [CBCharacteristic]) {
        guard service.uuid == Self.serviceUUID,
              let command = characteristics.first(where: { $0.uuid == Self.commandUUID }),
              let audio = characteristics.first(where: { $0.uuid == Self.audioUUID }),
              let control = characteristics.first(where: { $0.uuid == Self.controlUUID }),
              Self.canSubscribe(audio), Self.canSubscribe(control) else { return nil }
        if command.properties.contains(.write) { writeType = .withResponse }
        else if command.properties.contains(.writeWithoutResponse) { writeType = .withoutResponse }
        else { return nil }
        self.service = service
        self.command = command
        self.audio = audio
        self.control = control
        commandCanReply = Self.canSubscribe(command)
        commandSubscriptionSettled = !commandCanReply
    }

    var subscriptions: [CBCharacteristic] { commandCanReply ? [audio, control, command] : [audio, control] }
    var ready: Bool { negotiated && !failed && audioSubscribed && controlSubscribed }
    var acceptsCapabilities: Bool { capabilitiesAttempt > 0 && !negotiated && !failed && audioSubscribed && controlSubscribed }

    mutating func subscriptionChanged(_ endpoint: CBCharacteristic, enabled: Bool) -> Subscription {
        if failed {
            // A retired audio setup can observe loss of its live control
            // subscription, but a late acknowledgement cannot revive it.
            guard endpoint === control, controlSubscribed, !enabled else { return .ignored }
            controlSubscribed = false
            return .controlLost
        }
        if endpoint === audio {
            let wasSubscribed = audioSubscribed
            audioSubscribed = enabled
            if !enabled {
                if wasSubscribed { return .audioLost }
                // Allow CONTROL to settle independently on initial setup. The
                // existing deadline still bounds a missing AUDIO subscription.
                return negotiated ? .requiredFailed : .changed
            }
        } else if endpoint === control {
            let wasSubscribed = controlSubscribed
            controlSubscribed = enabled
            if !enabled { return wasSubscribed ? .controlLost : .requiredFailed }
        } else if endpoint === command, commandCanReply {
            commandSubscribed = enabled
            commandSubscriptionSettled = true
        } else { return .ignored }
        return .changed
    }

    /// A slow optional response channel must not block the required control path.
    mutating func subscriptionsExpired() -> SubscriptionDeadline {
        guard !failed, capabilitiesAttempt == 0 else { return .ignore }
        guard audioSubscribed, controlSubscribed else { return .requiredMissing }
        commandSubscriptionSettled = true
        return .optionalFallback
    }

    @discardableResult
    mutating func terminate(keepingControl: Bool = false) -> Bool {
        failed = true
        controlSubscribed = keepingControl && controlSubscribed
        return controlSubscribed
    }

    /// A single initial request after subscriptions settle; at most one retry
    /// if the peer did not answer. A duplicate callback cannot initiate either.
    mutating func requestCapabilities(retryOf previous: Int? = nil) -> Int? {
        guard audioSubscribed, controlSubscribed, commandSubscriptionSettled, !negotiated, !failed else { return nil }
        if let previous {
            guard capabilitiesAttempt == previous, previous == 1 else { return nil }
        } else { guard capabilitiesAttempt == 0 else { return nil } }
        capabilitiesAttempt += 1
        return capabilitiesAttempt
    }

    mutating func capabilitiesAccepted() { if acceptsCapabilities { negotiated = true } }

    func route(_ endpoint: CBCharacteristic) -> Route? {
        if endpoint === control, controlSubscribed { return .control }
        guard !failed else { return nil }
        if endpoint === audio, ready { return .audio }
        if endpoint === command, commandSubscribed { return .commandResponse }
        return nil
    }

    func diagnosticRole(of endpoint: CBCharacteristic) -> String {
        if endpoint === audio { return "audio" }
        if endpoint === control { return "control" }
        if endpoint === command { return "command" }
        return "unbound"
    }

    var diagnosticSubscriptionStatus: String {
        var missing = [String]()
        if !audioSubscribed { missing.append("audio") }
        if !controlSubscribed { missing.append("control") }
        return "missingRequired=\(missing.isEmpty ? "none" : missing.joined(separator: ",")) commandPending=\(!commandSubscriptionSettled)"
    }

    static func diagnosticLayout(_ characteristics: [CBCharacteristic]) -> String {
        let endpoints = [("command", commandUUID), ("audio", audioUUID), ("control", controlUUID)]
        return endpoints.map { role, uuid in
            guard let endpoint = characteristics.first(where: { $0.uuid == uuid }) else { return "\(role):missing" }
            let supported = role == "command"
                ? !endpoint.properties.intersection([.write, .writeWithoutResponse]).isEmpty : canSubscribe(endpoint)
            return "\(role):\(supported ? "present" : "unsupported")"
        }.joined(separator: ",")
    }

    private static func canSubscribe(_ characteristic: CBCharacteristic) -> Bool {
        !characteristic.properties.intersection([.notify, .indicate]).isEmpty
    }
}
