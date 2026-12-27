import CoreAudio
import Foundation

/// Owns this process's IOProc only, never device registration or default routes.
/// Control operations are serialized on the main run loop; render is CoreAudio's.
protocol AudioOutputIO: AnyObject {
    var deviceID: AudioDeviceID? { get }
    var isRunning: Bool { get }
    @discardableResult func start(deviceID: AudioDeviceID, render: @escaping (UnsafeMutablePointer<AudioBufferList>) -> Void) -> Bool
    @discardableResult func stop() -> Bool
}

final class HALAudioOutputIO: AudioOutputIO {
    typealias Render = (UnsafeMutablePointer<AudioBufferList>) -> Void
    struct Operations {
        var create: (AudioDeviceID, @escaping Render) -> (OSStatus, AudioDeviceIOProcID?)
        var outputOnly: (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus
        var start: (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus
        var stop: (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus
        var destroy: (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus
        static let system = Operations(create: { device, render in
            var proc: AudioDeviceIOProcID?
            let status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { _, _, _, output, _ in render(output) }
            return (status, proc)
        }, outputOnly: { AudioIOStreamSelection.disable(device: $0, proc: $1, scope: kAudioObjectPropertyScopeInput) }, start: { AudioDeviceStart($0, $1) }, stop: { AudioDeviceStop($0, $1) },
           destroy: { AudioDeviceDestroyIOProcID($0, $1) })
    }
    private let operations: Operations
    init(operations: Operations = .system) { self.operations = operations }
    deinit { _ = stop() }
    private(set) var deviceID: AudioDeviceID?
    private var ioProc: AudioDeviceIOProcID?
    private(set) var isRunning = false
    var report: (String) -> Void = { print($0) }

    func start(deviceID: AudioDeviceID, render: @escaping (UnsafeMutablePointer<AudioBufferList>) -> Void) -> Bool {
        if self.deviceID == deviceID, isRunning { return true }
        guard stop() else { return false }
        let (created, proc) = operations.create(deviceID, render)
        guard created == noErr, let proc else {
            report("[AUDIO] IOProc create failed: \(created)"); return false
        }
        self.deviceID = deviceID
        ioProc = proc
        let direction = operations.outputOnly(deviceID, proc)
        guard direction == noErr else {
            report("[AUDIO] IOProc output-only configuration failed: \(direction)")
            _ = stop()
            return false
        }
        let started = operations.start(deviceID, proc)
        guard started == noErr else {
            report("[AUDIO] IOProc start failed: \(started)")
            _ = stop()
            return false
        }
        isRunning = true
        return true
    }

    func stop() -> Bool {
        guard let deviceID, let ioProc else { return true }
        if isRunning {
            let status = operations.stop(deviceID, ioProc)
            guard status == noErr else {
                report("[AUDIO] IOProc stop failed: \(status)"); return false
            }
            isRunning = false
        }
        let status = operations.destroy(deviceID, ioProc)
        guard status == noErr else {
            // Keep ownership so cleanup can be retried; never claim release.
            report("[AUDIO] IOProc destroy failed: \(status)"); return false
        }
        self.ioProc = nil
        self.deviceID = nil
        return true
    }
}
