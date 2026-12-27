#if DEBUG
import Foundation

@MainActor
enum AudioClientDemandSelfTest {
    static func run() -> Bool {
        var checks = 0, failures = 0
        func check(_ result: AudioClientDemand, _ expected: AudioClientDemand, _ label: String) {
            checks += 1
            if result != expected { failures += 1; FileHandle.standardError.write(Data("[AUDIO-DEMAND] FAIL \(label): \(result) != \(expected)\n".utf8)) }
        }
        typealias Client = AudioClientDemand.Client
        func resolve(_ clients: [Client]?, device: UInt32? = 42) -> AudioClientDemand {
            .resolve(clients, device: device, excluding: [100])
        }
        let writer = Client(pid: 100, runningInput: true, inputDevices: [42])
        let reader = Client(pid: 200, runningInput: true, inputDevices: [42])
        let reader2 = Client(pid: 300, runningInput: true, inputDevices: [42])
        check(resolve([]), .idle, "device presence is not demand")
        check(resolve([writer]), .idle, "own writer cannot self-sustain audio")
        check(resolve([reader]), .active(1), "explicit external reader, independent of default input")
        check(resolve([reader, reader2]), .active(2), "multiple readers aggregate")
        check(resolve([writer, reader]), .active(1), "exclude only own process")
        check(resolve([Client(pid: 200, runningInput: false, inputDevices: [42])]), .idle, "selected but not running is not demand")
        check(resolve([Client(pid: 200, runningInput: true, inputDevices: [43])]), .idle, "another input device is not remote demand")
        check(resolve(nil), .unknown, "failed process enumeration is not idle")
        check(resolve([], device: nil), .unknown, "missing endpoint is not idle")
        check(resolve([], device: 0), .unknown, "unknown endpoint is not idle")
        check(resolve([Client(pid: nil, runningInput: true, inputDevices: [42])]), .unknown, "unreadable identity cannot be guessed")
        check(resolve([Client(pid: 200, runningInput: nil, inputDevices: [42])]), .unknown, "unreadable running state")
        check(resolve([Client(pid: 200, runningInput: true, inputDevices: nil)]), .unknown, "unreadable device scope")
        check(resolve([Client(pid: 200, runningInput: false, inputDevices: nil)]), .idle, "inactive client does not require device query")
        check(resolve([Client(pid: 100, runningInput: nil, inputDevices: nil)]), .idle, "own metadata failure cannot create unknown external demand")
        check(resolve([reader, Client(pid: 300, runningInput: nil, inputDevices: nil)]), .active(1), "known demand remains evidence even if another process races")
        // A sequence asserts that dropping one reader cannot stop the other,
        // and that no old reader survives after the last client leaves.
        for (clients, expected) in [([reader, reader2], AudioClientDemand.active(2)), ([reader2], .active(1)), ([], .idle)] {
            check(resolve(clients), expected, "last-reader lifecycle")
        }
        FileHandle.standardOutput.write(Data("[AUDIO-DEMAND] \(checks - failures)/\(checks); fixtures only, no audio I/O or preferences\n".utf8))
        return failures == 0
    }
}
#endif
