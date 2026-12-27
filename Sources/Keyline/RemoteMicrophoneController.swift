import Foundation

/// Device-transport result shared by BLE and the demand-driven audio controller.
enum RemoteMicrophoneOpenResult: Equatable {
    case sent
    case alreadyStreaming
    case retryAfter(TimeInterval)
    case unavailable
    case failed(String)
}

/// Generic audio demand owns capture; physical edges only own keyboard input.
/// Main-run-loop confined. No IME identity, scheme state or default-input writes.
final class RemoteMicrophoneController {
    let voiceButtons = RemoteVoiceButtons()
    var open: (SupportedRemoteID) -> RemoteMicrophoneOpenResult = { _ in .unavailable }
    var close: (SupportedRemoteID) -> Void = { _ in }
    var outputChanged: (Bool) -> Void = { _ in }
    var report: (String) -> Void = { _ in }
    var changed: () -> Void = {}
    // Injectable scheduling makes timeouts/races testable without real I/O.
    var schedule: (Double, @escaping () -> Void) -> DispatchWorkItem = { delay, work in
        let item = DispatchWorkItem(block: work)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return item
    }
    private var streaming = Set<SupportedRemoteID>()
    private var received = Set<SupportedRemoteID>()
    private var hostOutstanding = Set<SupportedRemoteID>()
    private var pending: [SupportedRemoteID: UUID] = [:]
    private var opening: [SupportedRemoteID: DispatchWorkItem] = [:]
    private var closing: [SupportedRemoteID: UUID] = [:]
    private var closeFailed = Set<SupportedRemoteID>()
    var closePendingCount: Int { closing.count }
    var teardownUnconfirmed: Bool { !closeFailed.isEmpty }
    private var heldStopTimeouts: [SupportedRemoteID: (token: UUID, work: DispatchWorkItem)] = [:]
    private var closeTimeouts: [SupportedRemoteID: DispatchWorkItem] = [:]
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private var lastFrameAt: [SupportedRemoteID: TimeInterval] = [:]
    private var frameTimeouts: [SupportedRemoteID: DispatchWorkItem] = [:]
    private var failed = Set<SupportedRemoteID>()
    private var restarts: [SupportedRemoteID: Int] = [:]
    private var suspensions = Set<String>()
    private var outputActive = false
    private var lastPublishedStatus = ""
    private(set) var receivedFrameCount = 0
    private(set) var enabled = false
    private(set) var demand: AudioClientDemand = .unknown
    private(set) var source: SupportedRemoteID?
    private(set) var desired: SupportedRemoteID?
    var isReceiving: Bool { desired.map { allowsAudio($0) && received.contains($0) } ?? false }
    var clientCount: Int { if case let .active(count) = demand { return count }; return 0 }
    var status: String {
        if teardownUnconfirmed { return "音频停止未确认，请重新连接遥控器" }
        if !enabled { return "未接入" }
        if !suspensions.isEmpty { return "音频已暂停" }
        if demand == .unknown { return "无法确认音频需求" }
        if demand == .idle { return "等待使用" }
        guard let source else { return "等待音频遥控器连接" }
        if failed.contains(source) { return "音频连接失败，请重新启用接入" }
        return isReceiving ? "按需传输中" : "正在连接音频"
    }
    func setEnabled(_ value: Bool) {
        let revoking = enabled && !value
        if enabled != value { failed.removeAll(); restarts.removeAll() }
        enabled = value
        if value {
            for remote in Array(closing.keys) { closeTimeouts.removeValue(forKey: remote)?.cancel(); requestClose(remote) }
        }
        reconcile(forceCloseHeld: revoking)
    }
    func setDemand(_ value: AudioClientDemand, source: SupportedRemoteID?) {
        if value == .idle || self.source != source { failed.removeAll(); restarts.removeAll() }
        demand = value; self.source = source
        reconcile()
    }
    func suspend(_ reason: String) { suspensions.insert(reason); releaseAllVoiceButtons(); reconcile() }
    func resume(_ reason: String) { suspensions.remove(reason); reconcile() }
    func allowsAudio(_ remote: SupportedRemoteID) -> Bool {
        enabled && suspensions.isEmpty && desired == remote && streaming.contains(remote) && closing[remote] == nil && !failed.contains(remote)
    }
    /// An input-only gesture; negotiating audio is not an audio demand signal.
    func voiceButtonBeforeNegotiation(_ remote: SupportedRemoteID, down: Bool) {
        if down {
            voiceButtons.press(remote)
        } else {
            heldStopTimeouts.removeValue(forKey: remote)?.work.cancel()
            voiceButtons.release(remote)
        }
    }
    func searchRequested(_ remote: SupportedRemoteID) {
        // Read current policy, not allowsAudio (which requires a running stream).
        // Reconcile retains pending/open/close deduplication for repeated reports.
        guard desired == remote else { return }
        reconcile()
    }
    func audioStarted(_ remote: SupportedRemoteID, reason: UInt8) {
        streaming.insert(remote)
        received.remove(remote); lastFrameAt[remote] = now()
        hostOutstanding.remove(remote)
        cancelOpening(remote)
        let isClosing = closing[remote] != nil
        // Only a fresh physical DOWN supersedes safety cleanup for an older
        // hold. Late STARTs while disabled or closing still need that cleanup.
        if remote == .chromecast, reason == 3, enabled, suspensions.isEmpty, !isClosing {
            heldStopTimeouts.removeValue(forKey: remote)?.work.cancel()
        }
        voiceButtons.streamStarted(remote, reason: reason)
        // Maintain stop/PCM policy even if a new physical press arrives.
        if isClosing { close(remote); publish(); return }
        reconcile()
        if allowsAudio(remote) { armFrameDeadline(remote) }
    }
    func audioFrame(_ remote: SupportedRemoteID) {
        guard allowsAudio(remote) else { return }
        receivedFrameCount += 1
        let first = received.insert(remote).inserted
        lastFrameAt[remote] = now()
        // One watchdog per stream; do not allocate/cancel a timer every frame.
        if frameTimeouts[remote] == nil { armFrameDeadline(remote) }
        if first { changed() }
    }
    func audioStopped(_ remote: SupportedRemoteID, reason: UInt8) {
        let wasStreaming = streaming.remove(remote) != nil
        received.remove(remote); frameTimeouts.removeValue(forKey: remote)?.cancel()
        let wasClosing = closing[remote] != nil
        // 0xFE is BLEBridge's local timeout cleanup, not a device close ACK.
        if reason != 0xFE {
            closing.removeValue(forKey: remote)
            closeTimeouts.removeValue(forKey: remote)?.cancel()
            closeFailed.remove(remote)
            if wasClosing { hostOutstanding.remove(remote) }
        }
        if reason == 2 {
            heldStopTimeouts.removeValue(forKey: remote)?.work.cancel()
            voiceButtons.streamStopped(remote, reason: reason); restarts[remote] = 0
        }
        else if wasStreaming && !wasClosing && desired == remote {
            if remote == .chromecast { voiceButtons.release(remote) }
            restarts[remote, default: 0] += 1
            if restarts[remote, default: 0] > 3 { fail(remote) }
        }
        // Publish teardown now. A fresh open is driven by the next demand poll,
        // after the BLE bridge has finished resetting the previous stream.
        publish()
    }
    func disconnected(_ remote: SupportedRemoteID) {
        heldStopTimeouts.removeValue(forKey: remote)?.work.cancel()
        voiceButtons.release(remote); streaming.remove(remote); received.remove(remote)
        hostOutstanding.remove(remote); cancelOpening(remote)
        closing.removeValue(forKey: remote); closeFailed.remove(remote); closeTimeouts.removeValue(forKey: remote)?.cancel()
        frameTimeouts.removeValue(forKey: remote)?.cancel(); failed.remove(remote)
        if source == remote { source = nil; desired = nil }
        publish()
    }
    func reconcile(forceCloseHeld: Bool = false) {
        if enabled, suspensions.isEmpty, case .active(let count) = demand, count > 0,
           let source, !failed.contains(source) { desired = source }
        else { desired = nil }
        for remote in SupportedRemoteID.allCases where remote != desired {
            let hadPending = pending[remote] != nil
            cancelOpening(remote)
            frameTimeouts.removeValue(forKey: remote)?.cancel(); received.remove(remote)
            // Let an ordinary end-of-demand await a real UP. Explicit Stop
            // must close capture even if that edge never arrives.
            let held = voiceButtons.isHeld(remote)
            if (!held || forceCloseHeld), closing[remote] == nil,
               streaming.contains(remote) || hadPending || hostOutstanding.contains(remote) {
                if held { armHeldStopDeadline(remote) }
                requestClose(remote)
            }
        }
        if let desired, !streaming.contains(desired), pending[desired] == nil, closing[desired] == nil { requestOpen(desired) }
        if let desired, allowsAudio(desired), frameTimeouts[desired] == nil { armFrameDeadline(desired) }
        publish()
    }
    func stop() { suspensions.insert("shutdown"); releaseAllVoiceButtons(); reconcile() }
    private func releaseAllVoiceButtons() {
        heldStopTimeouts.values.forEach { $0.work.cancel() }
        heldStopTimeouts.removeAll()
        voiceButtons.releaseAll()
    }
    private func armHeldStopDeadline(_ remote: SupportedRemoteID) {
        heldStopTimeouts.removeValue(forKey: remote)?.work.cancel()
        let token = UUID()
        let work = schedule(2) { [weak self] in
            guard let self, self.heldStopTimeouts[remote]?.token == token else { return }
            self.heldStopTimeouts.removeValue(forKey: remote)
            // MIC_CLOSE can end the device's control gesture before it emits
            // a physical UP. Balance output once without calling it a mic ACK.
            self.voiceButtons.release(remote)
        }
        heldStopTimeouts[remote] = (token, work)
    }
    func openFailed(_ remote: SupportedRemoteID) { fail(remote); reconcile() }
    private func fail(_ remote: SupportedRemoteID) {
        failed.insert(remote); cancelOpening(remote)
        frameTimeouts.removeValue(forKey: remote)?.cancel()
        report("遥控器音频未就绪；请重新启用音频接入。快捷键映射不受影响。")
    }
    private func cancelOpening(_ remote: SupportedRemoteID) {
        pending.removeValue(forKey: remote); opening.removeValue(forKey: remote)?.cancel()
    }
    private func requestOpen(_ remote: SupportedRemoteID, attempt: Int = 0) {
        guard desired == remote, pending[remote] == nil, closing[remote] == nil else { return }
        let token = UUID(); pending[remote] = token
        switch open(remote) {
        case .sent:
            hostOutstanding.insert(remote)
            opening[remote] = schedule(2) { [weak self] in
                guard let self, self.pending[remote] == token else { return }
                self.openFailed(remote)
            }
        case .alreadyStreaming:
            cancelOpening(remote); streaming.insert(remote); lastFrameAt[remote] = now(); armFrameDeadline(remote)
        case .retryAfter(let delay) where attempt < 8 && delay.isFinite && delay >= 0:
            opening[remote] = schedule(max(0.05, min(delay, 0.5))) { [weak self] in
                guard let self, self.pending[remote] == token else { return }
                self.pending.removeValue(forKey: remote)
                self.requestOpen(remote, attempt: attempt + 1)
            }
        default: fail(remote); desired = nil
        }
    }
    private func requestClose(_ remote: SupportedRemoteID) {
        let token = UUID(); closing[remote] = token
        closeTimeouts[remote] = schedule(2) { [weak self] in
            guard let self, self.closing[remote] == token else { return }
            // Don't turn an absent close ACK into permission for another open.
            self.closeFailed.insert(remote)
            self.fail(remote); self.publish()
        }
        close(remote)
    }
    private func armFrameDeadline(_ remote: SupportedRemoteID, after delay: TimeInterval = 3) {
        frameTimeouts.removeValue(forKey: remote)?.cancel()
        frameTimeouts[remote] = schedule(delay) { [weak self] in
            guard let self, self.allowsAudio(remote) else { return }
            self.frameTimeouts.removeValue(forKey: remote)
            let elapsed = self.now() - (self.lastFrameAt[remote] ?? self.now())
            if elapsed >= 3 { self.openFailed(remote) }
            else { self.armFrameDeadline(remote, after: max(0.05, 3 - elapsed)) }
        }
    }
    private func publish() {
        let active = SupportedRemoteID.allCases.contains(where: allowsAudio)
        if outputActive != active { outputActive = active; outputChanged(active) }
        let snapshot = "\(status)|\(demand)|\(String(describing: source))|\(active)|\(closing.count)"
        if lastPublishedStatus != snapshot { lastPublishedStatus = snapshot; changed() }
    }
}
