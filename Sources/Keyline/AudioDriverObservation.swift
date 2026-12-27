import CoreAudio
import Foundation

/// Observes only while audio has been explicitly requested. No fallback scan loop.
final class AudioDriverObservation {
    private let changed: AudioObjectPropertyListenerBlock
    private var registrations: [(AudioObjectID, AudioObjectPropertyAddress)] = []
    private(set) var endpoint: AudioDeviceID?

    init(endpoint: AudioDeviceID?, invalidate: @escaping () -> Void) {
        self.endpoint = endpoint
        changed = { _, _ in invalidate() }
        add(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
        if let endpoint {
            add(endpoint, kAudioDevicePropertyNominalSampleRate)
            add(endpoint, kAudioDevicePropertyDeviceIsAlive)
            add(endpoint, kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeInput)
            add(endpoint, kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeOutput)
        }
    }

    private func add(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                     scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        if AudioObjectAddPropertyListenerBlock(object, &address, .main, changed) == noErr { registrations.append((object, address)) }
    }

    deinit {
        for (object, var address) in registrations { _ = AudioObjectRemovePropertyListenerBlock(object, &address, .main, changed) }
    }
}
