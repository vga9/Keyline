#if DEBUG
import CoreAudio
import Foundation

@MainActor
enum AudioLifecycleSelfTest {
    private static func feedInt16(_ samples: [Int16], rate: Int, into pipe: AudioPipe) {
        let frame = RemotePCMFrame(sampleRate: rate, channels: .mono, samples: .int16(samples))!
        pipe.feed(frame, inputGain: 10)
    }

    static func run() -> Bool {
        var checks = 0, failures = 0
        func check(_ value: @autoclosure () -> Bool, _ label: String) {
            checks += 1
            if !value() { failures += 1; FileHandle.standardError.write(Data("[AUDIO-LIFECYCLE] FAIL \(label)\n".utf8)) }
        }
        let io = FixtureOutputIO()
        let scheduler = FixtureScheduler()
        let pipe = AudioPipe(output: io, endpoint: { _ in 42 }, remoteEnabled: true, gain: { 0.8 }, persistRemoteEnabled: { _ in },
                             drainTimeout: 0.5, schedule: scheduler.schedule)
        check(io.starts == 0 && !pipe.hasOutputIO, "enabled standby must not allocate/start an IOProc")
        check(pipe.isOutputDeviceAvailable, "available device must not require an active IOProc")
        pipe.setRemoteActive(true)
        check(io.isRunning && io.starts == 1, "actual capture starts output once")
        let firstRender = io.render
        feedInt16([Int16](repeating: 1000, count: 320), rate: 16_000, into: pipe)
        pipe.setRemoteActive(true)
        check(io.starts == 1 && pipe.remoteRenderedFrameCount == 0, "repeated active notification neither reopens nor discards queued PCM")
        pipe.setRemoteActive(false)
        check(!pipe.isSessionOutputActive && io.isRunning && pipe.hasOutputIO && scheduler.scheduled.contains { $0.delay == 0.5 && !$0.work.isCancelled },
              "demand end stops feeds but keeps IO to drain queued tail within its deadline")
        // Drain the 960 queued output frames (60 callbacks of 16 frames). The old
        // immediate clear lost all 960; bounded drain renders every one.
        var drained: [Float] = []
        for _ in 0..<60 { drained += io.frames() }
        check(drained.contains { $0 != 0 } && pipe.remoteRenderedFrameCount == 960,
              "stopped tail of 960 queued frames renders completely instead of being discarded")
        let completion = scheduler.scheduled.last { $0.delay == 0 && !$0.work.isCancelled }!.work
        scheduler.runIgnoringCancellation(completion)
        check(!io.isRunning && !pipe.hasOutputIO && io.stops == 1, "drained stop stops AND destroys its IOProc once")
        check(FixtureOutputIO.frames(firstRender).allSatisfy { $0 == 0 }, "late render after stop cannot replay pending PCM")
        let timeout = scheduler.scheduled.first { $0.delay == 0.5 }!.work
        scheduler.runIgnoringCancellation(timeout)
        check(!io.isRunning && io.stops == 1 && pipe.remoteRenderedFrameCount == 960, "stale cancelled drain timeout cannot stop twice or replay tail")
        pipe.setRemoteActive(true)
        check(io.isRunning && io.starts == 2, "next capture recreates output")
        check(io.frames().allSatisfy { $0 == 0 }, "new session cannot inherit previous PCM")
        pipe.setRemoteActive(false)
        let starts = io.starts
        check(pipe.isOutputDeviceAvailable && io.starts == starts && !pipe.hasOutputIO, "read-only endpoint discovery must not start audio")
        pipe.stop()
        let pcmIO = FixtureOutputIO()
        let pcmPipe = AudioPipe(output: pcmIO, endpoint: { _ in 42 }, remoteEnabled: true, gain: { 0.8 }, persistRemoteEnabled: { _ in })
        pcmPipe.setRemoteActive(true)
        feedInt16([0, 2048, Int16.max], rate: 16_000, into: pcmPipe)
        feedInt16([Int16.min, -2048], rate: 48_000, into: pcmPipe)
        let expectedMono: [Float] = [0, 0, 0, 1.0 / 6, 1.0 / 3, 0.5, 2.0 / 3, 5.0 / 6, 1, -1, -0.5]
        let expectedStereo = (expectedMono + Array(repeating: 0, count: 5)).flatMap { [$0, $0] }
        let actualStereo = pcmIO.frames()
        check(actualStereo.count == expectedStereo.count && zip(actualStereo, expectedStereo).allSatisfy { abs($0 - $1) < 0.000_001 },
              "remote PCM retains gain, pre-resample clipping, 16-to-48 kHz interpolation, stereo duplication and zero-fill")
        check(pcmPipe.remoteRenderedFrameCount == expectedMono.count, "render counter excludes zero-fill")
        pcmPipe.stop()

        func renderSplitPCM(_ packets: [[Int16]], rate: Int, callbacks: Int = 4) -> (samples: [Float], count: Int) {
            let io = FixtureOutputIO()
            let pipe = AudioPipe(output: io, endpoint: { _ in 42 }, remoteEnabled: true, gain: { 0.8 }, persistRemoteEnabled: { _ in })
            pipe.setRemoteActive(true)
            for packet in packets { feedInt16(packet, rate: rate, into: pipe) }
            let samples = (0..<callbacks).flatMap { _ in io.frames() }
            let count = pipe.remoteRenderedFrameCount
            pipe.stop()
            return (samples, count)
        }
        let waveform: [Int16] = [1024, 0, -2048, 2048, 512, -1024, 0, 1024]
        for (rate, expectedCount) in [(16_000, 24), (44_100, 8), (96_000, 4)] {
            let whole = renderSplitPCM([waveform], rate: rate)
            let split = renderSplitPCM(waveform.map { [$0] }, rate: rate)
            check(whole.count == expectedCount && split.count == expectedCount && whole.samples == split.samples,
                  "\(rate) Hz keeps duration and waveform independent of packet boundaries")
        }

        let tenMilliseconds = (0..<441).map { waveform[$0 % waveform.count] }
        let unevenPackets = stride(from: 0, to: 441, by: 17).map { Array(tenMilliseconds[$0..<min($0 + 17, 441)]) }
        let whole44k = renderSplitPCM([tenMilliseconds], rate: 44_100, callbacks: 32)
        let split44k = renderSplitPCM(unevenPackets, rate: 44_100, callbacks: 32)
        check(whole44k.count == 480 && split44k.count == 480 && whole44k.samples == split44k.samples,
              "44.1 kHz produces exactly 480 samples per 10 ms without packet rounding drift")

        let formatIO = FixtureOutputIO()
        let formatPipe = AudioPipe(output: formatIO, endpoint: { _ in 42 }, remoteEnabled: true, gain: { 1 }, persistRemoteEnabled: { _ in })
        func feedFloat(_ samples: [Float], rate: Int = 48_000, channels: RemotePCMFrame.Channels = .mono) {
            let frame = RemotePCMFrame(sampleRate: rate, channels: channels, samples: .float32(samples))!
            formatPipe.feed(frame)
        }
        formatPipe.setRemoteActive(true)
        feedFloat([0.75, -0.25, .nan, 0.5, -1, 1], channels: .stereo)
        check(formatIO.frames().prefix(8).elementsEqual([0.25, 0.25, 0.25, 0.25, 0, 0, 0, 0]),
              "stereo Float32 is safely averaged to dual mono without legacy source boost")
        check(RemotePCMFrame(sampleRate: 48_000, channels: .stereo, samples: .int16([0])) == nil &&
              RemotePCMFrame(sampleRate: 0, channels: .mono, samples: .int16([0])) == nil,
              "incomplete stereo frames and invalid rates cannot reach the stream")
        check(RemotePCMFrame(sampleRate: 8_000, channels: .mono,
                             samples: .int16([Int16](repeating: 0, count: 16_001))) == nil,
              "PCM packets over two seconds must be split by the source")
        feedFloat([1, -1, 0.5, 0.5], rate: 96_000)
        check(formatIO.frames().prefix(6).elementsEqual([0, 0, 0.5, 0.5, 0, 0]),
              "96 kHz downsampling averages over each output interval")
        feedFloat([1], rate: 96_000)
        formatPipe.setRemoteActive(false)
        formatPipe.setRemoteActive(true)
        feedFloat([0.25, 0.25], rate: 96_000)
        check(formatIO.frames().prefix(4).elementsEqual([0.25, 0.25, 0, 0]),
              "a new capture cannot inherit an unfinished resampling interval")
        // A full queue plus new audio evicts exactly the oldest frames before HAL reads it.
        feedFloat([Float](repeating: 0.125, count: 16) + [Float](repeating: 0.25, count: 95_984))
        feedFloat([Float](repeating: 0.5, count: 16))
        check(formatIO.frames().allSatisfy { $0 == 0.25 }, "backpressure evicts the oldest frames")
        for _ in 0..<5_998 { _ = formatIO.frames() }
        check(formatIO.frames().allSatisfy { $0 == 0.5 } && formatIO.frames().allSatisfy { $0 == 0 },
              "queue wrap preserves the newest audio and underflow zero-fills")
        formatPipe.stop()

        // Exercise one 20 ms frame on either side of an in-stream codec change.
        let syncIO = FixtureOutputIO()
        let syncPipe = AudioPipe(output: syncIO, endpoint: { _ in 42 }, remoteEnabled: true, gain: { 0.8 }, persistRemoteEnabled: { _ in })
        syncPipe.setRemoteActive(true)
        let decodedOutput = RemotePCMOutput { syncPipe.feed($0, inputGain: $1) }
        let transport = ATVVProtocol()
        transport.beginAudioStream(codec: .adpcm16k)
        if let frame = transport.decodeAudio(Data(repeating: 0, count: 160)) {
            frame.forwardPCM(to: decodedOutput, allowsAudio: { true })
            for _ in 0..<60 { _ = syncIO.frames() }
            check(syncPipe.remoteRenderedFrameCount == 960, "20 ms at 16 kHz renders 960 frames at 48 kHz")
        } else { check(false, "16 kHz frame decodes") }
        transport.applyAudioSync(codec: .adpcm8k, sequence: 5, predictor: 0, stepIndex: 0)
        if let frame = transport.decodeAudio(Data(repeating: 0, count: 80)) {
            frame.forwardPCM(to: decodedOutput, allowsAudio: { true })
            for _ in 0..<60 { _ = syncIO.frames() }
            check(syncPipe.remoteRenderedFrameCount == 1_920, "20 ms at 8 kHz after sync also renders 960 frames")
        } else { check(false, "8 kHz frame decodes after codec change") }
        syncPipe.stop()

        // Repeat transport START without STOP or a new HAL ownership edge.
        let restartIO = FixtureOutputIO()
        let restartPipe = AudioPipe(output: restartIO, endpoint: { _ in 42 }, remoteEnabled: true, gain: { 0.8 }, persistRemoteEnabled: { _ in })
        restartPipe.setRemoteActive(true)
        let restartOutput = RemotePCMOutput(onStreamStart: restartPipe.beginRemotePCMStream) { restartPipe.feed($0, inputGain: $1) }
        let restartTransport = ATVVProtocol()
        func startTransport() {
            restartTransport.beginAudioStream(codec: .adpcm16k)
            restartOutput.beginStream(allowsAudio: { true })
        }
        func sendTransport(_ byte: UInt8, count: Int) {
            restartTransport.decodeAudio(Data(repeating: byte, count: count))?.forwardPCM(to: restartOutput, allowsAudio: { true })
        }
        startTransport()
        sendTransport(0x77, count: 3) // 18 output frames; one callback leaves old PCM queued.
        check(restartIO.frames().last.map { $0 > 0 } == true, "the first transport stream leaves nonzero interpolation history")
        startTransport()
        sendTransport(0, count: 1) // Reset ADPCM predictor and history: first output must be zero.
        check(restartIO.frames().allSatisfy { $0 == 0 } && restartPipe.remoteRenderedFrameCount == 22,
              "same-rate START without STOP clears old PCM and never blends its history into the new stream")
        check(restartIO.starts == 1 && restartIO.isRunning, "repeated transport START does not reopen HAL")
        restartPipe.stop()

        let otherIO = FixtureOutputIO()
        let other = AudioPipe(output: otherIO, endpoint: { _ in 42 }, remoteEnabled: false, gain: { 0.8 }, persistRemoteEnabled: { _ in })
        other.setRemoteInputEnabled(true)
        check(otherIO.starts == 0, "enabling capability must not start audio")
        other.stop()
        let failureIO = FixtureOutputIO()
        var available = true
        let failurePipe = AudioPipe(output: failureIO, endpoint: { _ in available ? 42 : nil }, remoteEnabled: true, gain: { 0.8 }, persistRemoteEnabled: { _ in })
        var failuresReported = 0
        failurePipe.onOutputFailure = { _ in failuresReported += 1 }
        available = false
        check(!failurePipe.setRemoteActive(true) && failureIO.starts == 0 && !failurePipe.isSessionOutputActive, "missing device cannot become active")
        available = true; failureIO.failStart = true
        check(!failurePipe.setRemoteActive(true) && !failurePipe.isSessionOutputActive, "failed IO start is not reported as capture")
        failureIO.failStart = false
        check(failurePipe.setRemoteActive(true), "explicit next press can retry start")
        failureIO.failStop = true
        check(!failurePipe.setRemoteActive(false) && failurePipe.hasOutputIO && !failurePipe.isSessionOutputActive, "failed release preserves IO ownership but blocks forwarding")
        let failedStarts = failureIO.starts
        failureIO.failStop = false
        failurePipe.retryOutputCleanup()
        check(!failurePipe.hasOutputIO && failureIO.starts == failedStarts && failuresReported == 3 && failurePipe.outputFailure == nil, "cleanup retry releases without restarting capture")
        failurePipe.setRemoteActive(true)
        failurePipe.setRemoteInputEnabled(false)
        check(!failurePipe.hasOutputIO && !failurePipe.isSessionOutputActive, "revoking audio capability releases active IO")
        failurePipe.stop()

        // Exercise real capture and output states; no live HAL or transport.
        do {
            let statusIO = FixtureOutputIO()
            let statusPipe = AudioPipe(output: statusIO, endpoint: { _ in 42 }, remoteEnabled: true,
                                       gain: { 1 }, persistRemoteEnabled: { _ in }, diagnosticsEnabled: false)
            let session = RemoteMicrophoneController()
            session.open = { _ in .sent }
            session.schedule = { _, work in DispatchWorkItem(block: work) }
            session.outputChanged = { _ = statusPipe.setRemoteActive($0) }
            func presentation() -> RemoteAudioPresentation { .init(capture: session, output: statusPipe) }
            session.setEnabled(true)
            session.setDemand(.unknown, source: .chromecast)
            check(presentation().title == "无法确认音频需求" && presentation().issue == nil && !presentation().isTransferring,
                  "unknown demand is neither a guess nor transmission")
            session.setDemand(.active(1), source: .chromecast)
            session.audioStarted(.chromecast, reason: 0)
            check(statusIO.isRunning && presentation().title == "正在连接音频" && presentation().issue == nil && !presentation().isTransferring,
                  "client demand and running output alone, without a frame, do not claim transmission")
            feedInt16(Array(repeating: 0, count: 32), rate: 48_000, into: statusPipe)
            session.audioFrame(.chromecast)
            let silentOutput = statusIO.frames()
            check(silentOutput.allSatisfy { $0 == 0 } && statusPipe.remoteRenderedFrameCount > 0 &&
                  presentation().title == "按需传输中" && presentation().issue == nil && presentation().isTransferring,
                  "genuine silent PCM with a running output is transmission")
            statusIO.isRunning = false
            check(session.isReceiving && statusPipe.isSessionOutputActive &&
                  presentation().title == "收到音频，但输出未运行" && presentation().issue == presentation().title && !presentation().isTransferring,
                  "an interrupted output must not show transmission while remote frames still arrive")
            statusIO.isRunning = true
            // Consume the remaining queued frames so empty-queue stop release is exercised directly.
            _ = statusIO.frames()
            statusIO.failStop = true
            _ = statusPipe.setRemoteActive(false)
            check(session.isReceiving && statusIO.isRunning && !statusPipe.isSessionOutputActive &&
                  statusPipe.outputFailure != nil && presentation().title == statusPipe.outputFailure && presentation().issue == statusPipe.outputFailure && !presentation().isTransferring,
                  "an existing output failure wins even if the IO has not been released")
            statusIO.failStop = false
            session.setDemand(.idle, source: .chromecast)
            check(!statusPipe.hasOutputIO && presentation().title == "等待使用" && presentation().issue == nil && !presentation().isTransferring,
                  "ended demand releases output and no longer shows transmission")
            statusIO.failStart = true
            session.audioStopped(.chromecast, reason: 0)
            session.setDemand(.active(1), source: .chromecast)
            session.audioStarted(.chromecast, reason: 0)
            session.audioFrame(.chromecast)
            check(session.isReceiving && statusPipe.outputFailure != nil && !statusIO.isRunning &&
                  presentation().title == statusPipe.outputFailure && presentation().issue == statusPipe.outputFailure && !presentation().isTransferring,
                  "a received frame must not hide an output-start failure")
            statusPipe.setRemoteInputEnabled(false)
            check(statusPipe.outputFailure != nil && presentation().issue == nil,
                  "disabled audio does not publish a leftover output problem to the workspace")
            session.stop(); statusPipe.stop()
        }

        let edgeIO = FixtureOutputIO()
        let edgeScheduler = FixtureScheduler()
        let edgePipe = AudioPipe(output: edgeIO, endpoint: { _ in 42 }, remoteEnabled: true, gain: { 0.8 }, persistRemoteEnabled: { _ in },
                                 drainTimeout: 0.5, schedule: edgeScheduler.schedule)
        let capture = RemoteMicrophoneController()
        var edges = [Bool](), opens = 0, closes = 0
        var deliveredPCM: [[Int16]] = [], deliveredRates: [Int] = [], deliveredGains: [Float] = []
        let pcm = RemotePCMOutput { frame, gain in
            if case .int16(let samples) = frame.samples { deliveredPCM.append(samples) }
            deliveredRates.append(frame.sampleRate)
            deliveredGains.append(gain)
            edgePipe.feed(frame, inputGain: gain)
        }
        func sendPCM(_ samples: [Int16], rate: Int) {
            let frame = VoiceAudioFrame(sequence: 0, sampleRate: rate, samples: samples)
            frame.forwardPCM(to: pcm, allowsAudio: { capture.allowsAudio(.chromecast) })
        }
        capture.voiceButtons.onEdge = { _, down in edges.append(down) }
        capture.open = { _ in opens += 1; return .sent }
        capture.close = { _ in closes += 1 }
        capture.outputChanged = { _ = edgePipe.setRemoteActive($0) }
        capture.setEnabled(true)
        capture.setDemand(.idle, source: .chromecast)
        capture.audioStarted(.chromecast, reason: 3)
        check(!edgePipe.hasOutputIO && edges == [true], "physical key without client demand never opens audio IO")
        capture.audioStopped(.chromecast, reason: 2)
        check(edges == [true, false] && opens == 0, "physical release remains independent of audio demand")
        capture.setDemand(.active(1), source: .chromecast)
        check(!edgePipe.hasOutputIO && opens == 1, "client request waits for hardware acknowledgement")
        capture.audioStarted(.chromecast, reason: 0)
        check(edgePipe.hasOutputIO && edges.count == 2, "host ACK starts IO without keyboard edges")
        capture.audioFrame(.chromecast)
        sendPCM([100, 200], rate: 16_000)
        sendPCM([-300, 400], rate: 8_000)
        check(deliveredPCM == [[100, 200], [-300, 400]] && deliveredRates == [16_000, 8_000] && deliveredGains == [1, 1],
              "the PCM receiver synchronously gets ordered samples at each frame's rate with unit source calibration")
        capture.setDemand(.active(2), source: .chromecast)
        capture.setDemand(.active(1), source: .chromecast)
        check(edgePipe.hasOutputIO && opens == 1, "remaining reader keeps IO")
        capture.voiceButtons.press(.chromecast)
        capture.setDemand(.idle, source: .chromecast)
        check(!edgePipe.isSessionOutputActive && edgeIO.isRunning && closes == 0 && edges.last == true,
              "last reader stops forwarding and drains tail before the held physical UP releases CoreAudio")
        sendPCM([500, 600], rate: 8_000)
        check(deliveredPCM.count == 2, "last reader exit blocks further PCM at the output seam")
        let edgeRenderedBefore = edgePipe.remoteRenderedFrameCount
        var tailHasSignal = false
        for _ in 0..<16 {
            if edgeScheduler.scheduled.contains(where: { $0.delay == 0 && !$0.work.isCancelled }) { break }
            let rendered = edgeIO.frames()
            tailHasSignal = tailHasSignal || rendered.contains { $0 != 0 }
        }
        let edgeCompletion = edgeScheduler.scheduled.last { $0.delay == 0 && !$0.work.isCancelled }!.work
        edgeScheduler.runIgnoringCancellation(edgeCompletion)
        check(tailHasSignal && edgePipe.remoteRenderedFrameCount > edgeRenderedBefore && !edgePipe.hasOutputIO && closes == 0,
              "queued tail renders before release and physical UP still closes capture")
        capture.audioStopped(.chromecast, reason: 2)
        check(!edgePipe.hasOutputIO && edges.last == false, "physical UP remains functional after audio stop")
        capture.setDemand(.active(1), source: .chromecast)
        capture.audioStarted(.chromecast, reason: 0)
        capture.setEnabled(false)
        check(!edgePipe.hasOutputIO && closes == 1, "consent revocation closes hardware and destroys IO")
        capture.stop(); edgePipe.stop()

        var calls = [String](), createFails = false, directionFails = false, startFails = false, stopFails = false, destroyFails = false
        let proc: AudioDeviceIOProcID = { _, _, _, _, _, _, _ in noErr }
        let hal = HALAudioOutputIO(operations: .init(create: { _, _ in
            calls.append("create"); return createFails ? (-1, nil) : (noErr, proc)
        }, outputOnly: { _, _ in calls.append("outputOnly"); return directionFails ? -1 : noErr }, start: { _, _ in calls.append("start"); return startFails ? -1 : noErr },
        stop: { _, _ in calls.append("stop"); return stopFails ? -1 : noErr },
        destroy: { _, _ in calls.append("destroy"); return destroyFails ? -1 : noErr }))
        hal.report = { _ in }
        check(hal.start(deviceID: 42, render: { _ in }) && calls == ["create", "outputOnly", "start"], "HAL adapter creates before starting")
        check(hal.stop() && calls.suffix(2) == ["stop", "destroy"] && hal.deviceID == nil, "HAL adapter stops before destroy")
        createFails = true; calls.removeAll()
        check(!hal.start(deviceID: 42, render: { _ in }) && calls == ["create"] && hal.deviceID == nil, "HAL create failure owns no proc")
        createFails = false; directionFails = true; calls.removeAll()
        check(!hal.start(deviceID: 42, render: { _ in }) && calls == ["create", "outputOnly", "destroy"] && hal.deviceID == nil, "failed direction restriction prevents starting duplex IO")
        directionFails = false
        createFails = false; startFails = true; calls.removeAll()
        check(!hal.start(deviceID: 42, render: { _ in }) && calls == ["create", "outputOnly", "start", "destroy"] && hal.deviceID == nil, "HAL start failure destroys created proc")
        startFails = false; _ = hal.start(deviceID: 42, render: { _ in }); stopFails = true; calls.removeAll()
        check(!hal.stop() && hal.isRunning && hal.deviceID != nil && calls == ["stop"], "HAL failed stop cannot claim release or destroy a running proc")
        stopFails = false; destroyFails = true; calls.removeAll()
        check(!hal.stop() && !hal.isRunning && hal.deviceID != nil && calls == ["stop", "destroy"], "HAL destroy failure retains stopped proc ownership")
        destroyFails = false; calls.removeAll()
        check(hal.stop() && hal.deviceID == nil && calls == ["destroy"], "HAL destroy retry does not repeat stop or start")

        // The environment/injected request is not permission to collect while the UI switch is off.
        var meterConsent = false
        let gatedIO = FixtureOutputIO()
        let gated = AudioPipe(output: gatedIO, endpoint: { _ in 42 }, remoteEnabled: true,
                              gain: { 1 }, persistRemoteEnabled: { _ in }, diagnosticsEnabled: true,
                              diagnosticsConsent: { meterConsent })
        check(!gated.hasDiagnosticsTimerForTest && gated.takeSupplyTestWindow() == nil, "requested audio diagnostics remain unallocated while consent is off")
        gated.setRemoteActive(true)
        meterConsent = true
        NotificationCenter.default.post(name: KeylineDiagnostics.changed, object: nil)
        check(gated.hasDiagnosticsTimerForTest && gated.takeSupplyTestWindow() != nil, "live opt-in can start the requested audio meter")
        meterConsent = false
        NotificationCenter.default.post(name: KeylineDiagnostics.changed, object: nil)
        check(!gated.hasDiagnosticsTimerForTest && gated.takeSupplyTestWindow() == nil, "turning diagnostics off retires the live audio meter")
        let gatedPCM = RemotePCMFrame(sampleRate: 48_000, channels: .mono, samples: .float32([0.3, 0.3, 0.3, 0.3]))!
        gated.feed(gatedPCM)
        check(gatedIO.frames().contains { $0 > 0 }, "disabling diagnostics does not stop actual PCM delivery")
        meterConsent = true
        NotificationCenter.default.post(name: KeylineDiagnostics.changed, object: nil)
        let freshMeter = gated.takeSupplyTestWindow()
        check(freshMeter?.inputFrames == 0 && freshMeter?.renderCallbacks == 0,
              "re-enabling audio diagnostics starts an empty window, not an old collection")
        gated.stop()
        NotificationCenter.default.post(name: KeylineDiagnostics.changed, object: nil)
        check(!gated.hasDiagnosticsTimerForTest && gated.takeSupplyTestWindow() == nil, "stopped audio pipe cannot resume diagnostic collection")

        let meterIO = FixtureOutputIO()
        let meterScheduler = FixtureScheduler()
        let metered = AudioPipe(output: meterIO, endpoint: { _ in 42 }, remoteEnabled: true,
                               gain: { 1 }, persistRemoteEnabled: { _ in }, diagnosticsEnabled: true, diagnosticsConsent: { true },
                               drainTimeout: 0.5, schedule: meterScheduler.schedule)
        metered.setRemoteActive(true)
        let meterRender = meterIO.render
        _ = meterIO.frames()
        var window = metered.takeSupplyTestWindow()
        check(window?.leadingZeroFillFrames == 16 && window?.missingOutputFrames == 0, "meter distinguishes pre-PCM startup from a gap")
        let quietPCM = RemotePCMFrame(sampleRate: 48_000, channels: .mono, samples: .float32([0, 0, 0, 0]))!
        metered.feed(quietPCM)
        check(meterIO.frames().allSatisfy { $0 == 0 }, "meter must not alter actual silent PCM or zero fill")
        window = metered.takeSupplyTestWindow()
        check(window?.inputFrames == 4 && window?.missingOutputFrames == 12 && window?.longestOutputGapFrames == 12,
              "real silent PCM starts the stream; only the unsupplied suffix counts")
        _ = meterIO.frames()
        window = metered.takeSupplyTestWindow()
        check(window?.missingOutputFrames == 16 && window?.longestOutputGapFrames == 28, "missing run survives a window boundary")
        let loudPCM = RemotePCMFrame(sampleRate: 48_000, channels: .stereo, samples: .float32([0.8, 0.8, 0.1, 0.1]))!
        metered.feed(loudPCM, inputGain: 2)
        check(Array(meterIO.frames().prefix(4)) == [1, 1, 0.2, 0.2], "meter leaves gain, clipping and stereo output unchanged")
        window = metered.takeSupplyTestWindow()
        check(window?.inputFrames == 2 && window?.clippedInputFrames == 1 && window?.peak == 1
              && window?.longestOutputGapFrames == 14, "count clipping per mono input frame and break a gap on recovery")
        metered.beginRemotePCMStream()
        _ = meterIO.frames()
        window = metered.takeSupplyTestWindow()
        check(window?.leadingZeroFillFrames == 16 && window?.missingOutputFrames == 0 && window?.longestOutputGapFrames == 0,
              "source restart resets diagnostic continuity without reallocating IO")
        metered.setRemoteActive(false)
        _ = FixtureOutputIO.frames(meterRender)
        window = metered.takeSupplyTestWindow()
        check(window?.renderCallbacks == 0 && !metered.hasOutputIO && meterIO.starts == 1, "idle late render does not report a false shortage")
        metered.setRemoteActive(true)
        let fullQueue = RemotePCMFrame(sampleRate: 48_000, channels: .mono,
                                       samples: .float32(Array(repeating: 0.25, count: 96_000)))!
        metered.feed(fullQueue)
        metered.feed(quietPCM)
        metered.setRemoteActive(false)
        window = metered.takeSupplyTestWindow()
        check(window?.droppedOutputFrames == 4 && window?.missingOutputFrames == 0 && window?.inputFrames == 96_004,
              "overrun is distinct from zero fill and final counters survive a stop")
        metered.stop()

        // Full session: first frame and stop tail all render before release.
        do {
            let io = FixtureOutputIO()
            let scheduler = FixtureScheduler()
            let pipe = AudioPipe(output: io, endpoint: { _ in 42 }, remoteEnabled: true, gain: { 1 }, persistRemoteEnabled: { _ in },
                                 drainTimeout: 0.5, schedule: scheduler.schedule)
            pipe.setRemoteActive(true)
            let firstValues = [Float](repeating: 0.1, count: 16)
            pipe.feed(RemotePCMFrame(sampleRate: 48_000, channels: .mono, samples: .float32(firstValues))!)
            let first = io.frames()
            let tailValues = [Float](repeating: 0.2, count: 8)
            pipe.feed(RemotePCMFrame(sampleRate: 48_000, channels: .mono, samples: .float32(tailValues))!)
            pipe.setRemoteActive(false)
            let tail = io.frames()
            let completion = scheduler.scheduled.last { $0.delay == 0 && !$0.work.isCancelled }!.work
            scheduler.runIgnoringCancellation(completion)
            check(first == firstValues.flatMap { [$0, $0] }
                  && Array(tail.prefix(16)) == tailValues.flatMap { [$0, $0] }
                  && tail[16...].allSatisfy { $0 == 0 }
                  && pipe.remoteRenderedFrameCount == 24
                  && !io.isRunning && !pipe.hasOutputIO && io.stops == 1,
                  "full session renders its first frame and complete stop tail (24/24) before release")
            pipe.stop()
        }

        // Non-running output cannot drain: stop releases immediately without a timer.
        do {
            let io = FixtureOutputIO()
            let scheduler = FixtureScheduler()
            let pipe = AudioPipe(output: io, endpoint: { _ in 42 }, remoteEnabled: true, gain: { 1 }, persistRemoteEnabled: { _ in },
                                 drainTimeout: 0.5, schedule: scheduler.schedule)
            pipe.setRemoteActive(true)
            pipe.feed(RemotePCMFrame(sampleRate: 48_000, channels: .mono,
                                     samples: .float32([Float](repeating: 0.1, count: 32)))!)
            io.isRunning = false
            pipe.setRemoteActive(false)
            check(!pipe.isSessionOutputActive && !io.isRunning && !pipe.hasOutputIO && io.stops == 1
                  && scheduler.scheduled.isEmpty && pipe.remoteRenderedFrameCount == 0,
                  "queued stop with non-running output releases immediately without drain or timer")
            pipe.stop()
        }

        // Stop/end-of-demand drains the already-decoded tail within a bounded
        // deadline, then releases IO; timeout/new-demand/exit/disable/failure
        // paths never replay old audio or stop a newer session.
        do {
            let io = FixtureOutputIO()
            let scheduler = FixtureScheduler()
            let pipe = AudioPipe(output: io, endpoint: { _ in 42 }, remoteEnabled: true, gain: { 1 }, persistRemoteEnabled: { _ in },
                                 drainTimeout: 0.5, schedule: scheduler.schedule)
            pipe.setRemoteActive(true)
            pipe.feed(RemotePCMFrame(sampleRate: 48_000, channels: .mono,
                                     samples: .float32([Float](repeating: 0.1, count: 64)))!)
            pipe.setRemoteActive(false)
            pipe.feed(RemotePCMFrame(sampleRate: 48_000, channels: .mono,
                                     samples: .float32([Float](repeating: 0.1, count: 64)))!)
            check(!pipe.isSessionOutputActive && io.isRunning && pipe.hasOutputIO,
                  "bounded drain keeps IO only after capture stops and blocks new PCM")
            let lateRender = io.render
            let timeout = scheduler.scheduled.first { $0.delay == 0.5 }!.work
            scheduler.runIgnoringCancellation(timeout)
            check(!io.isRunning && !pipe.hasOutputIO && io.stops == 1 && pipe.remoteRenderedFrameCount == 0
                  && pipe.lastDrainDroppedFramesForTest == 64,
                  "drain timeout bounds stop, drops 64 unrendered tail frames and records the drop count")
            check(FixtureOutputIO.frames(lateRender).allSatisfy { $0 == 0 }, "late render after timeout cannot replay dropped tail")
            scheduler.runIgnoringCancellation(timeout)
            check(io.stops == 1 && !pipe.hasOutputIO, "repeated drain timeout is idempotent")
            pipe.stop()
        }
        do {
            let io = FixtureOutputIO()
            let scheduler = FixtureScheduler()
            let pipe = AudioPipe(output: io, endpoint: { _ in 42 }, remoteEnabled: true, gain: { 1 }, persistRemoteEnabled: { _ in },
                                 drainTimeout: 0.5, schedule: scheduler.schedule)
            pipe.setRemoteActive(true)
            pipe.feed(RemotePCMFrame(sampleRate: 48_000, channels: .mono,
                                     samples: .float32([Float](repeating: 0.5, count: 32)))!)
            pipe.setRemoteActive(false)
            let oldTimeout = scheduler.scheduled.first { $0.delay == 0.5 && !$0.work.isCancelled }!.work
            _ = io.frames()
            check(pipe.remoteRenderedFrameCount == 16 && !scheduler.scheduled.contains { $0.delay == 0 && !$0.work.isCancelled },
                  "drain renders tail progressively and waits while frames remain")
            check(pipe.setRemoteActive(true) && io.isRunning && io.starts == 1 && pipe.isSessionOutputActive,
                  "new demand during drain reuses the existing IOProc")
            check(oldTimeout.isCancelled, "new demand cancels the old drain timeout")
            let newValues = (0..<32).map { Float($0 + 1) / 100 }
            pipe.feed(RemotePCMFrame(sampleRate: 48_000, channels: .mono, samples: .float32(newValues))!)
            let rendered = io.frames()
            check(rendered == newValues.prefix(16).flatMap { [$0, $0] } && pipe.remoteRenderedFrameCount == 16,
                  "new session discards old tail and starts with its own frames without replay")
            scheduler.runIgnoringCancellation(oldTimeout)
            check(io.isRunning && io.starts == 1 && pipe.isSessionOutputActive, "stale old drain timeout cannot stop a resumed session")
            pipe.setRemoteActive(false)
            _ = io.frames()
            let oldCompletion = scheduler.scheduled.last { $0.delay == 0 && !$0.work.isCancelled }!.work
            check(pipe.setRemoteActive(true) && io.isRunning && io.starts == 1 && pipe.isSessionOutputActive,
                  "new demand before completion reuses the IOProc")
            check(oldCompletion.isCancelled, "new demand cancels queued drain completion")
            scheduler.runIgnoringCancellation(oldCompletion)
            check(io.isRunning && io.starts == 1 && pipe.isSessionOutputActive, "stale drain completion cannot stop a newer active session")
            pipe.stop()
        }
        do {
            // Stale drain1 timeout closure truly executes while drain2 is active:
            // monotonic generation must reject it and keep drain2's new tail.
            let io = FixtureOutputIO()
            let scheduler = FixtureScheduler()
            let pipe = AudioPipe(output: io, endpoint: { _ in 42 }, remoteEnabled: true, gain: { 1 }, persistRemoteEnabled: { _ in },
                                 drainTimeout: 0.5, schedule: scheduler.schedule)
            pipe.setRemoteActive(true)
            pipe.feed(RemotePCMFrame(sampleRate: 48_000, channels: .mono,
                                     samples: .float32([Float](repeating: 0.5, count: 32)))!)
            pipe.setRemoteActive(false)
            let drain1Timeout = scheduler.scheduled.first { $0.delay == 0.5 && !$0.work.isCancelled }!.work
            _ = io.frames()
            pipe.setRemoteActive(true)
            let newValues = (0..<32).map { Float($0 + 1) / 100 }
            pipe.feed(RemotePCMFrame(sampleRate: 48_000, channels: .mono, samples: .float32(newValues))!)
            pipe.setRemoteActive(false)
            scheduler.runIgnoringCancellation(drain1Timeout)
            check(io.isRunning && pipe.hasOutputIO && !pipe.isSessionOutputActive,
                  "stale drain1 timeout cannot complete a newer drain2")
            let first = io.frames(), second = io.frames()
            check(first == newValues.prefix(16).flatMap { [$0, $0] }
                  && second == newValues[16...].flatMap { [$0, $0] }
                  && pipe.remoteRenderedFrameCount == 32,
                  "new drain2 keeps and renders its whole 32/32 tail after stale drain1 timeout")
            let drain2Completion = scheduler.scheduled.last { $0.delay == 0 && !$0.work.isCancelled }!.work
            scheduler.runIgnoringCancellation(drain2Completion)
            check(!io.isRunning && !pipe.hasOutputIO && io.stops == 1 && pipe.remoteRenderedFrameCount == 32,
                  "drain2 completes normally after monotonic generation rejects stale drain1 timeout")
            pipe.stop()
        }
        do {
            // Stale drain1 completion closure truly executes while drain2 is active.
            let io = FixtureOutputIO()
            let scheduler = FixtureScheduler()
            let pipe = AudioPipe(output: io, endpoint: { _ in 42 }, remoteEnabled: true, gain: { 1 }, persistRemoteEnabled: { _ in },
                                 drainTimeout: 0.5, schedule: scheduler.schedule)
            pipe.setRemoteActive(true)
            pipe.feed(RemotePCMFrame(sampleRate: 48_000, channels: .mono,
                                     samples: .float32([Float](repeating: 0.5, count: 32)))!)
            pipe.setRemoteActive(false)
            _ = io.frames(); _ = io.frames()
            let drain1Completion = scheduler.scheduled.last { $0.delay == 0 && !$0.work.isCancelled }!.work
            pipe.setRemoteActive(true)
            pipe.feed(RemotePCMFrame(sampleRate: 48_000, channels: .mono,
                                     samples: .float32([Float](repeating: 0.25, count: 32)))!)
            pipe.setRemoteActive(false)
            scheduler.runIgnoringCancellation(drain1Completion)
            check(io.isRunning && pipe.hasOutputIO && !pipe.isSessionOutputActive,
                  "stale drain1 completion cannot complete a newer drain2")
            _ = io.frames(); _ = io.frames()
            check(pipe.remoteRenderedFrameCount == 32, "new drain2 renders all 32 frames after stale drain1 completion")
            let drain2Completion = scheduler.scheduled.last { $0.delay == 0 && !$0.work.isCancelled }!.work
            scheduler.runIgnoringCancellation(drain2Completion)
            check(!io.isRunning && !pipe.hasOutputIO && io.stops == 1 && pipe.remoteRenderedFrameCount == 32,
                  "drain2 completes normally after monotonic generation rejects stale drain1 completion")
            pipe.stop()
        }
        do {
            let io = FixtureOutputIO()
            let scheduler = FixtureScheduler()
            let pipe = AudioPipe(output: io, endpoint: { _ in 42 }, remoteEnabled: true, gain: { 1 }, persistRemoteEnabled: { _ in },
                                 drainTimeout: 0.5, schedule: scheduler.schedule)
            pipe.setRemoteActive(true)
            pipe.feed(RemotePCMFrame(sampleRate: 48_000, channels: .mono,
                                     samples: .float32([Float](repeating: 0.2, count: 32)))!)
            pipe.setRemoteActive(false)
            check(pipe.setRemoteActive(false) && io.stops == 0 && io.isRunning, "repeated stop reports are idempotent during drain")
            pipe.retryOutputCleanup()
            check(io.stops == 0 && io.isRunning && pipe.hasOutputIO, "cleanup retry cannot preempt bounded drain")
            let lateRender = io.render
            pipe.stop()
            check(!io.isRunning && !pipe.hasOutputIO && io.stops == 1 && !pipe.isSessionOutputActive,
                  "application exit releases during drain immediately")
            check(FixtureOutputIO.frames(lateRender).allSatisfy { $0 == 0 }, "late render after exit release zero-fills")
            let exitTimeout = scheduler.scheduled.first { $0.delay == 0.5 }!.work
            scheduler.runIgnoringCancellation(exitTimeout)
            check(io.stops == 1, "stale drain deadline after application exit is ignored")
        }
        do {
            let io = FixtureOutputIO()
            let scheduler = FixtureScheduler()
            let pipe = AudioPipe(output: io, endpoint: { _ in 42 }, remoteEnabled: true, gain: { 1 }, persistRemoteEnabled: { _ in },
                                 drainTimeout: 0.5, schedule: scheduler.schedule)
            pipe.setRemoteActive(true)
            pipe.feed(RemotePCMFrame(sampleRate: 48_000, channels: .mono,
                                     samples: .float32([Float](repeating: 0.3, count: 32)))!)
            pipe.setRemoteActive(false)
            check(io.isRunning && !pipe.isSessionOutputActive, "tail drain active before consent revocation")
            pipe.setRemoteInputEnabled(false)
            check(!io.isRunning && !pipe.hasOutputIO && io.stops == 1 && pipe.remoteRenderedFrameCount == 0,
                  "revoking audio consent during drain releases immediately without waiting")
            let revokeTimeout = scheduler.scheduled.first { $0.delay == 0.5 }!.work
            scheduler.runIgnoringCancellation(revokeTimeout)
            check(io.stops == 1, "stale drain deadline after consent revocation is ignored")
            pipe.stop()
        }
        do {
            let io = FixtureOutputIO()
            let scheduler = FixtureScheduler()
            let pipe = AudioPipe(output: io, endpoint: { _ in 42 }, remoteEnabled: true, gain: { 1 }, persistRemoteEnabled: { _ in },
                                 drainTimeout: 0.5, schedule: scheduler.schedule)
            var failures = 0
            var routes: [Bool] = []
            pipe.onOutputFailure = { _ in failures += 1 }
            pipe.onRouteChanged = { routes.append($0) }
            pipe.setRemoteActive(true)
            pipe.feed(RemotePCMFrame(sampleRate: 48_000, channels: .mono,
                                     samples: .float32([Float](repeating: 0.4, count: 32)))!)
            pipe.setRemoteActive(false)
            _ = io.frames(); _ = io.frames()
            let completion = scheduler.scheduled.last { $0.delay == 0 && !$0.work.isCancelled }!.work
            io.failStop = true
            scheduler.runIgnoringCancellation(completion)
            check(io.stops == 1 && pipe.hasOutputIO && pipe.outputFailure != nil && failures == 1 && routes.last == false,
                  "drain release failure is reported without claiming forwarding")
            io.failStop = false
            pipe.retryOutputCleanup()
            check(!pipe.hasOutputIO && pipe.outputFailure == nil && io.stops == 2 && !pipe.isSessionOutputActive,
                  "cleanup retry releases failed drain stop without restarting capture")
            pipe.stop()
        }

        // Default source calibration is unity; default remote gain 0.8 must
        // map full-scale Int16 linearly without clipping.
        do {
            var gain: Float = 0.8
            let io = FixtureOutputIO()
            let pipe = AudioPipe(output: io, endpoint: { _ in 42 }, remoteEnabled: true, gain: { gain },
                                 persistRemoteEnabled: { _ in }, diagnosticsEnabled: true, diagnosticsConsent: { true })
            check(RemoteAudioCalibration.sourceGain == 1, "source calibration is unity rather than a hidden 10x boost")
            pipe.setRemoteActive(true)
            let output = RemotePCMOutput { frame, inputGain in pipe.feed(frame, inputGain: inputGain) }
            VoiceAudioFrame(sequence: 0, sampleRate: 48_000, samples: [30_000, -30_000, 32_767, -32_768])
                .forwardPCM(to: output, allowsAudio: { true })
            let rendered = io.frames()
            let window = pipe.takeSupplyTestWindow()
            let expectedDefault: [Float] = [30_000 * 0.8 / 32_768, -30_000 * 0.8 / 32_768,
                                            32_767 * 0.8 / 32_768, -32_768 * 0.8 / 32_768]
            let defaultFramesMatch = (0..<4).allSatisfy { index -> Bool in
                abs(rendered[index * 2] - expectedDefault[index]) < 0.000_001
                    && rendered[index * 2 + 1] == rendered[index * 2]
            }
            let defaultExact = abs(rendered[0] - 0.732_421_9) < 0.000_001
                && abs(rendered[2] + 0.732_421_9) < 0.000_001
                && abs(rendered[4] - 0.799_975_6) < 0.000_001
                && abs(rendered[6] + 0.8) < 0.000_001
            let defaultSilentTail = rendered[8...].allSatisfy { $0 == 0 }
            check(defaultFramesMatch && defaultExact && defaultSilentTail
                  && window?.clippedInputFrames == 0 && window?.inputFrames == 4,
                  "default 0.8 gain maps +-30000 and +32767/-32768 to exact +-0.7324219 and +0.7999756/-0.8 without clipping")
            gain = 1
            VoiceAudioFrame(sequence: 1, sampleRate: 48_000, samples: [32_767, -32_768])
                .forwardPCM(to: output, allowsAudio: { true })
            let maximum = io.frames()
            let maximumWindow = pipe.takeSupplyTestWindow()
            let expectedMaxPos: Float = 32_767.0 / 32_768.0
            check(abs(maximum[0] - expectedMaxPos) < 0.000_001 && maximum[1] == maximum[0]
                  && abs(maximum[0] - 0.999_969_5) < 0.000_001
                  && maximum[2] == -1 && maximum[3] == -1
                  && maximum[4...].allSatisfy { $0 == 0 }
                  && maximumWindow?.clippedInputFrames == 0 && maximumWindow?.inputFrames == 2,
                  "maximum 1.0 gain maps +32767/-32768 to exact +0.9999695/-1.0 without clipping")
            gain = 0.8
            let legacyPCM = RemotePCMFrame(sampleRate: 48_000, channels: .mono, samples: .int16([32_767, -32_768]))!
            pipe.feed(legacyPCM, inputGain: 10)
            let legacy = io.frames()
            let legacyWindow = pipe.takeSupplyTestWindow()
            check(legacy[0] == 1 && legacy[1] == 1 && legacy[2] == -1 && legacy[3] == -1
                  && legacy[4...].allSatisfy { $0 == 0 }
                  && legacyWindow?.clippedInputFrames == 2 && legacyWindow?.inputFrames == 2,
                  "explicit legacy feed(inputGain:) keeps hard limiting and reports both clipped frames")
            pipe.stop()
        }

        FileHandle.standardOutput.write(Data("[AUDIO-LIFECYCLE] \(checks - failures)/\(checks); production AudioPipe with in-memory IO; no actual audio or permissions\n".utf8))
        return failures == 0
    }
}

final class FixtureScheduler {
    private(set) var scheduled: [(delay: TimeInterval, work: DispatchWorkItem, run: () -> Void)] = []
    func schedule(_ delay: TimeInterval, _ work: @escaping () -> Void) -> DispatchWorkItem {
        let item = DispatchWorkItem(block: work)
        scheduled.append((delay: delay, work: item, run: work))
        return item
    }
    /// Invokes the original closure even after cancel(), simulating a stale
    /// callback that a scheduler failed to suppress.
    func runIgnoringCancellation(_ item: DispatchWorkItem) {
        guard let entry = scheduled.last(where: { $0.work === item }) else { return }
        entry.run()
    }
}

final class FixtureOutputIO: AudioOutputIO {
    var deviceID: AudioDeviceID?
    var isRunning = false
    var starts = 0
    var stops = 0
    var failStart = false
    var failStop = false
    var render: ((UnsafeMutablePointer<AudioBufferList>) -> Void)?
    func start(deviceID: AudioDeviceID, render: @escaping (UnsafeMutablePointer<AudioBufferList>) -> Void) -> Bool {
        starts += 1; if failStart { return false }; self.deviceID = deviceID; isRunning = true; self.render = render; return true
    }
    func stop() -> Bool { stops += 1; if failStop { return false }; isRunning = false; deviceID = nil; render = nil; return true }
    func frames() -> [Float] { Self.frames(render) }
    static func frames(_ render: ((UnsafeMutablePointer<AudioBufferList>) -> Void)?) -> [Float] {
        let data = UnsafeMutablePointer<Float>.allocate(capacity: 32)
        data.initialize(repeating: -999, count: 32)
        defer { data.deinitialize(count: 32); data.deallocate() }
        var buffer = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 128, mData: data))
        withUnsafeMutablePointer(to: &buffer) { render?($0) }
        return Array(UnsafeBufferPointer(start: data, count: 32))
    }
}
#endif
