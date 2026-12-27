import Foundation

/// Converts session events into local input delivery. Runs synchronously on
/// the session's queue; observers can revoke the stream before PCM is sent.
final class ATVVAudioDelivery {
    enum Output {
        case stream(Bool, Int), began(UInt8, Int), ended(UInt8)
        case demand, openFailed(UInt16), frame, level(Double, Int)
    }

    private let sink: RemotePCMOutput
    private let logTag: String
    private let permitted: () -> Bool
    private let publish: (Output) -> Void
    private let time: () -> UInt64
    private var samples: ATVVStreamMetrics?
    private var epoch: UInt64 = 0
    private(set) var initialSyncs = 0
    var hasStream: Bool { samples != nil }

    init(sink: RemotePCMOutput, logTag: String, permitted: @escaping () -> Bool,
         time: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
         publish: @escaping (Output) -> Void) {
        self.sink = sink
        self.logTag = logTag
        self.permitted = permitted
        self.time = time
        self.publish = publish
    }

    func discardPendingSyncs() { initialSyncs = 0 }

    func synchronized() {
        if samples == nil { initialSyncs += 1 }
        else { samples?.synced() }
    }

    /// Separate retirement from observation so link-loss callbacks see cleared state.
    func retire(reason: UInt8, hadStream: Bool) {
        let summary = samples
        epoch &+= 1
        samples = nil
        discardPendingSyncs()
        guard hadStream else { return }
        if let summary {
            let level = summary.aggregate
            let first = summary.firstDelay.map { String($0 / 1_000_000) } ?? "n/a"
            print("[\(logTag)] AUDIO_SUMMARY streamID=\(summary.streamID) frames=\(summary.frames) samples=\(level.samples) peak=\(level.peak) rms=\(Int(level.rms.rounded())) db=\(Int(level.decibels.rounded())) clipped=\(summary.clipped) syncs=\(summary.syncs) startToFrameMs=\(first) maxFrameGapMs=\(summary.longestGap / 1_000_000)")
        }
        print("[\(logTag)] AUDIO_STOP reason=0x\(String(reason, radix: 16))")
    }

    func notifyEnd(reason: UInt8, rate: Int?, reportWithoutStream: Bool = false) {
        let endingEpoch = epoch
        if let rate { publish(.stream(false, rate)) }
        // A STOP can also release a voice key; do not gate it on PCM state.
        if rate != nil || reportWithoutStream { publish(.ended(reason)) }
        if epoch == endingEpoch { publish(.level(-120, 0)) }
    }

    func consume(_ event: ATVVVoiceSession.Event) {
        switch event {
        case .search: publish(.demand)
        case let .started(reason, rate, id):
            epoch &+= 1
            let current = epoch
            samples = ATVVStreamMetrics(streamID: id, initialSyncs: initialSyncs, start: time())
            discardPendingSyncs()
            print("[\(logTag)] AUDIO_START reason=0x\(String(reason, radix: 16)) streamID=\(id)")
            publish(.stream(true, rate))
            guard current == epoch else { return }
            publish(.began(reason, rate))
            sink.beginStream { self.canDeliver(epoch: current) }
        case let .stopped(reason, rate):
            retire(reason: reason, hadStream: true)
            notifyEnd(reason: reason, rate: rate, reportWithoutStream: true)
        case let .openError(code):
            print("[\(logTag)] MIC_OPEN error: 0x\(String(code, radix: 16))")
            publish(.openFailed(code))
        case let .frame(frame, byteCount):
            deliver(frame, byteCount: byteCount)
        }
    }

    private func canDeliver(epoch expected: UInt64) -> Bool {
        guard expected == epoch, permitted() else { return false }
        // The permission callback can synchronously invalidate the stream.
        return expected == epoch
    }

    private func deliver(_ frame: VoiceAudioFrame, byteCount: Int) {
        guard let measurement = samples?.record(frame.samples, at: time()), let snapshot = samples else { return }
        let current = epoch
        publish(.frame)
        guard current == epoch else { return }
        if snapshot.frames == 1 || snapshot.frames.isMultiple(of: 200) {
            let latency = snapshot.firstDelay.map { " firstFrameMs=\($0 / 1_000_000)" } ?? ""
            print("[\(logTag)] AUDIO_FRAMES count=\(snapshot.frames) samples=\(snapshot.aggregate.samples) recentPeak=\(measurement.peak)\(snapshot.frames == 1 ? latency : "")")
        }
        let detailed = KeylineDiagnostics.audioDetailsEnabled
        if detailed && snapshot.frames <= 5 {
            print("[AUDIO-DIAG] frame#\(snapshot.frames - 1) bytes=\(byteCount) samples=\(frame.samples.count)")
        }
        frame.forwardPCM(to: sink) { self.canDeliver(epoch: current) }
        guard current == epoch, let level = measurement.level else { return }
        if detailed {
            print(String(format: "[LVL] ATVV rms=%.0f peak=%d %.0f dBFS", level.rms, level.peak, level.decibels))
        }
        publish(.level(level.decibels, level.peak))
    }
}
