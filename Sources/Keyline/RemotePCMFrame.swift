/// Decoded PCM from one source. Adapters interleave planar samples or decode device-specific
/// encodings before crossing this seam if necessary. Stereo samples are L/R interleaved.
/// Packetization is independent of conversion for valid packets (up to two seconds each).
struct RemotePCMFrame {
    enum Channels: Int { case mono = 1, stereo = 2 }
    enum Samples {
        case int16([Int16])
        case float32([Float])

        var count: Int {
            switch self {
            case .int16(let values): return values.count
            case .float32(let values): return values.count
            }
        }

        subscript(index: Int) -> Float {
            switch self {
            case .int16(let values): return Float(values[index]) / 32_768
            case .float32(let values): return values[index].isFinite ? values[index] : 0
            }
        }
    }

    let sampleRate: Int
    let channels: Channels
    let samples: Samples

    var frameCount: Int { samples.count / channels.rawValue }

    init?(sampleRate: Int, channels: Channels, samples: Samples) {
        // Bound work and allocations for a streaming packet; this is not a file ingest interface.
        let stride = channels.rawValue
        guard (8_000...192_000).contains(sampleRate), samples.count > 0,
              samples.count % stride == 0, samples.count / stride <= sampleRate * 2 else { return nil }
        self.sampleRate = sampleRate
        self.channels = channels
        self.samples = samples
    }
}
