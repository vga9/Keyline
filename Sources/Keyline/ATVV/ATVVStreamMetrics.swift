import Foundation

/// Aggregate measurements only; no PCM is retained after recording a frame.
struct ATVVStreamMetrics {
    struct Level {
        var samples = 0
        var energy: Int64 = 0
        var peak = 0
        var rms: Double { samples > 0 ? sqrt(Double(energy) / Double(samples)) : 0 }
        var decibels: Double { rms > 0 ? 20 * log10(rms / 32_768) : -120 }
        mutating func add(_ other: Self) {
            samples += other.samples
            energy += other.energy
            peak = max(peak, other.peak)
        }
    }

    let streamID: UInt8
    private let start: UInt64
    private var previous: UInt64?
    private(set) var firstDelay: UInt64?
    private(set) var longestGap: UInt64 = 0
    private(set) var frames = 0
    private(set) var clipped = 0
    private(set) var syncs: Int
    private(set) var aggregate = Level()
    private var window = Level()
    private var windowStart: UInt64?

    init(streamID: UInt8, initialSyncs: Int, start: UInt64) {
        self.streamID = streamID
        self.start = start
        syncs = initialSyncs
    }

    mutating func synced() { syncs += 1 }

    mutating func record(_ samples: [Int16], at now: UInt64) -> (peak: Int, level: Level?) {
        if let previous { longestGap = max(longestGap, now - previous) }
        else { firstDelay = now - start }
        previous = now
        frames += 1
        var frame = Level()
        frame.samples = samples.count
        for sample in samples {
            let magnitude = abs(Int(sample))
            frame.peak = max(frame.peak, magnitude)
            frame.energy += Int64(magnitude * magnitude)
            if magnitude >= 32_760 { clipped += 1 }
        }
        aggregate.add(frame)
        window.add(frame)
        guard windowStart.map({ now - $0 >= 100_000_000 }) ?? true else { return (frame.peak, nil) }
        let level = window
        window = Level()
        windowStart = now
        return (frame.peak, level)
    }
}
