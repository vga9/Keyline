/// Synchronous decoded PCM forwarding. Calibration belongs to the source, not the PCM format.
struct RemotePCMOutput {
    let onStreamStart: () -> Void
    let receive: (RemotePCMFrame, Float) -> Void

    init(onStreamStart: @escaping () -> Void = {}, receive: @escaping (RemotePCMFrame, Float) -> Void) {
        self.onStreamStart = onStreamStart
        self.receive = receive
    }

    func beginStream(allowsAudio: () -> Bool) {
        guard allowsAudio() else { return }
        onStreamStart()
    }

    func deliver(_ frame: RemotePCMFrame, inputGain: Float = 1, allowsAudio: () -> Bool) {
        guard allowsAudio() else { return }
        receive(frame, inputGain)
    }
}
