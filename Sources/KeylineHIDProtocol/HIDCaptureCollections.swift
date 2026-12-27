/// Capture is a property of a manager's matching collections, not of whichever
/// collection happened to enumerate first. Calls are serialized by the adapter.
public struct HIDCaptureCollections<Collection: Equatable> {
    public enum Transition: Equatable { case unchanged, captured, removed, disconnected }

    private var members: [Collection] = []

    public init() {}

    public var isCaptured: Bool { !members.isEmpty }

    public mutating func matched(_ collection: Collection) -> Transition {
        let wasEmpty = members.isEmpty
        if !members.contains(collection) { members.append(collection) }
        return wasEmpty ? .captured : .unchanged
    }

    public mutating func removed(_ collection: Collection) -> Transition {
        guard let index = members.firstIndex(of: collection) else { return .unchanged }
        members.remove(at: index)
        return members.isEmpty ? .disconnected : .removed
    }

    public mutating func reset() { members.removeAll() }
}

/// Maps collection-set transitions to helper events. Any non-final known
/// collection removal reports a topology change so the app releases held
/// input while keeping the surviving aggregate connection; only the final
/// removal reports disconnection. Duplicate/unknown removals emit nothing.
public enum HIDHelperCollectionEvent: Equatable {
    case none
    case captured
    case topologyChanged
    case disconnected
}

public struct HIDHelperCollectionTracker<Collection: Equatable> {
    private var collections = HIDCaptureCollections<Collection>()

    public init() {}

    public var isCaptured: Bool { collections.isCaptured }

    public mutating func matched(_ collection: Collection) -> HIDHelperCollectionEvent {
        collections.matched(collection) == .captured ? .captured : .none
    }

    public mutating func removed(_ collection: Collection) -> HIDHelperCollectionEvent {
        switch collections.removed(collection) {
        case .removed: return .topologyChanged
        case .disconnected: return .disconnected
        case .unchanged, .captured: return .none
        }
    }

    public mutating func reset() { collections.reset() }
}
