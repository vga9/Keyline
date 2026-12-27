/// Interprets physical source-button edges, never keyboard output ownership.
/// Main-run-loop confined; real key output is still owned by HeldInputController.
final class RemoteVoiceButtons {
    var onEdge: (SupportedRemoteID, Bool) -> Void = { _, _ in }
    private var held: Set<SupportedRemoteID> = []

    func isHeld(_ remote: SupportedRemoteID) -> Bool { held.contains(remote) }

    func press(_ remote: SupportedRemoteID) {
        if held.insert(remote).inserted { onEdge(remote, true) }
    }

    @discardableResult
    func release(_ remote: SupportedRemoteID) -> Bool {
        guard held.remove(remote) != nil else { return false }
        onEdge(remote, false)
        return true
    }

    func releaseAll() { for remote in Array(held) { release(remote) } }

    func streamStarted(_ remote: SupportedRemoteID, reason: UInt8) {
        if remote == .chromecast, reason == 3 { press(remote) }
    }

    func streamStopped(_ remote: SupportedRemoteID, reason: UInt8) {
        if remote == .chromecast, reason == 2 { release(remote) }
    }
}
