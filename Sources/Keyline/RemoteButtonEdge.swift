/// An adapter report after source-button decoding, before application routing.
struct RemoteButtonEdge: Equatable {
    let remote: SupportedRemoteID
    let button: String
    let down: Bool
}
