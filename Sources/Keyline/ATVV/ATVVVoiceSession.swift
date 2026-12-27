import Foundation

/// One voice session on the adapter's serial queue. The caller owns GATT
/// readiness, link loss and user demand; this module owns wire commands,
/// decoding and deadlines. Notifications arrive independently of host opens.
final class ATVVVoiceSession {
    enum Event {
        case search, started(UInt8, Int, UInt8), stopped(UInt8, Int?), frame(VoiceAudioFrame, Int), openError(UInt16)
    }

    static let localStopTimeout: UInt8 = 0xFE
    typealias Schedule = (TimeInterval, @escaping () -> Void) -> DispatchWorkItem

    private let send: (Data) -> Bool
    private let allowsKeepAlive: () -> Bool
    private let emit: (Event) -> Void
    private let schedule: Schedule
    private var wire = ATVVProtocol()
    private var streamID: UInt8?
    private var lastStreamID: UInt8 = 0
    private var waitingForSync = false
    private var closeDeadline: (ticket: UInt64, work: DispatchWorkItem)?
    private var keepAlive: (ticket: UInt64, work: DispatchWorkItem)?
    private var ticket: UInt64 = 0

    init(send: @escaping (Data) -> Bool, allowsKeepAlive: @escaping () -> Bool,
         emit: @escaping (Event) -> Void, schedule: @escaping Schedule = { delay, callback in
             let work = DispatchWorkItem(block: callback)
             DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
             return work
         }) {
        self.send = send
        self.allowsKeepAlive = allowsKeepAlive
        self.emit = emit
        self.schedule = schedule
    }

    deinit { closeDeadline?.work.cancel(); keepAlive?.work.cancel() }

    var streaming: Bool { streamID != nil }
    var codec: ATVVCodec? { wire.codec }
    var capabilityQuery: Data { wire.getCapabilitiesCommand }

    /// Negotiation does not itself open a microphone. Reset on connect uses
    /// stream zero and does not arm the capture-close deadline.
    func acceptCapabilities(_ capabilities: ATVVCapabilities) throws { try wire.acceptCapabilities(capabilities) }
    func resetRemoteStream() { if let command = try? wire.micCloseCommand(streamID: 0) { _ = send(command) } }

    func open(ready: Bool) -> RemoteMicrophoneOpenResult {
        if streaming { return .alreadyStreaming }
        guard ready else { return .retryAfter(0.15) }
        do {
            let command = try wire.micOpenCommand()
            wire.prepareForAudioStream()
            return send(command) ? .sent : .retryAfter(0.15)
        } catch { return .failed(error.localizedDescription) }
    }

    @discardableResult
    func close(force: Bool) -> Bool {
        guard force || streaming,
              let command = try? wire.micCloseCommand(streamID: streamID ?? lastStreamID) else { return false }
        cancelKeepAlive()
        guard send(command) else { return false }
        // Repeated client requests may resend a close but cannot extend the
        // deadline. START while a close is outstanding is still being closed.
        if closeDeadline == nil {
            let current = nextTicket()
            let work = schedule(1) { [weak self] in self?.closeExpired(current) }
            closeDeadline = (current, work)
        }
        return true
    }

    func closeBeforeUnlink() {
        if let streamID, let command = try? wire.micCloseCommand(streamID: streamID) { _ = send(command) }
    }

    /// Stop without notifying observers; the adapter finishes link teardown
    /// first, then publishes disconnect and the ending sample rate in order.
    func unbind() -> Int? {
        let rate = endStream()
        wire = ATVVProtocol()
        lastStreamID = 0
        return rate
    }

    func controlMessage(_ bytes: Data) -> VoiceControlMessage { wire.parseControl(bytes) }

    func receiveControl(_ event: VoiceControlMessage, audioReady: Bool) {
        switch event {
        case .startSearch: emit(.search)
        case let .audioStart(reason, codec, id):
            streamID = id
            lastStreamID = id
            waitingForSync = !audioReady && wire.capabilities?.version == .v10
            wire.beginAudioStream(codec: codec)
            cancelKeepAlive()
            emit(.started(reason, codec.sampleRate, id))
            if streaming && closeDeadline == nil && keepAlive == nil { armKeepAlive() }
        case .audioStop(let reason):
            let rate = endStream()
            emit(.stopped(reason, rate))
        case let .audioSync(codec, sequence, predictor, stepIndex):
            if audioReady { waitingForSync = false }
            wire.applyAudioSync(codec: codec, sequence: sequence, predictor: predictor, stepIndex: stepIndex)
        case .micOpenError(let code): emit(.openError(code))
        case .capabilities, .unknown: break
        }
    }

    func audioNotificationsLost() { waitingForSync = streaming && wire.capabilities?.version == .v10 }

    func receiveAudio(_ bytes: Data) {
        guard streaming, !waitingForSync, let frame = wire.decodeAudio(bytes), !frame.samples.isEmpty else { return }
        emit(.frame(frame, bytes.count))
    }

    private func nextTicket() -> UInt64 { ticket &+= 1; return ticket }

    private func cancelKeepAlive() { keepAlive?.work.cancel(); keepAlive = nil }

    private func armKeepAlive() {
        let current = nextTicket()
        let work = schedule(4) { [weak self] in self?.heartbeat(current) }
        keepAlive = (current, work)
    }

    private func heartbeat(_ current: UInt64) {
        guard keepAlive?.ticket == current, let streamID, closeDeadline == nil else { return }
        keepAlive = nil
        if allowsKeepAlive(), let command = try? wire.keepAliveCommand(streamID: streamID) { _ = send(command) }
        if streaming && closeDeadline == nil && keepAlive == nil { armKeepAlive() }
    }

    private func closeExpired(_ current: UInt64) {
        guard closeDeadline?.ticket == current else { return }
        closeDeadline = nil
        guard let rate = endStream() else { return }
        emit(.stopped(Self.localStopTimeout, rate))
    }

    private func endStream() -> Int? {
        let rate = streaming ? wire.codec?.sampleRate : nil
        streamID = nil
        waitingForSync = false
        closeDeadline?.work.cancel(); closeDeadline = nil
        cancelKeepAlive()
        wire.endAudioStream()
        return rate
    }
}
