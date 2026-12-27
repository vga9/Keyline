/// Stateful IMA/DVI decoder for the remote's high-nibble-first audio transport.
/// The predictor is a sample history, not an extra sample in the compressed payload.
struct ADPCMDecoder {
    private static let steps: [Int] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31,
        34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143,
        157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544,
        598, 658, 724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707,
        1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871,
        5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
        15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
    ]
    private var previous = 0
    private var stepIndex = 0

    mutating func reset(predictor: Int16 = 0, stepIndex: UInt8 = 0) {
        previous = Int(predictor)
        self.stepIndex = min(Int(stepIndex), 88)
    }

    mutating func decode<Bytes: Collection>(_ bytes: Bytes, leadingSample: Int16? = nil) -> [Int16]
        where Bytes.Element == UInt8 {
        let prefixCount = leadingSample == nil ? 0 : 1
        let count = bytes.count * 2 + prefixCount
        return Array(unsafeUninitializedCapacity: count) { result, initialized in
            var position = 0
            if let leadingSample {
                result[0] = leadingSample
                position = 1
            }
            for byte in bytes {
                result[position] = expand(Int(byte >> 4))
                result[position + 1] = expand(Int(byte & 0x0F))
                position += 2
            }
            initialized = position
        }
    }

    @inline(__always)
    private mutating func expand(_ code: Int) -> Int16 {
        let magnitude = code & 7
        let step = Self.steps[stepIndex]
        // Shift each term before summing: a single multiply then shift rounds differently.
        var difference = step >> 3
        if magnitude & 1 != 0 { difference += step >> 2 }
        if magnitude & 2 != 0 { difference += step >> 1 }
        if magnitude & 4 != 0 { difference += step }
        let sample = previous + (code & 8 == 0 ? difference : -difference)
        previous = min(max(sample, -32768), 32767)
        stepIndex = min(max(stepIndex + (magnitude < 4 ? -1 : 2 * (magnitude - 3)), 0), 88)
        return Int16(previous)
    }
}
