import CoreBluetooth

/// One ATVV setup at a time, independent of BAS and of the physical link.
/// Service callbacks identify SDK objects, not requests. Deadlines additionally
/// carry a generation so a rediscovery cannot inherit a previous timer.
struct ATVVSetup {
    enum Phase: Equatable {
        case idle, discovery, subscriptions, capabilities(Int), ready, restoringAudio, failed

        var timeout: Double? {
            switch self {
            case .discovery: return 3
            case .subscriptions, .restoringAudio: return 1
            case .capabilities: return 1.5
            case .idle, .ready, .failed: return nil
            }
        }
    }

    struct Deadline: Equatable {
        fileprivate let generation: UInt64
        let phase: Phase
    }

    private var generation: UInt64 = 0
    private(set) var phase: Phase = .idle
    private(set) var candidate: CBService?
    private var rejected = [CBService]()

    mutating func clear(excluding invalidated: [CBService] = []) {
        candidate = nil
        rejected = invalidated.filter { $0.uuid == ATVVGATT.serviceUUID }
        _ = enter(.idle)
    }

    @discardableResult
    mutating func enter(_ next: Phase) -> Deadline? {
        generation &+= 1
        phase = next
        if next != .discovery { candidate = nil }
        guard next.timeout != nil else { return nil }
        return Deadline(generation: generation, phase: next)
    }

    mutating func pickService(from services: [CBService]) -> CBService? {
        guard phase == .discovery, candidate == nil,
              let next = services.first(where: { service in
                  service.uuid == ATVVGATT.serviceUUID && !rejected.contains { $0 === service }
              }) else { return nil }
        candidate = next
        return next
    }

    mutating func reject(_ service: CBService) {
        guard candidate === service else { return }
        rejected.append(service)
        candidate = nil
    }

    mutating func consume(_ deadline: Deadline) -> Bool {
        guard deadline.generation == generation, deadline.phase == phase else { return false }
        generation &+= 1
        return true
    }
}
