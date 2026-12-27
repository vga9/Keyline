#if DEBUG
import Foundation

@MainActor
enum RemoteMicrophoneSelfTest {
    static func run() -> Bool {
        guard ProviderLifecycleSelfTest.run() else { return false }
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if !value { failures += 1; FileHandle.standardError.write(Data("[MIC-TEST] FAIL \(label)\n".utf8)) }
        }
        let controller = RemoteMicrophoneController()
        var now: TimeInterval = 0
        controller.now = { now }
        var edges = [Bool](), opens = 0, closes = 0, reports = 0, output = false
        var scheduled: [(Double, DispatchWorkItem)] = []
        controller.schedule = { delay, work in let item = DispatchWorkItem(block: work); scheduled.append((delay, item)); return item }
        controller.voiceButtons.onEdge = { _, down in edges.append(down) }
        controller.open = { _ in opens += 1; return .sent }
        controller.close = { _ in closes += 1 }
        controller.outputChanged = { output = $0 }
        controller.report = { _ in reports += 1 }
        controller.setEnabled(true)
        check(opens == 0 && !output, "consent alone never opens audio")
        controller.setDemand(.idle, source: .chromecast)
        check(opens == 0 && !output, "presence or source selection is not demand")
        controller.audioStarted(.chromecast, reason: 3)
        check(edges == [true] && !output && closes == 0, "physical DOWN maps only; no-demand control transport retains UP")
        controller.audioStopped(.chromecast, reason: 2)
        check(edges == [true, false] && opens == 0, "physical UP maps once without opening capture")
        controller.setDemand(.active(1), source: .chromecast)
        check(opens == 1 && !output && edges.count == 2, "external reader opens host stream without a physical key")
        controller.audioStarted(.chromecast, reason: 0)
        check(output && !controller.isReceiving && edges.count == 2, "host ACK starts writer but is not sound or a key")
        controller.audioFrame(.chromecast)
        check(controller.isReceiving, "fresh frame is required for receiving status")
        controller.setDemand(.active(2), source: .chromecast)
        controller.setDemand(.active(1), source: .chromecast)
        check(output && opens == 1, "one remaining client keeps existing session")
        controller.setDemand(.idle, source: .chromecast)
        check(!output && !controller.isReceiving && closes == 1, "last reader stops writer immediately and requests hardware close")
        controller.setDemand(.active(1), source: .chromecast)
        check(opens == 1 && !output, "new demand waits for previous close ACK")
        controller.audioStarted(.chromecast, reason: 0)
        check(!output && edges.count == 2 && closes == 2, "late ACK cannot revive closed writer or synthesize key")
        controller.audioStopped(.chromecast, reason: 0xFE)
        controller.reconcile()
        check(opens == 1 && controller.closePendingCount == 1, "local cleanup is not a hardware stop ACK")
        controller.audioStopped(.chromecast, reason: 0)
        controller.reconcile()
        check(opens == 2, "fresh demand opens after confirmed close")
        controller.audioStarted(.chromecast, reason: 0); controller.audioFrame(.chromecast)
        controller.voiceButtons.press(.chromecast)
        check(output && edges.last == true, "physical DOWN does not toggle an existing requested audio session")
        controller.setEnabled(false)
        check(!output && closes == 3 && edges.last == true, "revoking consent closes a held stream without faking UP")
        controller.audioStopped(.chromecast, reason: 2)
        check(edges.last == false && opens == 2, "audio revocation does not lose physical UP")
        controller.setEnabled(true)
        controller.audioStarted(.chromecast, reason: 0); controller.audioFrame(.chromecast)
        controller.setDemand(.unknown, source: .chromecast)
        check(!output && controller.status == "无法确认音频需求", "unknown metadata never pretends idle or opens optimistically")
        controller.audioStopped(.chromecast, reason: 0)
        controller.setDemand(.active(1), source: .chromecast)
        controller.audioStarted(.chromecast, reason: 0); controller.audioFrame(.chromecast)
        let edgeCount = edges.count
        controller.suspend("sleep"); controller.suspend("lock")
        check(!output && edges.count == edgeCount, "suspension stops audio without extra shortcut taps")
        controller.audioStopped(.chromecast, reason: 0)
        let sleepOpens = opens
        controller.resume("sleep")
        check(opens == sleepOpens, "wake alone cannot override screen lock")
        controller.resume("lock")
        check(opens == sleepOpens + 1, "unlock can satisfy a still-real request")
        controller.audioStarted(.chromecast, reason: 0)
        let frameTimer = scheduled.last { $0.0 == 3 && !$0.1.isCancelled }!.1
        now += 3.1
        frameTimer.perform()
        controller.reconcile()
        check(!output && reports > 0, "ACK without PCM times out rather than showing recording")
        let failedOpens = opens
        controller.reconcile(); controller.reconcile()
        check(opens == failedOpens, "failure does not retry forever on each poll")
        controller.audioStopped(.chromecast, reason: 0)
        controller.setDemand(.idle, source: .chromecast)
        controller.setDemand(.active(1), source: nil)
        check(opens == failedOpens && controller.status == "等待音频遥控器连接", "missing explicit source never silently substitutes another remote")
        controller.stop()
        let closingController = RemoteMicrophoneController()
        var closeWork: [DispatchWorkItem] = []
        closingController.schedule = { _, work in let item = DispatchWorkItem(block: work); closeWork.append(item); return item }
        closingController.open = { _ in .sent }
        closingController.setEnabled(true)
        closingController.setDemand(.active(1), source: .chromecast)
        closingController.audioStarted(.chromecast, reason: 0)
        closingController.setDemand(.idle, source: .chromecast)
        closingController.audioStopped(.chromecast, reason: 0xFE)
        let closeDeadline = closeWork.last { !$0.isCancelled }!
        closeDeadline.perform()
        check(closingController.teardownUnconfirmed && closingController.closePendingCount == 1, "missing device ACK remains an explicit teardown failure")
        closingController.setEnabled(false)
        check(closingController.status == "音频停止未确认，请重新连接遥控器", "revoked consent cannot hide unconfirmed hardware stop")
        closingController.audioStopped(.chromecast, reason: 0)
        check(!closingController.teardownUnconfirmed && closingController.closePendingCount == 0, "late real close ACK resolves teardown failure")
        do {
            let fixture = RemoteMicrophoneController()
            var edges: [Bool] = [], output: [Bool] = []
            fixture.schedule = { _, work in DispatchWorkItem(block: work) }
            fixture.voiceButtons.onEdge = { _, down in edges.append(down) }
            fixture.outputChanged = { output.append($0) }
            fixture.open = { _ in .sent }
            fixture.setEnabled(true)
            fixture.setDemand(.active(1), source: .chromecast)
            fixture.audioStarted(.chromecast, reason: 0)
            fixture.setDemand(.idle, source: .chromecast)
            fixture.audioStarted(.chromecast, reason: 0)
            check(edges.isEmpty && fixture.closePendingCount == 1,
                  "late unqualified host START does not generate a physical down")
            fixture.audioStarted(.chromecast, reason: 3)
            check(edges == [true] && !fixture.allowsAudio(.chromecast) && output == [true, false],
                  "physical reason 3 maps during close without restarting output")
            fixture.audioStopped(.chromecast, reason: 0xFE)
            check(edges == [true] && fixture.closePendingCount == 1,
                  "local timeout does not fake physical UP or hardware ACK")
            fixture.audioStopped(.chromecast, reason: 2)
            fixture.audioStopped(.chromecast, reason: 2)
            check(edges == [true, false] && fixture.closePendingCount == 0 && output == [true, false],
                  "real UP balances the press exactly once; repeated STOP is harmless")
            fixture.audioStarted(.chromecast, reason: 3)
            fixture.audioStopped(.chromecast, reason: 2)
            check(edges == [true, false, true, false] && output == [true, false],
                  "new short press still maps with zero audio readers")
        }
        do {
            let fixture = RemoteMicrophoneController()
            var opened: [SupportedRemoteID] = [], closed: [SupportedRemoteID] = []
            var edges: [Bool] = [], output: [Bool] = []
            fixture.schedule = { _, work in DispatchWorkItem(block: work) }
            fixture.open = { opened.append($0); return .sent }
            fixture.close = { closed.append($0) }
            fixture.outputChanged = { output.append($0) }
            fixture.voiceButtons.onEdge = { _, down in edges.append(down) }
            fixture.setEnabled(true)
            fixture.setDemand(.unknown, source: .chromecast)
            fixture.searchRequested(.chromecast)
            check(opened.isEmpty, "START_SEARCH with unknown demand cannot request MIC_OPEN")
            fixture.setDemand(.idle, source: .chromecast)
            fixture.searchRequested(.chromecast)
            check(opened.isEmpty, "START_SEARCH with zero clients cannot request MIC_OPEN")
            fixture.setEnabled(false)
            fixture.setDemand(.active(1), source: .chromecast)
            fixture.searchRequested(.chromecast)
            check(opened.isEmpty, "START_SEARCH cannot bypass disabled microphone consent")
            fixture.setEnabled(true)
            fixture.searchRequested(.chromecast)
            fixture.searchRequested(.chromecast)
            check(opened == [.chromecast] && output.isEmpty,
                  "repeated START_SEARCH cannot duplicate authorized pending MIC_OPEN")
            fixture.audioStarted(.chromecast, reason: 0)
            fixture.searchRequested(.chromecast)
            check(opened == [.chromecast] && output == [true], "START_SEARCH cannot duplicate a live stream")
            fixture.audioStopped(.chromecast, reason: 0)
            fixture.searchRequested(.chromecast)
            fixture.searchRequested(.chromecast)
            check(opened == [.chromecast, .chromecast], "authorized demand can reopen once after STOP")
            fixture.audioStarted(.chromecast, reason: 0)
            fixture.setDemand(.idle, source: .chromecast)
            fixture.searchRequested(.chromecast)
            fixture.audioStopped(.chromecast, reason: 0)
            fixture.searchRequested(.chromecast)
            check(opened.count == 2 && closed == [.chromecast] && output == [true, false, true, false] && edges.isEmpty,
                  "after the last reader, START_SEARCH cannot reopen or synthesize button edges")
            fixture.audioStarted(.chromecast, reason: 3)
            fixture.audioStopped(.chromecast, reason: 2)
            check(edges == [true, false] && opened.count == 2,
                  "authorized button paths still produce balanced edges with no audio demand")
        }
        do {
            // Baseline and field-log sequence: the remote stops on physical UP;
            // only a subsequent poll with a real reader can reopen the stream.
            let fixture = RemoteMicrophoneController()
            var opens = 0
            var stream = [Bool]()
            fixture.schedule = { _, work in DispatchWorkItem(block: work) }
            fixture.open = { _ in opens += 1; return .sent }
            fixture.outputChanged = { stream.append($0) }
            fixture.setEnabled(true)
            fixture.setDemand(.active(1), source: .chromecast)
            fixture.audioStarted(.chromecast, reason: 3)
            fixture.audioFrame(.chromecast)
            fixture.audioStopped(.chromecast, reason: 2)
            check(!fixture.isReceiving && stream == [true, false] && opens == 1,
                  "physical release ends the current stream before another demand sample")
            fixture.setDemand(.active(1), source: .chromecast)
            check(opens == 2, "a client that still reads can make a distinct host request after physical release")
            fixture.setDemand(.idle, source: .chromecast)
            fixture.audioStopped(.chromecast, reason: 0)
            fixture.setDemand(.idle, source: .chromecast)
            check(opens == 2 && !fixture.isReceiving && fixture.status == "等待使用",
                  "the connected remote stays quiet without a reader")
        }
        do {
            let fixture = RemoteMicrophoneController()
            var work = [DispatchWorkItem](), edges = [Bool](), closes = 0
            fixture.schedule = { _, callback in let item = DispatchWorkItem(block: callback); work.append(item); return item }
            fixture.voiceButtons.onEdge = { _, down in edges.append(down) }
            fixture.open = { _ in .sent }
            fixture.close = { _ in closes += 1 }
            fixture.setEnabled(true)
            fixture.setDemand(.active(1), source: .chromecast)
            fixture.audioStarted(.chromecast, reason: 3)
            fixture.audioFrame(.chromecast)
            let timersBeforeStop = work.count
            fixture.setEnabled(false)
            check(!fixture.allowsAudio(.chromecast) && closes == 1 && edges == [true],
                  "explicit stop during a hold turns off PCM and requests MIC_CLOSE immediately")
            fixture.audioStarted(.chromecast, reason: 0)
            check(!fixture.allowsAudio(.chromecast) && closes == 2, "late START after Stop is closed, never delivered")
            work[timersBeforeStop...].forEach { $0.perform() }
            fixture.audioStopped(.chromecast, reason: 2)
            check(edges == [true, false] && fixture.closePendingCount == 0,
                  "missing UP is safety-balanced once; a genuine late UP still confirms device stop")
        }
        do {
            let fixture = RemoteMicrophoneController()
            var callbacks: [() -> Void] = [], edges: [Bool] = []
            fixture.schedule = { _, callback in
                callbacks.append(callback)
                return DispatchWorkItem(block: callback)
            }
            fixture.voiceButtons.onEdge = { _, down in edges.append(down) }
            fixture.open = { _ in .sent }
            fixture.setEnabled(true)
            fixture.setDemand(.active(1), source: .chromecast)
            fixture.audioStarted(.chromecast, reason: 3)
            let deadlineIndex = callbacks.count
            fixture.setEnabled(false)
            let oldDeadline = callbacks[deadlineIndex]
            fixture.audioStopped(.chromecast, reason: 0)
            fixture.setEnabled(true)
            fixture.audioStarted(.chromecast, reason: 3)
            // Invoke the closure even if its work item was cancelled: a stale
            // callback must not release the newer physical gesture.
            oldDeadline()
            check(fixture.voiceButtons.isHeld(.chromecast) && edges == [true],
                  "stale held-stop deadline cannot release a new physical START after re-enable")
            fixture.audioStopped(.chromecast, reason: 2)
            check(edges == [true, false], "new gesture still balances on genuine physical UP")
        }
        for scenario in ["disabled", "closing", "host"] {
            let fixture = RemoteMicrophoneController()
            var callbacks: [() -> Void] = [], edges: [Bool] = []
            fixture.schedule = { _, callback in
                callbacks.append(callback)
                return DispatchWorkItem(block: callback)
            }
            fixture.voiceButtons.onEdge = { _, down in edges.append(down) }
            fixture.open = { _ in .sent }
            fixture.setEnabled(true)
            fixture.setDemand(.active(1), source: .chromecast)
            fixture.audioStarted(.chromecast, reason: 3)
            let deadlineIndex = callbacks.count
            fixture.setEnabled(false)
            let deadline = callbacks[deadlineIndex]
            if scenario != "closing" { fixture.audioStopped(.chromecast, reason: 0) }
            if scenario != "disabled" { fixture.setEnabled(true) }
            fixture.audioStarted(.chromecast, reason: scenario == "host" ? 0 : 3)
            deadline()
            check(!fixture.voiceButtons.isHeld(.chromecast) && edges == [true, false],
                  "\(scenario) late START retains held-stop safety cleanup")
            fixture.audioStopped(.chromecast, reason: 2)
            check(edges == [true, false], "\(scenario) late UP remains idempotent")
        }
        do {
            let fixture = RemoteMicrophoneController()
            var callbacks: [() -> Void] = []
            fixture.schedule = { _, callback in
                callbacks.append(callback)
                return DispatchWorkItem(block: callback)
            }
            fixture.open = { _ in .sent }
            fixture.setEnabled(true)
            fixture.setDemand(.active(1), source: .chromecast)
            fixture.audioStarted(.chromecast, reason: 3)
            var index = callbacks.count
            fixture.setEnabled(false)
            let oldDeadline = callbacks[index]
            fixture.audioStopped(.chromecast, reason: 0)
            fixture.setEnabled(true)
            fixture.audioStarted(.chromecast, reason: 3)
            index = callbacks.count
            fixture.setEnabled(false)
            let newDeadline = callbacks[index]
            oldDeadline()
            check(fixture.voiceButtons.isHeld(.chromecast), "stale deadline cannot consume a newer stop deadline")
            newDeadline()
            check(!fixture.voiceButtons.isHeld(.chromecast), "newer stop deadline still releases its own hold")
        }
        var opened: [URL] = []
        check(KeylineSystemSettings.open(.sound, opener: { opened.append($0); return opened.count == 2 }), "sound settings tries actual panel fallback")
        check(!KeylineSystemSettings.open(.bluetooth, opener: { _ in false }), "panel rejection remains a visible failure")
        FileHandle.standardOutput.write(Data("[MIC-TEST] \(checks - failures)/\(checks); production demand controller, transport fixtures; no actual Bluetooth/audio/key injection\n".utf8))
        return failures == 0
    }
}
#endif
