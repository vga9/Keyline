import CoreAudio
import Foundation

/// The only supported loopback endpoint. Preferences cannot select another driver.
/// Discovery validates identity and format without changing the system route.
enum LoopbackDriverProfile: String, CaseIterable, Identifiable {
    case blackHole2ch

    var id: String { rawValue }
    var deviceName: String { "BlackHole 2ch" }
    var title: String { "BlackHole 2ch" }
    var deviceUID: String { "BlackHole2ch_UID" }
    static let current: Self = .blackHole2ch

    func endpoint(in devices: [AudioDeviceDescriptor]) -> AudioDeviceDescriptor? {
        // Exactly one device with the expected UID; a matching display name
        // is not proof of identity. The current renderer requires 48 kHz.
        let matches = devices.filter { $0.uid == deviceUID }
        guard matches.count == 1, let device = matches.first,
              device.inputChannels == 2, device.outputChannels == 2,
              device.nominalSampleRate == 48_000 else { return nil }
        return device
    }
}

struct AudioDeviceDescriptor: Equatable, Sendable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let inputChannels: Int
    let outputChannels: Int
    let nominalSampleRate: Double
    let transport: UInt32
}

/// Read-only HAL queries shared by the renderer and system-input lease.
/// Does not start an audio device, set sample rates or change default routes.
enum CoreAudioDeviceCatalog {
    static func string(_ selector: AudioObjectPropertySelector, device: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                mElement: kAudioObjectPropertyElementMain)
        let value = UnsafeMutablePointer<CFString?>.allocate(capacity: 1)
        value.initialize(to: nil)
        defer { value.deinitialize(count: 1); value.deallocate() }
        var size = UInt32(MemoryLayout<CFString?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, value) == noErr else { return nil }
        return value.pointee.map { $0 as String }
    }

    static func deviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard !ids.isEmpty, AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }
    private static func channels(device: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
              size >= MemoryLayout<AudioBufferList>.size else { return 0 }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, storage) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(storage.assumingMemoryBound(to: AudioBufferList.self))
            .reduce(0) { $0 + Int($1.mNumberChannels) }
    }
    static func devices() -> [AudioDeviceDescriptor] { devices(matchingUID: nil) }

    static func devices(matchingUID wanted: String?) -> [AudioDeviceDescriptor] {
        deviceIDs().compactMap { id in
            guard let uid = string(kAudioDevicePropertyDeviceUID, device: id),
                  wanted == nil || uid == wanted else { return nil }
            let name = string(kAudioObjectPropertyName, device: id) ?? "Unknown"
            var rate: Double = 0
            var size = UInt32(MemoryLayout<Double>.size)
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &rate) == noErr else { return nil }
            var transport: UInt32 = 0
            size = UInt32(MemoryLayout<UInt32>.size)
            address.mSelector = kAudioDevicePropertyTransportType
            _ = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &transport)
            return AudioDeviceDescriptor(id: id, uid: uid, name: name,
                inputChannels: channels(device: id, scope: kAudioObjectPropertyScopeInput),
                outputChannels: channels(device: id, scope: kAudioObjectPropertyScopeOutput),
                nominalSampleRate: rate, transport: transport)
        }
    }

    static func loopbackReport() -> String {
        let devices = devices()
        return LoopbackDriverProfile.allCases.map { profile in
            guard let device = devices.first(where: { $0.uid == profile.deviceUID }) else {
                return "\(profile.deviceName): NOT VISIBLE TO HAL"
            }
            let bytes = (0..<4).map { UInt8(truncatingIfNeeded: device.transport >> (24 - $0 * 8)) }
            let transport = String(bytes: bytes, encoding: .ascii) ?? String(device.transport)
            return "\(profile.deviceName): HAL name=\(device.name), UID=\(device.uid), input=\(device.inputChannels), output=\(device.outputChannels), Hz=\(device.nominalSampleRate), transport=\(transport), usable=\(profile.endpoint(in: devices) != nil)"
        }.joined(separator: "\n")
    }
}
