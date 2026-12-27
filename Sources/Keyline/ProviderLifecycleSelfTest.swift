#if DEBUG
import Foundation
import KeylineHIDHelperInstall
import KeylineInput

private final class FakeRemoteProvider: RemoteProvider {
    var onButtonEdge: ((RemoteButtonEdge) -> Void)?
    var onCaptureChanged: ((HIDCaptureState) -> Void)?
    var id: SupportedRemoteID = .chromecast
    var batteryLevel: RemoteBatteryLevel? = nil
    var captureState: HIDCaptureState = .waiting
    var helperInstallationStatus: HIDHelperInstallationStatus = .notInstalled
    var isRunning: Bool = false
    var isCapturing: Bool = false
    var isAudioReady: Bool = false
    var onHIDConnectionChanged: ((Bool) -> Void)? = nil
    var onBatteryChanged: ((RemoteBatteryLevel?) -> Void)? = nil
    var allowsAudio: () -> Bool = { false }
    var onStreamingChanged: ((Bool, Int) -> Void)? = nil
    var onConnectionChanged: ((Bool) -> Void)? = nil
    var onAudioPathInterrupted: (() -> Void)? = nil
    var onVoiceButtonBeforeNegotiation: ((Bool) -> Void)? = nil
    var onVoiceTransportLost: (() -> Void)? = nil
    var onSearchRequested: (() -> Void)? = nil
    var onAudioStarted: ((UInt8, Int) -> Void)? = nil
    var onAudioStopped: ((UInt8) -> Void)? = nil
    var onAudioFrame: (() -> Void)? = nil
    var onMicrophoneOpenFailed: ((UInt16) -> Void)? = nil
    var onLevel: ((Double, Int) -> Void)? = nil
    var bluetoothRadioState: BluetoothRadioState = .unknown
    var hasSeenRemote = false
    var onBluetoothRadioStateChanged: ((BluetoothRadioState) -> Void)? = nil
    var onRemoteSeenChanged: ((Bool) -> Void)? = nil
    var isHelperAdminActionInProgress = false
    var onHelperAdminActionProgressChanged: ((Bool) -> Void)? = nil
    var onHelperAdminFailure: ((HIDHelperAdminOperation, Int32) -> Void)? = nil
    var opens = 0, closes = 0
    func start() { isRunning = true; onHIDConnectionChanged?(true) }
    func stop() { isRunning = false; onHIDConnectionChanged?(false) }
    func performHelperInstallAction(_ action: HIDHelperInstallAction) {}
    func repairHIDHelper() {}
    func startConnection() { onConnectionChanged?(true) }
    func stopConnection() { batteryLevel = nil; onBatteryChanged?(nil); onConnectionChanged?(false) }
    func openMicrophone() -> RemoteMicrophoneOpenResult { opens += 1; return .sent }
    func closeMicrophone(force: Bool) { closes += 1 }
}

enum ProviderLifecycleSelfTest {
    static func run() -> Bool {
        guard BLEBridge.cancellationRecoverySelfTest(), BLEBridge.voiceButtonBeforeNegotiationSelfTest(), BLEBridge.voiceNotificationDiagnosticsSelfTest(),
              ATVVAudioDeliverySelfTest.run(), ATVVVoiceSessionSelfTest.run(), ATVVGATTSelfTest.run(), ATVVSetupSelfTest.run(), BLELinkLifecycleSelfTest.run(),
              BLEBridge.voiceServiceInvalidationSelfTest(), BLEBridge.disconnectObserverSelfTest() else { return false }
        let fake = FakeRemoteProvider()
        let provider: any RemoteProvider = fake
        let microphone = RemoteMicrophoneController()
        microphone.schedule = { _, work in DispatchWorkItem(block: work) }
        microphone.open = { _ in provider.openMicrophone() }
        microphone.close = { _ in provider.closeMicrophone(force: true) }
        provider.onConnectionChanged = { connected in if !connected { microphone.disconnected(provider.id) } }
        provider.onBatteryChanged = { _ in }
        var edges: [RemoteButtonEdge] = []
        provider.onButtonEdge = { edges.append($0) }
        provider.start(); provider.startConnection()
        microphone.setEnabled(true)
        fake.batteryLevel = RemoteBatteryLevel(data: Data([73]))
        provider.onBatteryChanged?(fake.batteryLevel)
        provider.onButtonEdge?(RemoteButtonEdge(remote: provider.id, button: "03", down: true))
        provider.onButtonEdge?(RemoteButtonEdge(remote: provider.id, button: "03", down: false))
        guard edges.count == 2, provider.isRunning, provider.batteryLevel?.percent == 73, fake.opens == 0, fake.closes == 0 else { return false }
        microphone.setDemand(.active(1), source: provider.id)
        guard fake.opens == 1 else { return false }
        provider.stopConnection(); provider.stop()
        guard !provider.isRunning, provider.batteryLevel == nil, !microphone.isReceiving else { return false }
        provider.startConnection()
        guard provider.batteryLevel == nil else { return false }
        microphone.stop()
        print("[PROVIDER-TEST] fake lifecycle, consent/battery never open audio; no transports constructed")
        return true
    }
}
#endif
