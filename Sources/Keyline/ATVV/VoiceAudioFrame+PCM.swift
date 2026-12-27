// The transport supplies mono Int16 PCM at its negotiated rate. G9 raw peaks
// are already near full scale, so keep the source at unity; the user-adjustable
// remote gain stage must stay linear instead of clipping behind a hidden boost.
enum RemoteAudioCalibration {
    static let sourceGain: Float = 1
}

extension VoiceAudioFrame {
    func forwardPCM(to output: RemotePCMOutput, allowsAudio: () -> Bool) {
        guard let frame = RemotePCMFrame(sampleRate: sampleRate, channels: .mono, samples: .int16(samples)) else { return }
        output.deliver(frame, inputGain: RemoteAudioCalibration.sourceGain, allowsAudio: allowsAudio)
    }
}
