#if DEBUG
import Foundation

/// No central, radio, real time, or fixture devices are constructed.
enum BLELinkLifecycleSelfTest {
    private static func lookupOrder() -> Bool {
        let liveID = UUID(), savedID = UUID()
        var reads = 0, queries = 0
        func saved() -> UUID? { reads += 1; return savedID }
        func retrieve(_ id: UUID) -> UUID? { queries += 1; return id }
        var link = BLELinkLifecycle()
        guard link.activate(),
              case .live(let live) = link.lookup(live: { [liveID] }, saved: saved, retrieve: retrieve,
                                                id: { $0 }, matches: { _ in true }),
              live == liveID, reads == 0, queries == 0 else { return false }
        guard case .remembered(let remembered) = link.lookup(live: { [liveID] }, saved: saved, retrieve: retrieve,
                                                             id: { $0 }, matches: { $0 == savedID }),
              remembered == savedID, reads == 1, queries == 1 else { return false }
        guard case .scan = link.lookup(live: { [] }, saved: saved, retrieve: { _ in liveID },
                                       id: { $0 }, matches: { _ in true }), link.phase == .scanning else { return false }
        link.deactivate(cancelling: savedID)
        guard link.activate(),
              case .scan = link.lookup(live: { [] }, saved: saved, retrieve: retrieve,
                                       id: { $0 }, matches: { _ in true }),
              queries == 1, link.cancellationEnded(savedID) == .lookup else { return false }
        return true
    }

    private static func cacheFixture() -> Bool {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("peer.txt")
        let cache = BLEPeerCache(file: file)
        let original = UUID(), next = UUID()
        guard cache.load() == nil else { return false }
        cache.remember(original)
        guard cache.load() == original else { return false }
        do {
            try Data("  \(original.uuidString.lowercased())\r\n".utf8).write(to: file)
            guard cache.load() == original else { return false }
            try Data((original.uuidString + String(repeating: " ", count: 128)).utf8).write(to: file)
            guard cache.load() == nil else { return false }
            try Data([0xFF]).write(to: file)
            guard cache.load() == nil else { return false }
        } catch { return false }
        cache.remember(next)
        return cache.load() == next
    }

    private static func callbackEffects() -> Bool {
        let id = UUID()
        var link = BLELinkLifecycle()
        guard link.activate(), let first = link.selected(id),
              link.connectionEnded(id, isCurrentObject: false) == .ignore,
              link.phase == .connecting(id, first),
              link.connectionEnded(id, isCurrentObject: true) == .unbind(.scan),
              link.connectionEnded(id, isCurrentObject: true) == .ignore,
              link.selected(id) != nil, link.connected(id),
              link.connectionEnded(id, isCurrentObject: false) == .ignore,
              link.isConnected,
              case .unbind(.retry(let retry)) =
                  link.connectionEnded(id, isCurrentObject: true),
              link.connectionEnded(id, isCurrentObject: true) == .ignore else { return false }
        link.deactivate(cancelling: id)
        guard !link.retryDue(retry), link.activate() else { return false }
        link.deferSavedLookupIfCancelling(id)
        link.noCandidate()
        return link.connectionEnded(id, isCurrentObject: false) == .lookup
            && link.connectionEnded(id, isCurrentObject: false) == .ignore
    }

    static func run() -> Bool {
        guard lookupOrder(), cacheFixture() else { return fail("live lookup, cache compatibility or fallback") }
        guard callbackEffects() else { return fail("connection callback action and publication ownership") }
        let saved = UUID(), replacement = UUID()
        var link = BLELinkLifecycle()
        guard link.activate(), !link.activate(), let first = link.selected(saved),
              !link.canSelect(replacement), !link.connected(replacement),
              link.ended(replacement) == nil, link.connected(saved),
              !link.attemptExpired(saved, ticket: first), link.isConnected,
              case .retry(let oldRetry) = link.ended(saved) else {
            return fail("activation, duplicate discovery, and connected timeout")
        }
        link.deactivate()
        guard link.activate(), let second = link.selected(saved), second != first,
              !link.retryDue(oldRetry), !link.attemptExpired(saved, ticket: first),
              link.attemptExpired(saved, ticket: second), link.awaitsCancellation(of: saved), !link.canSelect(saved),
              !link.connected(saved), let next = link.selected(replacement),
              link.cancellationEnded(saved) == .none, !link.awaitsCancellation(of: saved),
              link.connected(replacement), link.isConnected,
              !link.attemptExpired(replacement, ticket: next) else {
            return fail("late timeout, reconnect, and cancellation cannot replace the active link")
        }
        guard case .retry(let retry) = link.ended(replacement), link.retryDue(retry),
              !link.retryDue(retry), link.canSelect(saved), link.selected(saved) != nil,
              link.ended(saved) == .scan, link.phase == .scanning else {
            return fail("confirmed loss performs one lookup; pending loss returns to scan")
        }
        guard link.selected(saved) != nil else { return fail("select after scan") }
        link.deactivate(cancelling: saved)
        guard link.activate(), !link.canSelect(saved) else { return fail("stop excludes its pending cancellation") }
        link.deferSavedLookupIfCancelling(saved)
        link.noCandidate()
        guard link.phase == .scanning, link.cancellationEnded(saved) == .lookup, link.phase == .lookingUp,
              link.cancellationEnded(saved) == .none, link.selected(saved) != nil else {
            return fail("restart revisits a saved-only candidate once its cancellation completes")
        }
        link.deactivate(cancelling: saved)
        guard link.activate() else { return fail("radio can restart") }
        link.deferSavedLookupIfCancelling(saved)
        link.noCandidate()
        guard link.selected(replacement) != nil, link.cancellationEnded(saved) == .none, link.connected(replacement) else {
            return fail("deferred saved lookup cannot steal the replacement connection")
        }
        guard case .retry(let replacementRetry) = link.ended(replacement), link.retryDue(replacementRetry),
              let dropped = link.selected(saved), link.attemptExpired(saved, ticket: dropped),
              !link.canSelect(saved), link.cancellationEnded(saved) == .refreshScan,
              link.canSelect(saved) else { return fail("scan retries an advertisement missed during cancellation") }
        for _ in 0..<2 {
            guard link.scanCandidate(saved, id: { $0 }, systemConnected: { nil }) == saved,
                  let advertised = link.selected(saved), link.attemptExpired(saved, ticket: advertised),
                  link.cancellationEnded(saved) == .refreshScan else { return fail("test repeated advertiser timeout") }
        }
        guard link.scanCandidate(saved, id: { $0 }, systemConnected: { replacement }) == replacement,
              link.selected(replacement) != nil else { return fail("an eligible live link outranks repeated advertisements") }
        guard link.ended(replacement) == .scan,
              link.systemCandidate([replacement, saved], id: { $0 }, matches: { _ in true }) == saved,
              link.systemCandidate([replacement], id: { $0 }, matches: { _ in true }) == replacement else {
            return fail("two failed live remotes rotate, but the sole candidate can retry")
        }
        let advertiser = UUID()
        guard link.scanCandidate(advertiser, id: { $0 }, systemConnected: { replacement }) == advertiser,
              link.selected(advertiser) != nil else { return fail("a live failure cannot starve a healthy advertiser") }
        link.deactivate(cancelling: advertiser)
        guard link.phase == .inactive, link.radioUnavailable(), !link.radioUnavailable(),
              !link.canSelect(replacement) else { return fail("stop before cancellation still invalidates the old radio source") }
        guard link.activate(), let newRadioAttempt = link.selected(replacement), newRadioAttempt != dropped,
              !link.attemptExpired(saved, ticket: dropped) else { return fail("radio recovery invalidates old deadlines") }
        Swift.print("[BLE-LINK-TEST] activation, stale timers, cancellation, reselection and recovery pass; no radio")
        return true
    }

    private static func fail(_ description: String) -> Bool {
        Swift.print("[BLE-LINK-TEST] FAIL: \(description)")
        return false
    }
}
#endif
