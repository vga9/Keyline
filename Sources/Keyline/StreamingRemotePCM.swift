/// One PCM stream for the voice loopback. Keep phase and filter history across
/// packet boundaries, but never interpolate across a channel or rate change.
struct StreamingRemotePCM {
    static let outputRate = 48_000

    private var sampleRate = 0
    private var channels: RemotePCMFrame.Channels?
    // Integer rate units keep the output clock exact (including at 44.1 kHz).
    private var phase = 0
    private var previous: Float?
    private var area: Float = 0

    mutating func convert(_ frame: RemotePCMFrame, gain: Float) -> (samples: [Float], clipped: Int) {
        if frame.sampleRate != sampleRate || frame.channels != channels {
            self = Self()
            sampleRate = frame.sampleRate
            channels = frame.channels
        }
        let outputRate = Self.outputRate
        let stride = frame.channels.rawValue
        let outputCount = (phase + frame.frameCount * outputRate) / sampleRate
        var output = [Float]()
        output.reserveCapacity(outputCount)
        var clipped = 0

        for index in Swift.stride(from: 0, to: frame.samples.count, by: stride) {
            let first = frame.samples[index]
            let mono = stride == 1 ? first : first * 0.5 + frame.samples[index + 1] * 0.5
            let amplified = mono * gain
            if amplified < -1 || amplified > 1 { clipped += 1 }
            let sample = max(-1, min(1, amplified))

            if sampleRate == outputRate {
                output.append(sample)
            } else if sampleRate < outputRate {
                // Causal linear interpolation: one input sample of history, no packet lookahead.
                let start = previous ?? sample
                var offset = sampleRate - phase
                while offset <= outputRate {
                    let fraction = Float(offset) / Float(outputRate)
                    output.append(start + (sample - start) * fraction)
                    offset += sampleRate
                }
                phase = (phase + outputRate) % sampleRate
                previous = sample
            } else {
                // Average the input over each output interval instead of discarding samples.
                let covered = min(outputRate, sampleRate - phase)
                area += sample * Float(covered)
                phase += covered
                if phase == sampleRate {
                    output.append(area / Float(sampleRate))
                    phase = outputRate - covered
                    area = sample * Float(phase)
                }
            }
        }
        return (output, clipped)
    }
}
