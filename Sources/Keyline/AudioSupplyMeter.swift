/// Opt-in counters for the loopback, updated under AudioPipe's existing state
/// lock. Output counts use the 48 kHz clock; input counts precede resampling.
/// Real PCM with a value of zero is not a shortage.
struct AudioSupplyMeter {
    struct Window {
        var remoteBuffers = 0
        var peak: Float = 0
        var inputFrames = 0
        var clippedInputFrames = 0
        var droppedOutputFrames = 0
        var leadingZeroFillFrames = 0
        var missingOutputFrames = 0
        var longestOutputGapFrames = 0
        var renderCallbacks = 0
    }

    private var window = Window()
    private var hasRenderedPCM = false
    private var consecutiveMissing = 0

    mutating func fed(inputFrames: Int, clipped: Int, dropped: Int, peak: Float) {
        window.remoteBuffers += 1
        window.inputFrames += inputFrames
        window.clippedInputFrames += clipped
        window.droppedOutputFrames += dropped
        window.peak = max(window.peak, peak)
    }

    mutating func rendered(requested: Int, supplied: Int) {
        window.renderCallbacks += 1
        if supplied > 0 {
            hasRenderedPCM = true
            consecutiveMissing = 0
        }
        let missing = requested - supplied
        if hasRenderedPCM {
            window.missingOutputFrames += missing
            consecutiveMissing += missing
            window.longestOutputGapFrames = max(window.longestOutputGapFrames, consecutiveMissing)
        } else {
            window.leadingZeroFillFrames += missing
        }
    }

    /// Start/stop and stream-generation changes break continuity, but events
    /// from the finished generation remain reportable at the next tick.
    mutating func resetStream() {
        hasRenderedPCM = false
        consecutiveMissing = 0
    }

    mutating func takeWindow() -> Window {
        defer { window = Window() }
        return window
    }
}
