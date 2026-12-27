#if DEBUG
import Foundation

enum ATVVAudioDeliverySelfTest {
    static func run() -> Bool {
        enum Action { case forward, retireOnFrame, retireInPermission, deny }
        var action = Action.forward
        var events = [String]()
        var clock: UInt64 = 0
        var retire: () -> Void = {}
        let delivery = ATVVAudioDelivery(
            sink: .init(onStreamStart: { events.append("sink-start") }, receive: { frame, gain in
                if frame.sampleRate == 16_000, gain == RemoteAudioCalibration.sourceGain { events.append("pcm") }
            }), logTag: "DELIVERY-TEST", permitted: {
                if action == .retireInPermission { retire() }
                return action != .deny
            }, time: { clock += 1; return clock }, publish: { event in
                switch event {
                case .stream(true, 16_000): events.append("start")
                case .began: events.append("began")
                case .frame:
                    events.append("frame")
                    if action == .retireOnFrame { retire() }
                case .ended: events.append("up")
                case .level: events.append("level")
                default: events.append("unexpected")
                }
            })
        retire = { [weak delivery] in delivery?.retire(reason: 0xFC, hadStream: true) }
        let frame = ATVVVoiceSession.Event.frame(.init(sequence: 0, sampleRate: 16_000, samples: [0, 1, -1]), 3)
        delivery.consume(frame)
        delivery.synchronized()
        guard delivery.initialSyncs == 1 else { return false }
        delivery.consume(.started(0, 16_000, 0))
        guard delivery.initialSyncs == 0 else { return false }
        delivery.consume(frame)
        guard events == ["start", "began", "sink-start", "frame", "pcm", "level"] else { return false }
        events.removeAll()
        action = .retireOnFrame
        delivery.consume(frame)
        delivery.consume(frame)
        guard events == ["frame"] else { return false }
        events.removeAll()
        action = .deny
        delivery.consume(.started(0, 16_000, 1))
        delivery.consume(frame)
        guard events == ["start", "began", "frame", "level"] else { return false }
        events.removeAll()
        action = .retireInPermission
        delivery.consume(frame)
        guard events == ["frame"] else { return false }
        events.removeAll()
        delivery.consume(.stopped(0, nil))
        guard events == ["up", "level"] else { return false }
        Swift.print("[ATVV-DELIVERY-TEST] calibrated PCM, revocation, stale-frame isolation and STOP without PCM pass")
        return true
    }
}
#endif
