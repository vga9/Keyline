import Foundation
import KeylineHIDHelperInstall
import KeylineInput

/// A small device seam; transport ownership stays entirely inside the provider.
protocol RemoteProvider: AnyObject {
    var id: SupportedRemoteID { get }
    var onButtonEdge: ((RemoteButtonEdge) -> Void)? { get set }
    var onCaptureChanged: ((HIDCaptureState) -> Void)? { get set }
    var batteryLevel: RemoteBatteryLevel? { get }
    var captureState: HIDCaptureState { get }
    var helperInstallationStatus: HIDHelperInstallationStatus { get }
    var isRunning: Bool { get }
    var isCapturing: Bool { get }
    var isAudioReady: Bool { get }
    var onHIDConnectionChanged: ((Bool) -> Void)? { get set }
    var onBatteryChanged: ((RemoteBatteryLevel?) -> Void)? { get set }
    var allowsAudio: () -> Bool { get set }
    var onStreamingChanged: ((Bool, Int) -> Void)? { get set }
    var onConnectionChanged: ((Bool) -> Void)? { get set }
    var onAudioPathInterrupted: (() -> Void)? { get set }
    var onVoiceButtonBeforeNegotiation: ((Bool) -> Void)? { get set }
    var onVoiceTransportLost: (() -> Void)? { get set }
    var onSearchRequested: (() -> Void)? { get set }
    var onAudioStarted: ((UInt8, Int) -> Void)? { get set }
    var onAudioStopped: ((UInt8) -> Void)? { get set }
    var onAudioFrame: (() -> Void)? { get set }
    var onMicrophoneOpenFailed: ((UInt16) -> Void)? { get set }
    var onLevel: ((Double, Int) -> Void)? { get set }
    var bluetoothRadioState: BluetoothRadioState { get }
    var hasSeenRemote: Bool { get }
    var onBluetoothRadioStateChanged: ((BluetoothRadioState) -> Void)? { get set }
    var onRemoteSeenChanged: ((Bool) -> Void)? { get set }
    var isHelperAdminActionInProgress: Bool { get }
    var onHelperAdminActionProgressChanged: ((Bool) -> Void)? { get set }
    var onHelperAdminFailure: ((HIDHelperAdminOperation, Int32) -> Void)? { get set }
    func start()
    func stop()
    func performHelperInstallAction(_ action: HIDHelperInstallAction)
    func repairHIDHelper()
    func startConnection()
    func stopConnection()
    func openMicrophone() -> RemoteMicrophoneOpenResult
    func closeMicrophone(force: Bool)
}

enum RemoteProviders {
    static func google(pcmOutput: RemotePCMOutput) -> any RemoteProvider {
        GoogleRemoteProvider(pcmOutput: pcmOutput)
    }
}

final class GoogleRemoteProvider: RemoteProvider {
    let id: SupportedRemoteID = .chromecast
    var onCaptureChanged: ((HIDCaptureState) -> Void)?
    var onHIDConnectionChanged: ((Bool) -> Void)?
    var onButtonEdge: ((RemoteButtonEdge) -> Void)?
    var onBluetoothRadioStateChanged: ((BluetoothRadioState) -> Void)?
    var onRemoteSeenChanged: ((Bool) -> Void)?
    var onHelperAdminActionProgressChanged: ((Bool) -> Void)?
    var onHelperAdminFailure: ((HIDHelperAdminOperation, Int32) -> Void)?
    private lazy var hid = ChromecastRemoteHIDBridge { [weak self] edge in self?.onButtonEdge?(edge) }
    private let ble: BLEBridge
    init(pcmOutput: RemotePCMOutput) {
        ble = BLEBridge(nameHint: "Chromecast Remote", savedUUIDFilename: "g9-peer-uuid.txt",
                        logTag: "CAST-BLE", resetSessionOnConnect: true, pcmOutput: pcmOutput)
        hid.onConnectionChanged = { [weak self] connected in
            guard let self else { return }
            self.onHIDConnectionChanged?(connected)
            self.onCaptureChanged?(self.captureState)
        }
        hid.onAdminActionInProgressChanged = { [weak self] inProgress in
            self?.onHelperAdminActionProgressChanged?(inProgress)
        }
        hid.onAdminFeedback = { [weak self] feedback in
            guard case .failed(let operation, let code) = feedback else { return }
            self?.onHelperAdminFailure?(operation, code)
        }
        ble.onRadioStateChanged = { [weak self] state in
            self?.onBluetoothRadioStateChanged?(state)
        }
        ble.onRemoteSeenChanged = { [weak self] seen in
            self?.onRemoteSeenChanged?(seen)
        }
    }
    var batteryLevel: RemoteBatteryLevel? { ble.battery.level }
    var captureState: HIDCaptureState { hid.captureState }
    var helperInstallationStatus: HIDHelperInstallationStatus { hid.helperInstallationStatus }
    var isRunning: Bool { hid.isRunning }
    var isCapturing: Bool { hid.isCapturing }
    var isAudioReady: Bool { ble.isAudioReady }
    var bluetoothRadioState: BluetoothRadioState { ble.radioState }
    var hasSeenRemote: Bool { ble.hasSeenRemote }
    var isHelperAdminActionInProgress: Bool { hid.isAdminActionInProgress }
    func start() { hid.start(); onCaptureChanged?(captureState) }
    func stop() { hid.stop(); onCaptureChanged?(captureState) }
    func performHelperInstallAction(_ action: HIDHelperInstallAction) {
        hid.performAdminAction(action)
        onCaptureChanged?(captureState)
    }
    func repairHIDHelper() {
        hid.repairHelper()
        onCaptureChanged?(captureState)
    }
    func startConnection() { ble.start() }
    func stopConnection() { ble.stop() }
    func openMicrophone() -> RemoteMicrophoneOpenResult { ble.openMicrophone() }
    func closeMicrophone(force: Bool) { ble.closeMicrophone(force: force) }
    var onBatteryChanged: ((RemoteBatteryLevel?) -> Void)? { get { ble.battery.onChange } set { ble.battery.onChange = newValue } }
    var allowsAudio: () -> Bool { get { ble.allowsAudio } set { ble.allowsAudio = newValue } }
    var onStreamingChanged: ((Bool, Int) -> Void)? { get { ble.onStreamingChanged } set { ble.onStreamingChanged = newValue } }
    var onConnectionChanged: ((Bool) -> Void)? { get { ble.onConnectionChanged } set { ble.onConnectionChanged = newValue } }
    var onAudioPathInterrupted: (() -> Void)? { get { ble.onAudioPathInterrupted } set { ble.onAudioPathInterrupted = newValue } }
    var onVoiceButtonBeforeNegotiation: ((Bool) -> Void)? { get { ble.onVoiceButtonBeforeNegotiation } set { ble.onVoiceButtonBeforeNegotiation = newValue } }
    var onVoiceTransportLost: (() -> Void)? { get { ble.onVoiceTransportLost } set { ble.onVoiceTransportLost = newValue } }
    var onSearchRequested: (() -> Void)? { get { ble.onSearchRequested } set { ble.onSearchRequested = newValue } }
    var onAudioStarted: ((UInt8, Int) -> Void)? { get { ble.onAudioStarted } set { ble.onAudioStarted = newValue } }
    var onAudioStopped: ((UInt8) -> Void)? { get { ble.onAudioStopped } set { ble.onAudioStopped = newValue } }
    var onAudioFrame: (() -> Void)? { get { ble.onAudioFrame } set { ble.onAudioFrame = newValue } }
    var onMicrophoneOpenFailed: ((UInt16) -> Void)? { get { ble.onMicrophoneOpenFailed } set { ble.onMicrophoneOpenFailed = newValue } }
    var onLevel: ((Double, Int) -> Void)? { get { ble.onLevel } set { ble.onLevel = newValue } }
}
