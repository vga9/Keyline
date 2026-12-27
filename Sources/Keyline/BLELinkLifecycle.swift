import Foundation

/// Policy for one app-owned BLE link, independent of CoreBluetooth and audio.
/// Call in order on the central manager's delegate queue (the main queue).
struct BLELinkLifecycle {
    enum Phase: Equatable {
        case inactive, lookingUp, scanning, connecting(UUID, UInt64), connected(UUID), retrying(UInt64)
    }
    enum Recovery: Equatable { case scan, retry(UInt64) }
    enum CancellationRecovery: Equatable { case none, lookup, refreshScan }

    private(set) var phase: Phase = .inactive
    private var generation: UInt64 = 0
    // CoreBluetooth callbacks identify a peripheral, not an attempt. Never
    // reuse that identifier while an earlier cancellation is still pending.
    private var cancelling = Set<UUID>()
    private var deferredSavedLookup: UUID?
    private var usedRadio = false
    private var recentlyFailed = [UUID]()

    var isConnected: Bool {
        if case .connected = phase { return true }
        return false
    }

    mutating func activate() -> Bool {
        guard phase == .inactive else { return false }
        usedRadio = true
        phase = .lookingUp
        return true
    }

    mutating func noCandidate() {
        guard phase == .lookingUp else { return }
        phase = .scanning
    }

    func canSelect(_ id: UUID) -> Bool {
        (phase == .lookingUp || phase == .scanning) && !cancelling.contains(id)
    }

    mutating func selected(_ id: UUID) -> UInt64? {
        guard canSelect(id) else { return nil }
        deferredSavedLookup = nil
        generation &+= 1
        phase = .connecting(id, generation)
        return generation
    }

    mutating func connected(_ id: UUID) -> Bool {
        guard case .connecting(id, _) = phase else { return false }
        recentlyFailed.removeAll(keepingCapacity: true)
        phase = .connected(id)
        return true
    }

    mutating func attemptExpired(_ id: UUID, ticket: UInt64) -> Bool {
        guard phase == .connecting(id, ticket) else { return false }
        cancelling.insert(id)
        recordFailure(id)
        phase = .scanning
        return true
    }

    /// A restart may need a saved-only candidate whose previous cancellation
    /// has not finished. Record it only while doing the restart lookup, not on
    /// timeout fallback, so an unreachable saved device can't cause a loop.
    mutating func deferSavedLookupIfCancelling(_ id: UUID) {
        if phase == .lookingUp, cancelling.contains(id) { deferredSavedLookup = id }
    }

    func awaitsCancellation(of id: UUID) -> Bool { cancelling.contains(id) }
    // Any outstanding cancellation can own the single source watchdog. The
    // quarantine remains authoritative when another candidate suspends it.
    var pendingCancellationID: UUID? { cancelling.first }

    mutating func cancellationEnded(_ id: UUID) -> CancellationRecovery {
        guard cancelling.remove(id) != nil, phase == .scanning else { return .none }
        if deferredSavedLookup == id {
            deferredSavedLookup = nil
            phase = .lookingUp
            return .lookup
        }
        // A duplicate-filtered scan may have seen this UUID already while
        // we were still excluding it. Start a fresh discovery pass.
        return .refreshScan
    }

    enum EndEffect: Equatable {
        case ignore, lookup, refreshScan, unbind(Recovery)
    }

    /// Classify delivery before touching CoreBluetooth or notifying observers.
    /// The adapter supplies object identity; a UUID alone can name a previous attempt.
    mutating func connectionEnded(_ id: UUID, isCurrentObject: Bool) -> EndEffect {
        if !isCurrentObject {
            switch cancellationEnded(id) {
            case .none: return .ignore
            case .lookup: return .lookup
            case .refreshScan: return .refreshScan
            }
        }
        guard let recovery = ended(id) else { return .ignore }
        return .unbind(recovery)
    }

    mutating func ended(_ id: UUID) -> Recovery? {
        switch phase {
        case .connecting(id, _):
            recordFailure(id)
            phase = .scanning
            return .scan
        case .connected(id):
            generation &+= 1
            phase = .retrying(generation)
            return .retry(generation)
        default: return nil
        }
    }

    mutating func retryDue(_ ticket: UInt64) -> Bool {
        guard phase == .retrying(ticket) else { return false }
        phase = .lookingUp
        return true
    }

    mutating func deactivate(cancelling id: UUID? = nil) {
        phase = .inactive
        deferredSavedLookup = nil
        recentlyFailed.removeAll(keepingCapacity: true)
        if let id { cancelling.insert(id) }
    }

    /// Invalidate a CoreBluetooth delegate source even if stop already made
    /// the link idle. Queued callbacks still belong to the previous radio epoch.
    mutating func radioUnavailable() -> Bool {
        let replaceSource = usedRadio
        usedRadio = false
        deactivate()
        cancelling.removeAll()
        return replaceSource
    }

    private mutating func recordFailure(_ id: UUID) {
        recentlyFailed.removeAll { $0 == id }
        if recentlyFailed.count == 16 { recentlyFailed.removeFirst() }
        recentlyFailed.append(id)
    }

    // A fresh candidate beats a failed one; among failures, try the one
    // which waited longest. A sole failed remote remains eligible to retry.
    private func retryRank(_ id: UUID) -> Int { recentlyFailed.firstIndex(of: id) ?? -1 }

    enum Lookup<Peer> { case live(Peer), remembered(Peer), scan }

    /// Prefer a system-connected device, even when it no longer advertises.
    /// Read the saved hint only after live lookup fails, and validate it again.
    mutating func lookup<Peer>(
        live: () -> [Peer], saved: () -> UUID?, retrieve: (UUID) -> Peer?,
        id: (Peer) -> UUID, matches: (Peer) -> Bool
    ) -> Lookup<Peer> {
        guard phase == .lookingUp else { return .scan }
        if let peer = systemCandidate(live(), id: id, matches: matches) { return .live(peer) }
        if let key = saved() {
            if canSelect(key), let peer = retrieve(key), id(peer) == key, matches(peer) {
                return .remembered(peer)
            }
            deferSavedLookupIfCancelling(key)
        }
        noCandidate()
        return .scan
    }

    func systemCandidate<T>(_ candidates: [T], id: (T) -> UUID, matches: (T) -> Bool) -> T? {
        var best: T?
        var rank = Int.max
        for candidate in candidates where matches(candidate) && canSelect(id(candidate)) {
            let candidateRank = retryRank(id(candidate))
            if candidateRank == -1 { return candidate }
            if candidateRank < rank { best = candidate; rank = candidateRank }
        }
        return best
    }

    /// An advertisement can win before the periodic poll. Prefer a live
    /// system link at equal rank, without letting a failed link starve others.
    func scanCandidate<T>(_ advertised: T, id: (T) -> UUID, systemConnected: () -> T?) -> T? {
        let advertisedID = id(advertised)
        guard phase == .scanning, canSelect(advertisedID) else { return nil }
        if let live = systemConnected(), canSelect(id(live)), retryRank(id(live)) <= retryRank(advertisedID) {
            return live
        }
        return advertised
    }
}
