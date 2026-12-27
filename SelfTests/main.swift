import Foundation

func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
        exit(1)
    }
}

do {
    let protocolHandler = ATVVProtocol()
    try protocolHandler.acceptCapabilities(
        ATVVCapabilities(
            version: .v10,
            codecs: ATVVCodec.adpcm16k.rawValue,
            interactionModel: 0,
            frameSize: 120
        )
    )

    let packet = Data([0x12, 0x34, 0xAB, 0xCD, 0x56, 0x78])
    protocolHandler.beginAudioStream(codec: .adpcm16k)
    let first = protocolHandler.decodeAudio(packet)
    require(first != nil, "first stream did not decode")

    _ = protocolHandler.decodeAudio(Data(repeating: 0x77, count: 24))
    protocolHandler.endAudioStream()
    protocolHandler.beginAudioStream(codec: .adpcm16k)
    let second = protocolHandler.decodeAudio(packet)

    require(second != nil, "second stream did not decode")
    require(first?.samples == second?.samples, "ADPCM state was not reset")
    require(first?.sequence == 0, "first stream sequence did not start at zero")
    require(second?.sequence == 0, "second stream sequence did not restart")

    // A fresh MIC_OPEN can receive AUDIO_SYNC before AUDIO_START.
    protocolHandler.endAudioStream()
    protocolHandler.prepareForAudioStream()
    protocolHandler.applyAudioSync(
        codec: .adpcm16k,
        sequence: 42,
        predictor: 1_234,
        stepIndex: 20
    )
    protocolHandler.beginAudioStream(codec: .adpcm16k)
    let synced = protocolHandler.decodeAudio(Data([0x12, 0x34]))
    require(synced?.sequence == 42, "AUDIO_START erased AUDIO_SYNC sequence")
    require(
        synced?.samples.first != first?.samples.first,
        "AUDIO_START erased AUDIO_SYNC decoder state"
    )

    // A sync applied during one active stream must not become the initializer
    // for the next stream.
    protocolHandler.applyAudioSync(
        codec: .adpcm16k,
        sequence: 70,
        predictor: -2_000,
        stepIndex: 30
    )
    _ = protocolHandler.decodeAudio(Data([0x77, 0x77]))
    protocolHandler.endAudioStream()
    protocolHandler.beginAudioStream(codec: .adpcm16k)
    let afterActiveSync = protocolHandler.decodeAudio(packet)
    require(
        afterActiveSync?.samples == first?.samples,
        "active-stream AUDIO_SYNC leaked into the next stream"
    )
    require(
        afterActiveSync?.sequence == 0,
        "new unsynchronized stream sequence did not reset"
    )

    print("PASS: repeated AUDIO_START resets unsynchronized streams")
    print("PASS: AUDIO_START preserves a fresh AUDIO_SYNC")
    print("PASS: active-stream AUDIO_SYNC does not leak into next stream")
} catch {
    FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8))
    exit(1)
}

do {
    let session = ATVVProtocol()
    let legacy = Data([0x0B, 0, 4, 0, 3, 0, 7, 0, 0])
    let modern = Data([0x0B, 1, 0, 3, 0x20, 0, 120])
    for report in [legacy, modern] {
        for end in 0..<report.count {
            require(ATVVProtocol.parseCapabilities(report.prefix(end)) == nil, "truncated capabilities")
        }
    }
    guard let caps = ATVVProtocol.parseCapabilities(legacy) else { fatalError("Missing v0.4 fixtures") }
    try session.acceptCapabilities(caps)
    require((try? session.micOpenCommand()) == Data([0x0C, 0, 2]), "v0.4 selects 16 kHz when both available")
    require((try? session.micCloseCommand(streamID: 9)) == Data([0x0D]), "v0.4 has no close stream ID")
    require((try? session.keepAliveCommand(streamID: 9)) == Data([0x0C, 0, 2]), "v0.4 keepalive is MIC_OPEN")
    session.beginAudioStream(codec: .adpcm16k)
    require(session.decodeAudio(Data([0, 9, 0, 0xFF, 0xF6, 0])) == nil, "size mismatch cannot decode")
    let frame = session.decodeAudio(Data([0, 9, 0, 0xFF, 0xF6, 0, 0x18]))
    require(frame?.sequence == 9 && frame?.samples == [-10, -9, -9], "v0.4 big-endian signed predictor and wire sequence")
    require(frame?.sampleRate == 16_000, "v0.4 frame carries the active codec rate")
    guard let caps = ATVVProtocol.parseCapabilities(modern) else { fatalError("Missing v1.0 fixtures") }
    session.endAudioStream()
    try session.acceptCapabilities(caps)
    require(caps.interactionModel == 0x20 && caps.frameSize == 120, "v1.0 capability fields")
    require((try? session.micOpenCommand()) == Data([0x0C, 0]), "v1.0 open in realtime mode")
    require((try? session.keepAliveCommand(streamID: 9)) == Data([0x0E, 9]), "v1.0 keepalive carries stream ID")
    require(session.parseControl(Data([4, 3, 2, 5])) == .audioStart(reason: 3, codec: .adpcm16k, streamID: 5), "v1.0 physical START retains reason")
    let malformedStart = Data([4, 3, 0xFF, 5])
    require(session.parseControl(malformedStart) == .unknown(malformedStart), "invalid codec cannot start any stream")
    require(session.parseControl(Data([0, 2])) == .audioStop(reason: 2), "hardware STOP reason preserved")
    let sync = Data([0x0A, 2, 0xFF, 0xFF, 0xFF, 0xF6, 0])
    let prefixed = Data([255]) + sync
    require(session.parseControl(prefixed.dropFirst()) == .audioSync(codec: .adpcm16k, sequence: .max, predictor: -10, stepIndex: 0), "nonzero-index Data decodes big-endian SYNC")
    for end in 0..<sync.count {
        let bytes = sync.prefix(end)
        require(session.parseControl(bytes) == .unknown(bytes), "truncated SYNC rejected without decoder mutation")
    }
    session.applyAudioSync(codec: .adpcm16k, sequence: .max, predictor: -10, stepIndex: 0)
    session.beginAudioStream(codec: .adpcm16k)
    require(session.decodeAudio(Data()) == nil, "empty packet does not consume sequence")
    require(session.decodeAudio(Data([0]))?.sequence == .max && session.decodeAudio(Data([0]))?.sequence == 0, "v1.0 sequence wraps")
    do {
        try session.acceptCapabilities(ATVVCapabilities(version: .v10, codecs: 0, interactionModel: 0, frameSize: 120))
        require(false, "unsupported codecs must throw")
    } catch {
        require(session.capabilities == caps && session.codec == .adpcm16k, "invalid capabilities do not overwrite live negotiation")
    }
    print("PASS: ATVV capability, commands, framing, malformed packets, and sequence fixtures")
} catch {
    FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8))
    exit(1)
}

do {
    var decoder = ADPCMDecoder()
    require(decoder.decode([0x12, 0x34, 0xAB, 0xCD]) == [1, 4, 8, 15, 10, 3, -4, -16],
            "IMA fixed high-nibble-first vector with sign and step changes")
    decoder.reset(predictor: 0, stepIndex: 0)
    require(decoder.decode([] as [UInt8]).isEmpty, "no phantom sample on empty payload")
    require(decoder.decode([0x12, 0x34]) + decoder.decode([0xAB, 0xCD]) == [1, 4, 8, 15, 10, 3, -4, -16],
            "IMA prediction carries across packet boundaries")
    decoder.reset(predictor: .max, stepIndex: 255)
    require(decoder.decode([0x70]) == [32767, 32767], "positive saturation and oversized sync index")
    decoder.reset(predictor: .min, stepIndex: 88)
    require(decoder.decode([0xF8]) == [-32768, -32768], "negative saturation")
    decoder.reset(predictor: 123, stepIndex: 0)
    require(decoder.decode([0]) == [123, 123], "minimum step index stays in bounds")
    print("PASS: IMA ADPCM fixed vectors, limits, and cross-packet state")
}

do {
    let voice = ATVVProtocol()
    let payload = Data([0x12, 0x34, 0xAB, 0xCD])
    require(voice.decodeAudio(payload) == nil, "idle rejects audio notifications")
    require((try? voice.micOpenCommand()) == nil, "opening before capabilities fails")
    require(voice.getCapabilitiesCommand == Data([0x0A, 1, 0, 0, 3, 3]), "expected capabilities request fields")
    let extended = Data([0x0B, 1, 0, 1, 0, 0, 20, 0, 0, 0xA5])
    guard let caps = ATVVProtocol.parseCapabilities(extended) else { fatalError("extended capability packet rejected") }
    try voice.acceptCapabilities(caps)
    require(voice.codec == .adpcm8k, "8 kHz-only remote is usable")
    require(ATVVProtocol.parseCapabilities(Data([0x0B, 2, 0, 1, 0, 0, 20])) == nil, "no guessing a new major version")
    require(voice.parseControl(Data([0x08])) == .startSearch, "on-request trigger preserved")
    require(voice.parseControl(Data([0x0C, 0x0F, 0x80])) == .micOpenError(0x0F80), "open error is big-endian")
    require(voice.parseControl(Data([0x00])) == .unknown(Data([0x00])), "truncated stop cannot interrupt a v1.0 stream")
    let invalidSync = Data([0x0A, 1, 0, 5, 0x10, 0, 89])
    require(voice.parseControl(invalidSync) == .unknown(invalidSync), "invalid step index is not a sync point")
    voice.prepareForAudioStream()
    voice.applyAudioSync(codec: .adpcm8k, sequence: 30, predictor: 5_000, stepIndex: 0)
    require(voice.decodeAudio(payload) == nil, "sync alone is not audio start")
    voice.beginAudioStream(codec: .adpcm16k)
    require(voice.decodeAudio(payload)?.samples == [1, 4, 8, 15, 10, 3, -4, -16], "sync for another codec does not seed this stream")
    voice.prepareForAudioStream()
    require(voice.decodeAudio(Data([0]))?.sequence == 1, "redundant open cannot interrupt active audio")
    voice.applyAudioSync(codec: .adpcm8k, sequence: 100, predictor: -10, stepIndex: 0)
    require(voice.codec == .adpcm8k, "in-stream bandwidth adjustment updates the active codec")
    try voice.acceptCapabilities(ATVVCapabilities(version: .v10, codecs: 3, interactionModel: 0, frameSize: 160))
    require(voice.codec == .adpcm8k, "capability update does not replace a currently synchronized codec")
    require(voice.decodeAudio(Data([0x18]))?.samples == [-9, -9], "in-stream resync sets predictor")
    require(voice.decodeAudio(Data([0]))?.sequence == 101, "in-stream resync sets sequence")
    voice.endAudioStream()
    require(voice.codec == .adpcm16k && voice.decodeAudio(payload) == nil, "closing clears stream, not negotiation")
    print("PASS: malformed control isolation, codec transitions, and open/close boundaries")
} catch {
    FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8))
    exit(1)
}
