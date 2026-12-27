import CoreAudio
import Foundation

/// Read-only demand evidence. Device selection and our own writer are not demand.
/// Unknown is distinct from idle; a disappearing process is resampled, not guessed.
enum AudioClientDemand: Equatable {
    case idle
    case active(Int)
    case unknown

    struct Client {
        var pid: pid_t?
        var runningInput: Bool?
        var inputDevices: [AudioDeviceID]?
    }
    static func resolve(_ clients: [Client]?, device: AudioDeviceID?, excluding: Set<pid_t>) -> AudioClientDemand {
        guard let clients, let device, device != kAudioObjectUnknown else { return .unknown }
        var active = 0, incomplete = false
        for client in clients {
            guard let pid = client.pid else { incomplete = true; continue }
            if excluding.contains(pid) { continue }
            guard let running = client.runningInput else { incomplete = true; continue }
            if !running { continue }
            guard let devices = client.inputDevices else { incomplete = true; continue }
            if devices.contains(device) { active += 1 }
        }
        if active > 0 { return .active(active) }
        return incomplete ? .unknown : .idle
    }
}

/// This module queries HAL metadata only; it never starts an IOProc, records,
/// changes a default device, or looks for a particular input-method identity.
enum CoreAudioClientDemand {
    static func scalar(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr, size == MemoryLayout<UInt32>.size else { return nil }
        return value
    }
    static func objects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID]? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr,
              size <= 1_048_576, size.isMultiple(of: UInt32(MemoryLayout<AudioObjectID>.size)) else { return nil }
        if size == 0 { return [] }
        var values = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        let status = values.withUnsafeMutableBytes { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0.baseAddress!) }
        guard status == noErr, size.isMultiple(of: UInt32(MemoryLayout<AudioObjectID>.size)), Int(size) <= values.count * MemoryLayout<AudioObjectID>.size else { return nil }
        return Array(values.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }
    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let value = UnsafeMutablePointer<CFString?>.allocate(capacity: 1)
        value.initialize(to: nil)
        defer { value.deinitialize(count: 1); value.deallocate() }
        var size = UInt32(MemoryLayout<CFString?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, value) == noErr else { return nil }
        return value.pointee.map { $0 as String }
    }
    static func sample(device: AudioDeviceID?, excluding: Set<pid_t> = [getpid()]) -> AudioClientDemand {
        guard let processes = objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) else { return .unknown }
        let clients = processes.map { object -> AudioClientDemand.Client in
            let pid = scalar(object, kAudioProcessPropertyPID).map { pid_t(bitPattern: $0) }
            if let pid, excluding.contains(pid) { return .init(pid: pid, runningInput: false, inputDevices: []) }
            let running = scalar(object, kAudioProcessPropertyIsRunningInput).map { $0 != 0 }
            return .init(pid: pid, runningInput: running, inputDevices: running == true ? objects(object, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput) : [])
        }
        return .resolve(clients, device: device, excluding: excluding)
    }
    static func process(_ pid: pid_t = getpid()) -> AudioObjectID? {
        objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)?.first {
            scalar($0, kAudioProcessPropertyPID) == UInt32(bitPattern: pid)
        }
    }
}
