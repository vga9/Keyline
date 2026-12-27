import CoreAudio
import Foundation

/// Device enumeration is read-only. Only select(uid:) can change the system
/// default, and the settings Picker invokes it from an explicit user selection.
struct SystemAudioInput {
    struct Snapshot: Equatable, Sendable {
        var devices: [AudioDeviceDescriptor]
        var selectedUID: String?
        var driverReadiness: AudioDriverReadiness? = nil
    }
    struct Operations {
        var devices: () -> [AudioDeviceDescriptor]
        var current: () -> AudioDeviceID?
        var select: (AudioDeviceID) -> OSStatus
        static let system = Operations(devices: CoreAudioDeviceCatalog.devices, current: {
            CoreAudioClientDemand.scalar(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice)
        }, select: { device in
            var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            let system = AudioObjectID(kAudioObjectSystemObject)
            var settable: DarwinBoolean = false
            let queried = AudioObjectIsPropertySettable(system, &address, &settable)
            guard queried == noErr else { return queried }
            guard settable.boolValue else { return kAudioHardwareIllegalOperationError }
            var value = device
            return AudioObjectSetPropertyData(system, &address, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &value)
        })
    }
    // The first HAL read can block. Keep settings snapshots serialized off the
    // main thread; the view owns the lifetime of its HAL observation.
    private static let settingsQueue = DispatchQueue(label: "com.keyline.settings.audio-input", qos: .utility)
    static func settingsSnapshot(read: @escaping @Sendable () -> Snapshot = { Self().snapshot(driverInstalled: AudioDriverReadiness.installedOnDisk) }) async -> Snapshot {
        await withCheckedContinuation { continuation in
            settingsQueue.async { continuation.resume(returning: read()) }
        }
    }

    typealias SettingsListener = @Sendable (AudioObjectPropertySelector, DispatchQueue, @escaping AudioObjectPropertyListenerBlock, Bool) -> OSStatus

    /// Read once when the tab opens, then when the device list or default input changes.
    /// The stream only carries invalidations so slow reads cannot build a backlog.
    static func settingsChanges(queue: DispatchQueue = settingsQueue,
                                listener: @escaping SettingsListener = updateSystemListener) -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let observation = SettingsObservation(queue: queue, listener: listener) { continuation.yield(()) }
            continuation.onTermination = { _ in queue.async { observation.stop() } }
            queue.async { observation.start() }
        }
    }

    private static let updateSystemListener: SettingsListener = { selector, queue, block, add in
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        return add ? AudioObjectAddPropertyListenerBlock(system, &address, queue, block)
                   : AudioObjectRemovePropertyListenerBlock(system, &address, queue, block)
    }

    // Mutable registration state is confined to the serial observation queue.
    private final class SettingsObservation: @unchecked Sendable {
        private let queue: DispatchQueue
        private let listener: SettingsListener
        private let invalidate: @Sendable () -> Void
        private let block: AudioObjectPropertyListenerBlock
        private var registered: [AudioObjectPropertySelector] = []
        private var fallback: DispatchSourceTimer?

        init(queue: DispatchQueue, listener: @escaping SettingsListener, invalidate: @escaping @Sendable () -> Void) {
            self.queue = queue
            self.listener = listener
            self.invalidate = invalidate
            block = { _, _ in invalidate() }
        }

        func start() {
            let selectors = [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice]
            registered = selectors.filter { listener($0, queue, block, true) == noErr }
            if registered.count != selectors.count {
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + .seconds(5), repeating: .seconds(5), leeway: .milliseconds(500))
                timer.setEventHandler(handler: invalidate)
                timer.resume()
                fallback = timer
            }
            invalidate()
        }

        func stop() {
            fallback?.cancel()
            fallback = nil
            for selector in registered { _ = listener(selector, queue, block, false) }
            registered.removeAll()
        }
    }

    let operations: Operations
    init(operations: Operations = .system) { self.operations = operations }
    func snapshot(driverInstalled: Bool? = nil) -> Snapshot {
        let catalog = operations.devices()
        let devices = catalog.filter { $0.inputChannels > 0 }
        let selected = operations.current()
        return .init(devices: devices, selectedUID: devices.first { $0.id == selected }?.uid,
                     driverReadiness: driverInstalled.map { AudioDriverReadiness.resolve(devices: catalog, installed: $0) })
    }
    /// Re-enumerate at click time; never select a stale ID or another device as
    /// fallback. Failure is surfaced; there is no temporary route or restore.
    func select(uid: String) -> String? {
        let matches = operations.devices().filter { $0.uid == uid && $0.inputChannels > 0 }
        guard matches.count == 1, let device = matches.first else { return "所选输入设备已不可用，请重新选择。" }
        if operations.current() == device.id { return nil }
        let status = operations.select(device.id)
        guard status == noErr else { return "无法更改系统默认输入，请在系统声音设置中选择。" }
        guard operations.current() == device.id else { return "尚未确认系统输入切换，请检查系统声音设置。" }
        return nil
    }
}
