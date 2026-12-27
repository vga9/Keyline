// Decoded remote microphone PCM -> gain and resampling -> on-demand loopback output.

import CoreAudio
import Foundation

final class AudioPipe {
    static let shared = AudioPipe()

    private let driverProfile = LoopbackDriverProfile.current
    private static let queueCapacity = StreamingRemotePCM.outputRate * 2

    private let stateLock = NSLock()
    // Keep conversion off the render lock. This also serializes phase updates.
    private let inputLock = NSLock()
    private var converter = StreamingRemotePCM()
    private var converterGeneration: UInt64?
    private var sessionGeneration: UInt64 = 0
    private var sessionActive = false
    // Stop/end-of-demand first blocks feeds, keeps IO briefly to drain already
    // decoded PCM, then releases the device at completion or a bounded deadline.
    // drainToken is the active drain's identity (0 = not draining); the
    // generation never resets, so stale callbacks cannot match a newer drain.
    private var drainGeneration: UInt64 = 0
    private var drainToken: UInt64 = 0
    private var drainTimeoutWork: DispatchWorkItem?
    private var drainCompletionWork: DispatchWorkItem?
    private var drainCompletionScheduled = false
    private var drainRenderedFrames = 0
    private var remoteInputEnabled: Bool
    private let output: AudioOutputIO
    private let endpoint: (LoopbackDriverProfile) -> AudioDeviceID?
    private let persistRemoteEnabled: (Bool) -> Void
    private let gain: () -> Float
    private let drainTimeout: TimeInterval
    private let schedule: (TimeInterval, @escaping () -> Void) -> DispatchWorkItem
    var isOutputIORunning: Bool { output.isRunning }
    var hasOutputIO: Bool { output.deviceID != nil }
    var remoteRenderedFrameCount: Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return remoteSessionRenderedFrames
    }

    private var pendingRemote = [Float](repeating: 0, count: queueCapacity)
    private var readIndex = 0
    private var queuedFrames = 0

    private var remoteSessionRenderedFrames = 0
    private var diagnosticsTimer: Timer?
    private var supplyMeter: AudioSupplyMeter?
    // Refresh runs on the main notification queue; audio fields use inputLock -> stateLock.
    private let diagnosticsRequested: Bool
    private let diagnosticsConsent: () -> Bool
    private var diagnosticsEnabled = false
    private var diagnosticsStopped = false
    private var diagnosticsObserver: NSObjectProtocol?

    var onRouteChanged: ((Bool) -> Void)?
    var onOutputFailure: ((String) -> Void)?
    private(set) var outputFailure: String?

    init(output: AudioOutputIO = HALAudioOutputIO(),
         endpoint: @escaping (LoopbackDriverProfile) -> AudioDeviceID? = { $0.endpoint(in: CoreAudioDeviceCatalog.devices())?.id },
         remoteEnabled: Bool = false,
         gain: @escaping () -> Float = { Float(AppStorage.remoteGain) },
         persistRemoteEnabled: @escaping (Bool) -> Void = { AppStorage.remoteInputEnabled = $0 },
         diagnosticsEnabled: Bool = ProcessInfo.processInfo.environment["KEYLINE_AUDIO_DIAGNOSTICS"] == "1",
         diagnosticsConsent: @escaping () -> Bool = { KeylineDiagnostics.collectionEnabled },
         drainTimeout: TimeInterval = 0.5,
         schedule: @escaping (TimeInterval, @escaping () -> Void) -> DispatchWorkItem = { delay, work in
             let item = DispatchWorkItem(block: work)
             DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
             return item
         }) {
        self.output = output
        self.endpoint = endpoint
        self.persistRemoteEnabled = persistRemoteEnabled
        self.gain = gain
        self.drainTimeout = drainTimeout
        self.schedule = schedule
        self.diagnosticsRequested = diagnosticsEnabled
        self.diagnosticsConsent = diagnosticsConsent
        remoteInputEnabled = remoteEnabled

        // Capability consent is not an audio session. No IOProc until capture.
        if diagnosticsRequested {
            diagnosticsObserver = NotificationCenter.default.addObserver(forName: KeylineDiagnostics.changed, object: nil, queue: .main) { [weak self] _ in
                self?.refreshDiagnostics()
            }
            refreshDiagnostics()
        }
    }

    deinit {
        if let diagnosticsObserver { NotificationCenter.default.removeObserver(diagnosticsObserver) }
        diagnosticsTimer?.invalidate()
    }

    // MARK: - Public input API

    func feed(_ frame: RemotePCMFrame, inputGain: Float = 1) {
        guard inputGain.isFinite, inputGain >= 0 else { return }
        inputLock.lock()
        defer { inputLock.unlock() }

        stateLock.lock()
        let active = sessionActive && remoteInputEnabled
        let generation = sessionGeneration
        stateLock.unlock()
        guard active else { return }

        if converterGeneration != generation {
            converter = StreamingRemotePCM()
            converterGeneration = generation
        }
        let level = inputGain * gain()
        guard level.isFinite, level >= 0 else { return }
        let converted = converter.convert(frame, gain: level)
        let peak: Float = diagnosticsEnabled ? converted.samples.reduce(0) { max($0, abs($1)) } : 0

        stateLock.lock()
        defer { stateLock.unlock() }
        guard sessionActive, remoteInputEnabled, sessionGeneration == generation else { return }
        let dropped = appendRemoteLocked(converted.samples)
        supplyMeter?.fed(inputFrames: frame.frameCount, clipped: converted.clipped, dropped: dropped, peak: peak)
    }

    /// A source can restart its PCM stream without giving up the loopback IO.
    func beginRemotePCMStream() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard sessionActive, remoteInputEnabled else { return }
        // Pending PCM belongs to the old stream too: don't replay it after START.
        // The new generation also invalidates conversion already in flight.
        clearPendingBuffersLocked()
    }

    /// Begin/end this process's audio stream, independent of keyboard/control.
    /// A stopped session owns no IOProc. Consent and device registration remain.
    @discardableResult
    func setRemoteActive(_ active: Bool) -> Bool {
        if active {
            if isSessionOutputActive && output.isRunning { return true }
            guard isRemoteInputEnabled else { return false }
            var cancelledTimeout: DispatchWorkItem?
            var cancelledCompletion: DispatchWorkItem?
            var resumingDrain = false
            stateLock.lock()
            if drainToken != 0 {
                let cancelled = cancelDrainLocked()
                cancelledTimeout = cancelled.timeout
                cancelledCompletion = cancelled.completion
                resumingDrain = output.isRunning
                drainToken = 0
                drainCompletionScheduled = false
                drainRenderedFrames = 0
                // Never replay the previous session's tail on a new demand.
                clearPendingBuffersLocked()
            }
            stateLock.unlock()
            cancelledTimeout?.cancel()
            cancelledCompletion?.cancel()
            if resumingDrain {
                // Keep the unreleased IOProc for the new session.
                stateLock.lock()
                remoteSessionRenderedFrames = 0
                sessionActive = true
                stateLock.unlock()
                outputFailure = nil
                print("[AUDIO] 遥控器音频转发开启 · 沿用未释放的 IOProc")
                return true
            }
            guard let device = endpoint(driverProfile), startOutputDevice(device) else {
                reportOutputFailure("音频通道启动失败，未开始转发；按键控制不受影响。")
                return false
            }
            outputFailure = nil
            stateLock.lock()
            clearPendingBuffersLocked()
            remoteSessionRenderedFrames = 0
            sessionActive = true
            stateLock.unlock()
            print("[AUDIO] 遥控器音频转发开启 · IOProc 已启动")
            onRouteChanged?(true)
            return true
        }
        return stopRemoteOutput()
    }

    private func stopRemoteOutput() -> Bool {
        let hadOutput = hasOutputIO
        stateLock.lock()
        if drainToken != 0 {
            // Repeated stop reports during an active drain are idempotent.
            stateLock.unlock()
            return true
        }
        let wasActive = sessionActive
        sessionActive = false
        if wasActive && queuedFrames > 0 && output.isRunning {
            drainGeneration &+= 1
            if drainGeneration == 0 { drainGeneration = 1 }
            let token = drainGeneration
            drainToken = token
            let pending = queuedFrames
            drainRenderedFrames = 0
            drainCompletionScheduled = false
            stateLock.unlock()
            let work = schedule(drainTimeout) { [weak self] in
                self?.completeDrain(token: token, timedOut: true)
            }
            stateLock.lock()
            if drainToken == token { drainTimeoutWork = work } else { work.cancel() }
            stateLock.unlock()
            print("[AUDIO] 遥控器音频转发停止中 · 排空尾部 \(pending) 帧（上限 \(Int(drainTimeout * 1000))ms）")
            return true
        }
        clearPendingBuffersLocked()
        stateLock.unlock()
        return releaseOutput(notify: wasActive || hadOutput)
    }

    private func releaseOutput(notify: Bool) -> Bool {
        let released = output.stop()
        if !released { reportOutputFailure("音频转发已停止，但音频资源释放失败，正在重试。") }
        else if notify { outputFailure = nil }
        if notify {
            print("[AUDIO] 遥控器音频转发停止 · IOProc 释放=\(released)")
            onRouteChanged?(false)
        }
        return released
    }

    // Main-queue completion for a drained tail; token guards stale work.
    private func completeDrain(token: UInt64, timedOut: Bool) {
        stateLock.lock()
        guard drainToken == token else { stateLock.unlock(); return }
        let remaining = queuedFrames
        let drained = drainRenderedFrames
        drainToken = 0
        drainCompletionScheduled = false
        drainRenderedFrames = 0
        #if DEBUG
        lastDrainDroppedFrames = remaining
        #endif
        let timeoutWork = drainTimeoutWork; drainTimeoutWork = nil
        let completionWork = drainCompletionWork; drainCompletionWork = nil
        clearPendingBuffersLocked()
        stateLock.unlock()
        timeoutWork?.cancel()
        completionWork?.cancel()
        let released = output.stop()
        if !released { reportOutputFailure("音频转发已停止，但音频资源释放失败，正在重试。") }
        else { outputFailure = nil }
        let detail: String
        if timedOut || remaining > 0 {
            detail = "已渲染=\(drained) 超时丢弃=\(remaining)"
        } else {
            detail = "已渲染=\(drained)"
        }
        print("[AUDIO] 遥控器音频转发停止 · IOProc 释放=\(released) 尾部\(detail)")
        onRouteChanged?(false)
    }

    private func cancelDrainLocked() -> (timeout: DispatchWorkItem?, completion: DispatchWorkItem?) {
        let timeout = drainTimeoutWork
        let completion = drainCompletionWork
        drainTimeoutWork = nil
        drainCompletionWork = nil
        return (timeout, completion)
    }

    private func forceStopOutput() -> Bool {
        let hadOutput = hasOutputIO
        stateLock.lock()
        let wasActive = sessionActive
        let wasDraining = drainToken != 0
        sessionActive = false
        drainToken = 0
        drainCompletionScheduled = false
        drainRenderedFrames = 0
        let cancelled = cancelDrainLocked()
        clearPendingBuffersLocked()
        stateLock.unlock()
        cancelled.timeout?.cancel()
        cancelled.completion?.cancel()
        return releaseOutput(notify: wasActive || hadOutput || wasDraining)
    }

    /// Cleanup retries never restart a session or interfere with HID/BLE control.
    func retryOutputCleanup() {
        stateLock.lock()
        let busy = sessionActive || drainToken != 0
        stateLock.unlock()
        guard !busy, hasOutputIO else { return }
        if output.stop() { outputFailure = nil; onRouteChanged?(false) }
    }

    private func reportOutputFailure(_ message: String) {
        outputFailure = message
        onOutputFailure?(message)
    }

    func setRemoteInputEnabled(_ enabled: Bool) {
        stateLock.lock()
        let changed = remoteInputEnabled != enabled
        remoteInputEnabled = enabled
        stateLock.unlock()

        persistRemoteEnabled(enabled)
        // Revoking consent is immediate; it never waits for a drain deadline.
        if !enabled { _ = forceStopOutput() }
        if changed {
            print("[AUDIO] 遥控器音频许可 · \(enabled ? "ON" : "OFF")")
            onRouteChanged?(isSessionOutputActive)
        }
    }

    var isSessionOutputActive: Bool { inputState.active }
    var isRemoteInputEnabled: Bool { inputState.enabled }
    /// Read-only endpoint discovery. Availability is not ownership/running state.
    var isOutputDeviceAvailable: Bool {
        driverProfile == LoopbackDriverProfile.current && endpoint(driverProfile) != nil
    }

    func stop() {
        diagnosticsStopped = true
        if let diagnosticsObserver { NotificationCenter.default.removeObserver(diagnosticsObserver) }
        diagnosticsObserver = nil
        setDiagnosticCollection(false)
        // Application exit is not a session tail; release without waiting.
        _ = forceStopOutput()
    }

    // MARK: - Queue and resampling

    private var inputState: (active: Bool, enabled: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (sessionActive, remoteInputEnabled)
    }

    /// Drop oldest audio under backpressure so latency cannot grow without bound.
    private func appendRemoteLocked(_ samples: [Float]) -> Int {
        guard !samples.isEmpty else { return 0 }
        let capacity = pendingRemote.count
        let dropped = max(0, queuedFrames + samples.count - capacity)
        let evicted = min(queuedFrames, dropped)
        readIndex = (readIndex + evicted) % capacity
        queuedFrames -= evicted

        let start = dropped - evicted
        let count = samples.count - start
        let writeIndex = (readIndex + queuedFrames) % capacity
        let first = min(count, capacity - writeIndex)
        pendingRemote.replaceSubrange(writeIndex..<(writeIndex + first), with: samples[start..<(start + first)])
        if first < count {
            pendingRemote.replaceSubrange(0..<(count - first), with: samples[(start + first)...])
        }
        queuedFrames += count
        return dropped
    }

    // MARK: - CoreAudio direct output

    @discardableResult
    private func startOutputDevice(_ deviceID: AudioDeviceID) -> Bool {
        output.start(deviceID: deviceID) { [weak self] in self?.render($0) }
    }

    private func render(_ outputData: UnsafeMutablePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(outputData)
        guard let first = buffers.first else { return }
        let firstChannels = max(1, Int(first.mNumberChannels))
        let frameCount = Int(first.mDataByteSize) /
            MemoryLayout<Float>.size /
            firstChannels
        guard frameCount > 0 else { return }

        // Write straight into HAL's buffers; no scratch allocation, compaction or logging.
        stateLock.lock()
        let active = sessionActive
        let draining = drainToken != 0
        let taken = active || draining ? min(queuedFrames, frameCount) : 0
        let capacity = pendingRemote.count
        for buffer in buffers {
            guard let data = buffer.mData else { continue }
            let channelCount = max(1, Int(buffer.mNumberChannels))
            let writableFrames = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size / channelCount
            let output = data.assumingMemoryBound(to: Float.self)
            var index = readIndex
            let copiedFrames = min(taken, writableFrames)
            for frame in 0..<copiedFrames {
                let sample = pendingRemote[index]
                for channel in 0..<channelCount { output[frame * channelCount + channel] = sample }
                index += 1
                if index == capacity { index = 0 }
            }
            for frame in copiedFrames..<writableFrames {
                for channel in 0..<channelCount { output[frame * channelCount + channel] = 0 }
            }
        }
        readIndex = (readIndex + taken) % capacity
        queuedFrames -= taken
        if active { supplyMeter?.rendered(requested: frameCount, supplied: taken) }
        remoteSessionRenderedFrames += taken
        var completedToken: UInt64?
        if draining {
            drainRenderedFrames += taken
            if queuedFrames == 0, !drainCompletionScheduled {
                drainCompletionScheduled = true
                completedToken = drainToken
            }
        }
        stateLock.unlock()
        if let completedToken { scheduleDrainCompletion(completedToken) }
    }

    private func scheduleDrainCompletion(_ token: UInt64) {
        let work = schedule(0) { [weak self] in
            self?.completeDrain(token: token, timedOut: false)
        }
        stateLock.lock()
        if drainToken == token, drainCompletionScheduled {
            drainCompletionWork = work
            stateLock.unlock()
        } else {
            stateLock.unlock()
            work.cancel()
        }
    }

    private func clearPendingBuffersLocked() {
        readIndex = 0
        queuedFrames = 0
        sessionGeneration &+= 1
        supplyMeter?.resetStream()
    }

    // MARK: - Diagnostics

    private func refreshDiagnostics() {
        setDiagnosticCollection(!diagnosticsStopped && diagnosticsRequested && diagnosticsConsent())
    }

    private func setDiagnosticCollection(_ enabled: Bool) {
        inputLock.lock()
        stateLock.lock()
        let changed = diagnosticsEnabled != enabled
        diagnosticsEnabled = enabled
        if changed { supplyMeter = enabled ? AudioSupplyMeter() : nil }
        stateLock.unlock()
        inputLock.unlock()
        guard changed else { return }
        diagnosticsTimer?.invalidate()
        diagnosticsTimer = nil
        if enabled { startDiagnosticsTimer() }
    }

    private func takeSupplySnapshot() -> (window: AudioSupplyMeter.Window, active: Bool, queued: Int)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let window = supplyMeter?.takeWindow() else { return nil }
        return (window, sessionActive, queuedFrames)
    }

    private func startDiagnosticsTimer() {
        diagnosticsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let snapshot = self?.takeSupplySnapshot() else { return }
            let meter = snapshot.window
            guard meter.renderCallbacks > 0 || meter.remoteBuffers > 0 else { return }
            let clippedPercent = meter.inputFrames > 0 ? 100 * Double(meter.clippedInputFrames) / Double(meter.inputFrames) : 0
            let fields = [
                "[AUDIO-METER] forwarding=\(snapshot.active ? "on" : "off") remoteBuffers=\(meter.remoteBuffers)",
                "remoteQueued=\(snapshot.queued) peak=\(String(format: "%.4f", meter.peak)) renders=\(meter.renderCallbacks)",
                "clippedInput=\(meter.clippedInputFrames) inputFrames=\(meter.inputFrames) clippedPercent=\(String(format: "%.3f", clippedPercent))",
                "droppedOutput=\(meter.droppedOutputFrames) leadingZeroFill=\(meter.leadingZeroFillFrames)",
                "missingOutput=\(meter.missingOutputFrames) longestOutputGap=\(meter.longestOutputGapFrames)"
            ]
            print(fields.joined(separator: " "))
        }
    }

    #if DEBUG
    private var lastDrainDroppedFrames = 0
    var hasDiagnosticsTimerForTest: Bool { diagnosticsTimer?.isValid == true }
    var lastDrainDroppedFramesForTest: Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return lastDrainDroppedFrames
    }
    func takeSupplyTestWindow() -> AudioSupplyMeter.Window? { takeSupplySnapshot()?.window }
    #endif
}
