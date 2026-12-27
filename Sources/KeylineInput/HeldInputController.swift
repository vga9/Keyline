/// Owns only the outputs acquired by physical input edges. The caller serializes
/// access (the macOS adapter uses the main run loop). No platform or app policy.
public final class HeldInputController<Input: Hashable, Output: Hashable> {
    public struct Change: Equatable {
        public let output: Output
        public let down: Bool
        public var isRepeat: Bool = false
    }

    /// Must prepare the entire batch before dispatch. False means nothing sent;
    /// true means dispatched, not acknowledged or executed by a target app.
    private let dispatch: ([Change]) -> Bool
    private var held: [Input: [Output]] = [:]
    private var owners: [Output: Int] = [:]
    private var order: [Input] = []
    private var pendingRelease = Set<Input>()
    private var pendingCancellation = Set<Input>()

    public init(dispatch: @escaping ([Change]) -> Bool) { self.dispatch = dispatch }
    public var activeInputs: Set<Input> { Set(held.keys) }

    /// An empty binding is latched too: an unmatched press must not acquire a
    /// binding halfway through a hold when the foreground app/config changes.
    @discardableResult
    public func press(_ input: Input, outputs: [Output]) -> Bool {
        guard held[input] == nil else { return true }
        var unique: [Output] = [], seen = Set<Output>()
        for output in outputs where seen.insert(output).inserted { unique.append(output) }
        let changes = unique.filter { owners[$0] == nil }.map { Change(output: $0, down: true) }
        let sent = changes.isEmpty || dispatch(changes)
        // Failed downs are not retried by duplicate reports from the same hold.
        held[input] = sent ? unique : []
        order.append(input)
        if sent { for output in unique { owners[output, default: 0] += 1 } }
        return sent
    }

    /// Repeats only the held terminal key, not its modifier downs or a down/up
    /// macro. Ownership and physical-up balance remain unchanged.
    @discardableResult
    public func repeatLastOutput(_ input: Input) -> Bool {
        guard !pendingRelease.contains(input), let output = held[input]?.last else { return false }
        return dispatch([Change(output: output, down: true, isRepeat: true)])
    }

    @discardableResult
    public func release(_ input: Input) -> Bool {
        pendingCancellation.remove(input)
        guard let outputs = held[input] else { return true }
        let changes = outputs.reversed().filter { owners[$0] == 1 }.map { Change(output: $0, down: false) }
        // Preserve ownership on preparation failure so cleanup can retry.
        guard changes.isEmpty || dispatch(changes) else {
            pendingRelease.insert(input)
            return false
        }
        pendingRelease.remove(input)
        for output in outputs {
            let remaining = (owners[output] ?? 1) - 1
            owners[output] = remaining == 0 ? nil : remaining
        }
        held.removeValue(forKey: input)
        order.removeAll { $0 == input }
        return true
    }

    /// End an output after a configuration change but consume the rest of the
    /// same physical hold. The new binding starts only on a fresh physical down.
    @discardableResult
    public func cancel(_ input: Input) -> Bool {
        guard held[input] != nil else { return true }
        let physicalAlreadyUp = pendingRelease.contains(input) && !pendingCancellation.contains(input)
        guard release(input) else {
            if !physicalAlreadyUp { pendingCancellation.insert(input) }
            return false
        }
        return physicalAlreadyUp || press(input, outputs: [])
    }

    /// Retry only failed cleanup, never a failed down or an ordinary held input.
    @discardableResult
    public func retryReleases() -> Bool {
        var succeeded = true
        for input in order.reversed() where pendingRelease.contains(input) {
            let sent = pendingCancellation.contains(input) ? cancel(input) : release(input)
            if !sent { succeeded = false }
        }
        return succeeded
    }

    @discardableResult
    public func releaseAll(where matches: (Input) -> Bool = { _ in true }) -> Bool {
        var succeeded = true
        for input in order.reversed() where matches(input) {
            if !release(input) { succeeded = false }
        }
        return succeeded
    }
}
