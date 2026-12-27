#if DEBUG
import CoreAudio
import Foundation

@MainActor
enum SystemAudioInputSelfTest {
    static func settingsReadRunsOffMain() async -> Bool {
        let snapshot = await SystemAudioInput.settingsSnapshot {
            .init(devices: [], selectedUID: Thread.isMainThread ? "main" : "worker")
        }
        let passed = snapshot.selectedUID == "worker"
        FileHandle.standardOutput.write(Data("[SYSTEM-INPUT] \(passed ? "PASS" : "FAIL") settings read stays off the main thread\n".utf8))
        return passed
    }

    private final class ListenerFixture: @unchecked Sendable {
        // Registration, delivery and inspection all use the same serial queue.
        let queue = DispatchQueue(label: "com.keyline.test.audio-input-events")
        var callbacks: [AudioObjectPropertySelector: AudioObjectPropertyListenerBlock] = [:]
        var removed: Set<AudioObjectPropertySelector> = []
    }

    static func settingsFollowChanges() async -> Bool {
        let fixture = ListenerFixture()
        let selectors = [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice]
        let observation = Task { () -> Bool in
            var iterator = SystemAudioInput.settingsChanges(queue: fixture.queue) { selector, _, block, add in
                if add { fixture.callbacks[selector] = block }
                else {
                    fixture.callbacks.removeValue(forKey: selector)
                    fixture.removed.insert(selector)
                }
                return noErr
            }.makeAsyncIterator()
            guard await iterator.next() != nil else { return false }
            for selector in selectors {
                let delivered = fixture.queue.sync {
                    guard let callback = fixture.callbacks[selector] else { return false }
                    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                             mElement: kAudioObjectPropertyElementMain)
                    for _ in 0..<8 { callback(1, &address) }
                    return true
                }
                guard delivered, await iterator.next() != nil else { return false }
            }
            // Neither burst should leave a backlog, and the old 1s refresh must not recur.
            return await iterator.next() == nil
        }
        try? await Task.sleep(for: .milliseconds(1_250))
        observation.cancel()
        let quiet = await observation.value
        let removed = fixture.queue.sync { fixture.callbacks.isEmpty && fixture.removed == Set(selectors) }
        let passed = quiet && removed
        FileHandle.standardOutput.write(Data("[SYSTEM-INPUT] \(passed ? "PASS" : "FAIL") device/default notifications, burst coalescing, idle silence and cancellation cleanup\n".utf8))
        return passed
    }

    static func run() -> Bool {
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if !value { failures += 1; FileHandle.standardError.write(Data("[SYSTEM-INPUT] FAIL \(label)\n".utf8)) }
        }
        func device(_ id: UInt32, _ uid: String, _ channels: Int) -> AudioDeviceDescriptor {
            .init(id: id, uid: uid, name: uid, inputChannels: channels, outputChannels: 2, nominalSampleRate: 48_000, transport: 0)
        }
        var devices = [device(1, "built-in", 1), device(2, "loopback", 2), device(3, "speaker", 0)]
        var current: UInt32? = 1, writes = [UInt32](), fail = false, acceptWithoutChange = false
        let input = SystemAudioInput(operations: .init(devices: { devices }, current: { current }, select: { id in
            writes.append(id)
            if fail { return -1 }
            if !acceptWithoutChange { current = id }
            return noErr
        }))
        check(input.snapshot().devices.count == 2 && input.snapshot().selectedUID == "built-in", "enumerates only inputs")
        _ = input.snapshot(); _ = input.snapshot()
        check(writes.isEmpty, "enumeration and refresh never select or start I/O")
        check(input.select(uid: "built-in") == nil && writes.isEmpty, "same selection is a no-op")
        check(input.select(uid: "loopback") == nil && current == 2 && writes == [2], "explicit user choice selects once")
        check(input.select(uid: "speaker") != nil && writes == [2], "output-only target rejected")
        devices.removeAll { $0.id == 1 }
        check(input.select(uid: "built-in") != nil && current == 2 && writes == [2], "disconnected input never falls back")
        fail = true; current = 1
        check(input.select(uid: "loopback") != nil && current == 1, "HAL write failure is surfaced")
        fail = false; acceptWithoutChange = true
        check(input.select(uid: "loopback") != nil && current == 1, "accepted request is not faked as confirmed selection")
        devices.append(device(4, "loopback", 2)); let before = writes.count
        check(input.select(uid: "loopback") != nil && writes.count == before, "ambiguous UID rejected")
        current = nil
        check(input.snapshot().selectedUID == nil && writes.count == before, "unreadable default does not set a fallback")
        FileHandle.standardOutput.write(Data("[SYSTEM-INPUT] \(checks - failures)/\(checks); fixtures only, no default route changed\n".utf8))
        return failures == 0
    }
}
#endif
