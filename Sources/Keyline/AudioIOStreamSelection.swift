import CoreAudio
import Foundation

/// Restrict one IOProc's direction, not the device or other clients. The HAL
/// defaults a duplex IOProc to both directions even if its callback ignores one.
enum AudioIOStreamSelection {
    static func disable(device: AudioDeviceID, proc: AudioDeviceIOProcID, scope: AudioObjectPropertyScope) -> OSStatus {
        var streams = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let queried = AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &size)
        guard queried == noErr else { return queried }
        guard size.isMultiple(of: UInt32(MemoryLayout<AudioStreamID>.size)) else { return kAudioHardwareBadPropertySizeError }
        let count = Int(size) / MemoryLayout<AudioStreamID>.size
        if count == 0 { return noErr }
        guard count <= 1024, let offset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn) else { return kAudioHardwareBadPropertySizeError }
        let bytes = offset + count * MemoryLayout<UInt32>.size
        let storage = UnsafeMutableRawPointer.allocate(byteCount: max(bytes, MemoryLayout<AudioHardwareIOProcStreamUsage>.size), alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { storage.deallocate() }
        memset(storage, 0, bytes)
        let usage = storage.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
        usage.pointee.mIOProc = unsafeBitCast(proc, to: UnsafeMutableRawPointer.self)
        usage.pointee.mNumberStreams = UInt32(count)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyIOProcStreamUsage, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(bytes), storage)
    }
}
