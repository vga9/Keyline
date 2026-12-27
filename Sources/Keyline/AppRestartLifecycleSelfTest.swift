#if DEBUG
import Foundation

/// Actual restart coordinator + actual audio controller, fake transport/handoff.
@MainActor
enum AppRestartLifecycleSelfTest {
    static func run() -> Bool {
        var checks = 0, failures = 0
        func check(_ value: @autoclosure () -> Bool, _ message: String) {
            checks += 1
            if !value() { failures += 1; FileHandle.standardError.write(Data("[RESTART-LIFECYCLE] FAIL \(message)\n".utf8)) }
        }
        for consent in [false, true] {
            let microphone = RemoteMicrophoneController()
            var opens = 0, closes = 0, output = false, canceled = 0, terminated = 0, reported = 0
            microphone.schedule = { _, callback in DispatchWorkItem(block: callback) }
            microphone.open = { _ in opens += 1; return .sent }
            microphone.close = { _ in closes += 1 }
            microphone.outputChanged = { output = $0 }
            microphone.setEnabled(consent)
            microphone.setDemand(.active(1), source: .chromecast)
            if consent { microphone.audioStarted(.chromecast, reason: 0) }
            var callbacks = [AppRestartCoordinator.Completion]()
            var demand: AudioClientDemand = .idle
            var observations = [String]()
            let restart = AppRestartCoordinator(microphone: microphone, cancelMappings: { canceled += 1 },
                refreshDemand: {
                    observations.append(microphone.status)
                    microphone.setDemand(demand, source: .chromecast)
                    observations.append(microphone.status)
                }, prepare: { callbacks.append($0) }, ready: { terminated += 1 }, failed: { _ in reported += 1 })
            restart.restart()
            check(restart.isRestarting && callbacks.count == 1 && canceled == 1, "one handoff cancels mappings once")
            check(microphone.enabled == consent, "restart does not revoke or grant audio consent")
            check(!output && microphone.demand == .unknown && microphone.source == nil, "restart stops writer and invalidates prior demand")
            check(!consent || closes == 1, "active stream receives close request")
            let before = opens
            restart.restart()
            check(callbacks.count == 1 && canceled == 1, "repeated click cannot start parallel handoff")
            callbacks[0](.failure(RestartError.helperFailed))
            check(!restart.isRestarting && reported == 1 && terminated == 0, "failed preparation keeps app alive and unlocks retry")
            check(opens == before && !output && microphone.demand == .idle, "failed preparation does not reopen stale active demand")
            check(microphone.enabled == consent, "failure leaves original consent unchanged")
            if consent { check(observations.allSatisfy { $0 == "音频已暂停" }, "resample occurs entirely under restart suspension") }
            callbacks[0](.success(()))
            check(terminated == 0, "late ready from failed attempt ignored")
            if consent { microphone.audioStopped(.chromecast, reason: 0) }
            demand = .active(1)
            restart.restart()
            callbacks[0](.success(()))
            check(terminated == 0 && restart.isRestarting, "old callback cannot terminate newer attempt")
            callbacks[1](.failure(RestartError.helperFailed))
            check(opens == before + (consent ? 1 : 0), "only fresh demand plus consent may reopen after failure")
            if consent { microphone.audioStarted(.chromecast, reason: 0) }
            restart.restart()
            if consent { microphone.audioStopped(.chromecast, reason: 0) }
            let afterPause = opens
            callbacks[2](.success(()))
            callbacks[2](.success(()))
            callbacks[2](.failure(RestartError.helperFailed))
            check(terminated == 1 && restart.isRestarting, "ready handoff terminates once and remains paused until exit")
            check(opens == afterPause && !output, "successful handoff never resumes old audio")
            check(microphone.enabled == consent, "success preserves runtime consent")
            microphone.stop()
        }
        // A user revocation or another lifecycle pause during handoff wins.
        for revoke in [false, true] {
            let microphone = RemoteMicrophoneController()
            microphone.schedule = { _, callback in DispatchWorkItem(block: callback) }
            var opens = 0
            microphone.open = { _ in opens += 1; return .sent }
            microphone.setEnabled(true)
            var callback: AppRestartCoordinator.Completion?
            let restart = AppRestartCoordinator(microphone: microphone, cancelMappings: {},
                refreshDemand: { microphone.setDemand(.active(1), source: .chromecast) },
                prepare: { callback = $0 }, ready: {}, failed: { _ in })
            restart.restart()
            if revoke { microphone.setEnabled(false) } else { microphone.suspend("sleep") }
            callback?(.failure(RestartError.helperFailed))
            check(opens == 0, "failure recovery respects revocation or another suspension")
            check(microphone.enabled == !revoke, "failure cannot undo newer user consent")
            microphone.stop()
        }
        // A failed handoff must not open a second stream before close ACK.
        do {
            let microphone = RemoteMicrophoneController()
            microphone.schedule = { _, callback in DispatchWorkItem(block: callback) }
            var opens = 0, output = false
            microphone.open = { _ in opens += 1; return .sent }
            microphone.outputChanged = { output = $0 }
            microphone.setEnabled(true)
            microphone.setDemand(.active(1), source: .chromecast)
            microphone.audioStarted(.chromecast, reason: 0)
            var callback: AppRestartCoordinator.Completion?
            let restart = AppRestartCoordinator(microphone: microphone, cancelMappings: {},
                refreshDemand: { microphone.setDemand(.active(1), source: .chromecast) },
                prepare: { callback = $0 }, ready: {}, failed: { _ in })
            restart.restart()
            callback?(.failure(RestartError.helperFailed))
            check(opens == 1 && !output && microphone.closePendingCount == 1,
                  "fresh demand still waits for previous close ACK")
            microphone.audioStopped(.chromecast, reason: 0)
            check(opens == 1 && !output && microphone.closePendingCount == 0,
                  "close ACK publishes teardown without reopening inside BLE reset")
            microphone.setDemand(.active(1), source: .chromecast)
            check(opens == 2 && !output, "next demand poll opens fresh stream but waits for START ACK")
            microphone.audioStarted(.chromecast, reason: 0)
            check(output && microphone.enabled, "new stream ACK resumes writer with retained consent")
            microphone.stop()
        }
        // Synchronous failure uses exactly the same recovery path.
        let microphone = RemoteMicrophoneController()
        var sampled = 0, reported = 0
        let restart = AppRestartCoordinator(microphone: microphone, cancelMappings: {}, refreshDemand: { sampled += 1 },
            prepare: { $0(.failure(RestartError.invalidBundle)) }, ready: {}, failed: { _ in reported += 1 })
        restart.restart()
        check(!restart.isRestarting && sampled == 1 && reported == 1, "synchronous handoff failure recovers once")
        FileHandle.standardOutput.write(Data("[RESTART-LIFECYCLE] \(checks - failures)/\(checks); real coordinator/controller, no real restart, production preferences or audio\n".utf8))
        return failures == 0
    }
}
#endif
