import Foundation

enum ATVVVersion: String, CustomStringConvertible {
    case v04 = "0.4"
    case v10 = "1.0"

    var description: String { rawValue }
}

enum ATVVCodec: UInt8 {
    case adpcm8k = 1
    case adpcm16k = 2

    var sampleRate: Int { self == .adpcm16k ? 16_000 : 8_000 }
}

struct ATVVCapabilities: Equatable {
    let version: ATVVVersion
    let codecs: UInt8
    let interactionModel: UInt8
    let frameSize: Int
}

enum VoiceControlMessage: Equatable {
    case capabilities(ATVVCapabilities)
    case startSearch
    case audioStart(reason: UInt8, codec: ATVVCodec, streamID: UInt8)
    case audioStop(reason: UInt8)
    case audioSync(codec: ATVVCodec, sequence: UInt16, predictor: Int16, stepIndex: UInt8)
    case micOpenError(UInt16)
    case unknown(Data)
}

struct VoiceAudioFrame {
    let sequence: UInt16
    let sampleRate: Int
    let samples: [Int16]
}

/// Byte offsets are relative to the packet, including when Data is a slice.
private struct VoicePacket {
    let bytes: Data
    var count: Int { bytes.count }

    subscript(_ offset: Int) -> UInt8 { bytes[bytes.startIndex + offset] }

    func word(_ offset: Int) -> UInt16 {
        UInt16(self[offset]) << 8 | UInt16(self[offset + 1])
    }
}

/// Transport state belongs to one BLE bridge and its serial callback queue.
final class ATVVProtocol {
    private struct SyncPoint {
        let codec: ATVVCodec
        let sequence: UInt16
        let predictor: Int16
        let stepIndex: UInt8
    }

    private enum Phase {
        case idle
        case awaitingStart(SyncPoint?)
        case streaming(ATVVCodec)
    }

    private(set) var capabilities: ATVVCapabilities?
    private var preferredCodec: ATVVCodec?
    private var phase: Phase = .idle
    private var nextSequence: UInt16 = 0
    private var decoder = ADPCMDecoder()

    var codec: ATVVCodec? {
        if case let .streaming(active) = phase { return active }
        return preferredCodec
    }

    // Advertise v1.0 plus support for both physical interaction modes.
    let getCapabilitiesCommand = Data([0x0A, 0x01, 0x00, 0x00, 0x03, 0x03])

    static func parseCapabilities(_ data: Data) -> ATVVCapabilities? {
        let packet = VoicePacket(bytes: data)
        guard packet.count >= 3, packet[0] == 0x0B else { return nil }
        let version = packet.word(1)
        if version == 0x0004 {
            guard packet.count >= 9 else { return nil }
            return ATVVCapabilities(version: .v04, codecs: UInt8(truncatingIfNeeded: packet.word(3)),
                                    interactionModel: 0, frameSize: Int(packet.word(5)))
        }
        // Some devices omit the two trailing configuration bytes. Neither is needed for decoding.
        guard version >> 8 == 1, packet.count >= 7 else { return nil }
        return ATVVCapabilities(version: .v10, codecs: packet[3], interactionModel: packet[4],
                                frameSize: Int(packet.word(5)))
    }

    func acceptCapabilities(_ report: ATVVCapabilities) throws {
        let options: [ATVVCodec] = [.adpcm16k, .adpcm8k]
        guard let selected = options.first(where: { report.codecs & $0.rawValue != 0 }) else {
            throw VoiceTransportError.unsupportedCodecs
        }
        guard report.frameSize > 0, report.version != .v04 || report.frameSize >= 7 else {
            throw VoiceTransportError.invalidFrameSize
        }
        capabilities = report
        preferredCodec = selected
    }

    func micOpenCommand() throws -> Data {
        guard let version = capabilities?.version, let preferredCodec else {
            throw VoiceTransportError.capabilitiesRequired
        }
        return version == .v04 ? Data([0x0C, 0, preferredCodec.rawValue]) : Data([0x0C, 0])
    }

    func micCloseCommand(streamID: UInt8) throws -> Data {
        guard let version = capabilities?.version else { throw VoiceTransportError.capabilitiesRequired }
        return version == .v04 ? Data([0x0D]) : Data([0x0D, streamID])
    }

    func keepAliveCommand(streamID: UInt8) throws -> Data {
        guard let version = capabilities?.version else { throw VoiceTransportError.capabilitiesRequired }
        return version == .v04 ? try micOpenCommand() : Data([0x0E, streamID])
    }

    func parseControl(_ data: Data) -> VoiceControlMessage {
        let packet = VoicePacket(bytes: data)
        guard let command = data.first else { return .unknown(data) }
        switch command {
        case 0x00:
            if packet.count >= 2 { return .audioStop(reason: packet[1]) }
            if capabilities?.version == .v04 { return .audioStop(reason: 0) }
        case 0x04:
            if capabilities?.version == .v04, let preferredCodec {
                return .audioStart(reason: 0, codec: preferredCodec, streamID: 0)
            }
            if packet.count >= 4, let selected = ATVVCodec(rawValue: packet[2]) {
                return .audioStart(reason: packet[1], codec: selected, streamID: packet[3])
            }
        case 0x08:
            return .startSearch
        case 0x0A:
            if packet.count >= 7, let selected = ATVVCodec(rawValue: packet[1]), packet[6] <= 88 {
                return .audioSync(codec: selected, sequence: packet.word(2),
                                  predictor: Int16(bitPattern: packet.word(4)), stepIndex: packet[6])
            }
        case 0x0B:
            if let report = Self.parseCapabilities(data) { return .capabilities(report) }
        case 0x0C:
            if packet.count >= 3 { return .micOpenError(packet.word(1)) }
        default:
            break
        }
        return .unknown(data)
    }

    func prepareForAudioStream() {
        // A failed attempt to open the mic must not interrupt an active stream.
        if case .streaming = phase { return }
        phase = .awaitingStart(nil)
    }

    func beginAudioStream(codec: ATVVCodec) {
        let seed: SyncPoint?
        if case let .awaitingStart(pending) = phase, pending?.codec == codec {
            seed = pending
        } else {
            seed = nil
        }
        phase = .streaming(codec)
        nextSequence = seed?.sequence ?? 0
        decoder.reset(predictor: seed?.predictor ?? 0, stepIndex: seed?.stepIndex ?? 0)
    }

    func endAudioStream() {
        phase = .idle
        nextSequence = 0
        decoder.reset()
    }

    func applyAudioSync(codec: ATVVCodec, sequence: UInt16, predictor: Int16, stepIndex: UInt8) {
        guard stepIndex <= 88 else { return }
        switch phase {
        case .streaming:
            phase = .streaming(codec)
            decoder.reset(predictor: predictor, stepIndex: stepIndex)
            nextSequence = sequence
        case .idle, .awaitingStart:
            phase = .awaitingStart(SyncPoint(codec: codec, sequence: sequence, predictor: predictor, stepIndex: stepIndex))
        }
    }

    func decodeAudio(_ data: Data) -> VoiceAudioFrame? {
        guard case let .streaming(codec) = phase, !data.isEmpty else { return nil }
        if let capabilities, capabilities.version == .v04 {
            guard data.count == capabilities.frameSize, data.count >= 7 else { return nil }
            let packet = VoicePacket(bytes: data)
            guard packet[5] <= 88 else { return nil }
            let predictor = Int16(bitPattern: packet.word(3))
            decoder.reset(predictor: predictor, stepIndex: packet[5])
            return VoiceAudioFrame(sequence: packet.word(0), sampleRate: codec.sampleRate,
                                   samples: decoder.decode(data.dropFirst(6), leadingSample: predictor))
        }
        let sequence = nextSequence
        nextSequence &+= 1
        return VoiceAudioFrame(sequence: sequence, sampleRate: codec.sampleRate, samples: decoder.decode(data))
    }
}
