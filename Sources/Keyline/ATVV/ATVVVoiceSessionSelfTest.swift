#if DEBUG
import Foundation

/// Drive the production controller with synthetic notifications and a manual
/// scheduler. Deliberately invoke stale callbacks even after cancellation.
enum ATVVVoiceSessionSelfTest {
    static func run() -> Bool {
        var deadlines: [(delay: TimeInterval, fire: () -> Void, work: DispatchWorkItem)] = []
        var commands: [Data] = []
        var events: [String] = []
        var rates: [Int] = []
        var allow = false
        var writable = true
        let session = ATVVVoiceSession(send: { command in
            guard writable else { return false }; commands.append(command); return true
        }, allowsKeepAlive: { allow }, emit: { event in
            switch event {
            case .search: events.append("search")
            case let .started(reason, rate, id): events.append("start:\(reason):\(rate):\(id)")
            case let .stopped(reason, rate): events.append("stop:\(reason):\(rate ?? 0)")
            case let .frame(frame, _): rates.append(frame.sampleRate)
            case .openError(let code): events.append("error:\(code)")
            }
        }, schedule: { delay, fire in
            let work = DispatchWorkItem(block: fire)
            deadlines.append((delay, fire, work))
            return work
        })
        let caps = ATVVCapabilities(version: .v10, codecs: 3, interactionModel: 3, frameSize: 160)
        func check(_ passed: @autoclosure () -> Bool, _ text: String) -> Bool {
            if passed() { return true }
            Swift.print("[ATVV-SESSION-TEST] FAIL: \(text)")
            return false
        }
        guard check(session.open(ready: false) == .retryAfter(0.15) && commands.isEmpty, "not ready must not open"),
              (try? session.acceptCapabilities(caps)) != nil else { return false }
        session.resetRemoteStream()
        guard check(commands == [Data([0x0D, 0])] && deadlines.isEmpty, "initial reset is not a capture close") else { return false }
        writable = false
        guard check(session.open(ready: true) == .retryAfter(0.15), "rejected command is not a sent open") else { return false }
        writable = true
        session.receiveControl(.startSearch, audioReady: true)
        guard check(events == ["search"] && commands.count == 1, "search intent must not open on its own"),
              check(session.open(ready: true) == .sent && commands.last == Data([0x0C, 0]), "host open") else { return false }
        session.receiveAudio(Data(repeating: 0, count: 160))
        guard check(rates.isEmpty, "PCM must await START") else { return false }
        session.receiveControl(.audioStart(reason: 3, codec: .adpcm16k, streamID: 7), audioReady: true)
        guard check(events.last == "start:3:16000:7" && deadlines.last?.delay == 4, "start event and heartbeat"),
              let firstHeartbeat = deadlines.last else { return false }
        session.receiveAudio(Data(repeating: 0, count: 160))
        guard check(rates == [16_000], "first decoded PCM reaches output immediately") else { return false }
        firstHeartbeat.fire()
        guard check(commands.last == Data([0x0C, 0]), "no keepalive without permission/demand"),
              let nextHeartbeat = deadlines.last else { return false }
        allow = true
        nextHeartbeat.fire()
        guard check(commands.last == Data([0x0E, 7]), "keepalive uses the active stream ID") else { return false }
        session.audioNotificationsLost()
        session.receiveControl(.audioSync(codec: .adpcm8k, sequence: 3, predictor: 0, stepIndex: 0), audioReady: false)
        session.receiveAudio(Data(repeating: 0, count: 160))
        guard check(rates == [16_000], "sync during subscription loss cannot reopen PCM") else { return false }
        session.receiveControl(.audioSync(codec: .adpcm8k, sequence: 4, predictor: 0, stepIndex: 0), audioReady: true)
        session.receiveAudio(Data(repeating: 0, count: 160))
        guard check(rates == [16_000, 8_000], "fresh sync restores PCM at its real rate"),
              let staleHeartbeat = deadlines.last else { return false }
        guard check(session.close(force: true) && commands.last == Data([0x0D, 7]), "host closes current stream"),
              let oldClose = deadlines.last else { return false }
        let closeCount = deadlines.count
        _ = session.close(force: true)
        guard check(oldClose.delay == 1 && deadlines.count == closeCount && staleHeartbeat.work.isCancelled, "duplicate close cannot move deadline") else { return false }
        session.receiveControl(.audioStop(reason: 0), audioReady: false)
        guard check(events.last == "stop:0:8000" && oldClose.work.isCancelled, "stop survives audio-only interruption and keeps ending rate") else { return false }
        session.receiveControl(.audioStart(reason: 3, codec: .adpcm16k, streamID: 8), audioReady: true)
        let previousCommand = commands.last
        oldClose.fire(); staleHeartbeat.fire()
        guard check(session.streaming && commands.last == previousCommand, "stale timers cannot close or keep alive a new stream"),
              check(session.close(force: true), "new close"), let newClose = deadlines.last else { return false }
        newClose.fire()
        guard check(!session.streaming && events.last == "stop:254:16000", "missing ACK times out locally, not as an ACK") else { return false }
        guard check(session.close(force: true) && commands.last == Data([0x0D, 8]),
                    "force retry after timeout still addresses the last remote stream") else { return false }
        session.receiveControl(.audioStop(reason: 2), audioReady: false)
        guard check(events.last == "stop:2:0", "late physical UP remains observable without restarting PCM"),
              check(session.unbind() == nil && session.codec == nil, "unbind clears negotiation") else { return false }
        let legacy = ATVVCapabilities(version: .v04, codecs: 1, interactionModel: 0, frameSize: 8)
        guard (try? session.acceptCapabilities(legacy)) != nil,
              check(session.open(ready: true) == .sent && commands.last == Data([0x0C, 0, 1]), "legacy opens with an explicit codec byte"),
              check(session.close(force: true) && commands.last == Data([0x0D]), "legacy close has no stream ID"),
              let outstandingClose = deadlines.last else { return false }
        let pending = deadlines.count
        session.receiveControl(session.controlMessage(Data([0x04])), audioReady: true)
        guard check(session.streaming && deadlines.count == pending, "late START during close must not arm keepalive"),
              check(session.unbind() == 8_000 && outstandingClose.work.isCancelled, "unbind cancels deadline and returns legacy rate") else { return false }
        let lastEvent = events.last
        outstandingClose.fire()
        guard check(events.last == lastEvent, "unbind owns notification ordering; a stale deadline cannot publish STOP") else { return false }

        var meter = ATVVStreamMetrics(streamID: 1, initialSyncs: 2, start: 100_000_000)
        _ = meter.record([0, Int16.min], at: 110_000_000)
        _ = meter.record([300], at: 130_000_000)
        meter.synced()
        guard check(meter.firstDelay == 10_000_000 && meter.longestGap == 20_000_000 && meter.frames == 2,
                    "separate first frame latency and sustained frame gap"),
              check(meter.aggregate.samples == 3 && meter.aggregate.peak == 32_768 && meter.clipped == 1 && meter.syncs == 3,
                    "aggregate metrics count full-scale negative PCM without overflow") else { return false }
        Swift.print("[ATVV-SESSION-TEST] open, stop, resync, demand keepalive and stale deadlines pass; no Bluetooth")
        return true
    }
}
#endif
