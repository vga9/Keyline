// CoreBluetooth connection to one ATVV-capable voice remote. The decoded PCM
// sink is independent of the wireless transport.
//
// Link recovery is owned by BLELinkLifecycle. The ATVV service handshake and
// audio stream remain distinct from the lifetime of the physical connection.

import CoreBluetooth
import Foundation

final class BLEBridge: NSObject {
    let battery = RemoteBatteryMonitor()
    private let nameHint: String?
    private let peerCache: BLEPeerCache
    private let logTag: String
    private let resetSessionOnConnect: Bool
    private let pcmOutput: RemotePCMOutput

    /// Called whenever the bridge produces or stops producing audio (true = streaming).
    var onStreamingChanged: ((Bool, Int /* sampleRate */) -> Void)?
    var onAudioStarted: ((UInt8 /* reason */, Int /* sampleRate */) -> Void)?
    var onAudioStopped: ((UInt8 /* reason */) -> Void)?
    /// Legacy START_SEARCH wakes the demand policy; it is neither permission
    /// to open the mic nor a complete button gesture (ATVV v1.0 §4.5.1).
    var onSearchRequested: (() -> Void)?
    var onAudioFrame: (() -> Void)?
    var allowsAudio: () -> Bool = { true }
    var onMicrophoneOpenFailed: ((UInt16 /* code */) -> Void)?
    /// Called when the device connection state changes.
    var onConnectionChanged: ((Bool) -> Void)?
    /// G9 control edges that cannot be delivered through the negotiated stream path.
    var onVoiceButtonBeforeNegotiation: ((Bool) -> Void)?
    var onVoiceTransportLost: (() -> Void)?
    var onAudioPathInterrupted: (() -> Void)?
    /// Audio level meter update; arg is dBFS in [-60, 0].
    var onLevel: ((Double, Int /* peak */) -> Void)?
    /// Read-only radio availability and remote-history presentation signals.
    var onRadioStateChanged: ((BluetoothRadioState) -> Void)?
    var onRemoteSeenChanged: ((Bool) -> Void)?
    private(set) var radioState: BluetoothRadioState = .unknown
    private(set) var hasSeenRemote: Bool = false

    private lazy var central = CBCentralManager(delegate: self, queue: .main)
    private var renewCentralWhenPoweredOn = false
    private var isStarted = false
    private var peripheral: CBPeripheral?
    private var setup = ATVVSetup()
    private var voiceGATT: ATVVGATT?
    private var voiceSetupTimeout: DispatchWorkItem?
    private var batteryDiscoveryRequested = false
    private var linkTraceAttempt: UInt64?
    private var traceSink: ((String) -> Void)?

    private var recoveredVoiceSetupPeers = Set<UUID>()
    var isAudioReady: Bool {
        link.isConnected && voiceGATT?.ready == true
            && (!resetSessionOnConnect || hasResetSessionForConnection)
    }
    private var link = BLELinkLifecycle()
    private var retryWork: DispatchWorkItem?
    private var connectTimeout: DispatchWorkItem?
    // Transport effects are injectable without constructing a CBCentralManager.
    private struct CancellationEffects {
        var isCurrent: () -> Bool
        var cancel: () -> Void
        var scan: () -> Void
        var retireSource: () -> Void
        var createSource: () -> Void
    }
    private var scheduleCancellation: (TimeInterval, @escaping () -> Void) -> DispatchWorkItem = { delay, action in
        let work = DispatchWorkItem(block: action)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        return work
    }
    private var cancellationGeneration: UInt64 = 0
    private var cancellationWait: (id: UUID, ticket: UInt64, work: DispatchWorkItem)?
    private struct PendingCancellation {
        let deadline: TimeInterval
        let effects: CancellationEffects
    }
    // A new candidate suspends the timer, not each peer's original deadline.
    private var pendingCancellations: [UUID: PendingCancellation] = [:]
    private var cancellationClock = { ProcessInfo.processInfo.systemUptime }
    private var scanAfterSourceReplacement = false

    private func cancelCancellationWatchdog() {
        cancellationGeneration &+= 1
        cancellationWait?.work.cancel()
        cancellationWait = nil
    }

    /// Polls for the remote while scanning. A remote that macOS has already
    /// reconnected as HID stops advertising, so the scan alone never sees it.
    private var connectedPeripheralPoll: Timer?

    private lazy var voice = ATVVVoiceSession(
        send: { [weak self] in self?.writeCommand($0) == true },
        allowsKeepAlive: { [weak self] in self?.allowsAudio() == true },
        emit: { [weak self] in self?.audio.consume($0) }
    )
    private lazy var audio = ATVVAudioDelivery(
        sink: pcmOutput, logTag: logTag,
        permitted: { [weak self] in self?.allowsAudio() == true },
        publish: { [weak self] in self?.publishAudio($0) }
    )
    private var hasResetSessionForConnection = false

    init(
        nameHint: String?,
        savedUUIDFilename: String,
        logTag: String,
        resetSessionOnConnect: Bool,
        pcmOutput: RemotePCMOutput
    ) {
        self.nameHint = nameHint
        let cache = BLEPeerCache(filename: savedUUIDFilename)
        self.peerCache = cache
        self.hasSeenRemote = cache.load() != nil
        self.logTag = logTag
        self.resetSessionOnConnect = resetSessionOnConnect
        self.pcmOutput = pcmOutput
        super.init()
    }

    private func markRemoteSeen() {
        guard !hasSeenRemote else { return }
        hasSeenRemote = true
        onRemoteSeenChanged?(true)
    }

    private static func radioState(for state: CBManagerState) -> BluetoothRadioState {
        switch state {
        case .poweredOn: .poweredOn
        case .poweredOff: .poweredOff
        case .unsupported: .unsupported
        default: .unknown
        }
    }

    private func updateRadioState(_ state: CBManagerState) {
        let mapped = Self.radioState(for: state)
        guard mapped != radioState else { return }
        radioState = mapped
        onRadioStateChanged?(mapped)
    }

    func start() {
        isStarted = true
        if central.state == .poweredOn, !renewCentralWhenPoweredOn {
            activatePoweredSource(lookup: findPeripheral, scan: scan)
        }
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        cancelCancellationWatchdog()
        scanAfterSourceReplacement = false
        recoveredVoiceSetupPeers.removeAll()
        let target = peripheral
        let wasConnected = link.isConnected
        let canUseRadio = central.state == .poweredOn
        if canUseRadio { voice.closeBeforeUnlink() }
        if canUseRadio {
            link.deactivate(cancelling: target?.identifier)
        } else {
            invalidateRadioSource()
        }
        if canUseRadio, central.isScanning { central.stopScan() }
        if canUseRadio, let target {
            trace("cancel-request reason=stop")
            central.cancelPeripheralConnection(target)
        }
        releaseConnection(reason: 0xFD, announce: wasConnected)
    }

    @discardableResult
    func openMicrophone() -> RemoteMicrophoneOpenResult {
        let result = voice.open(ready: isAudioReady)
        if result == .sent {
            audio.discardPendingSyncs()
            print("[\(logTag)] TX micOpen requested by audio demand")
        }
        return result
    }

    func closeMicrophone(force: Bool = false) {
        if force && !voice.streaming { onLevel?(-120, 0) }
        if voice.close(force: force) { print("[\(logTag)] TX micClose requested by audio lifecycle") }
    }

    private func findPeripheral() {
        guard isStarted, central.state == .poweredOn, link.phase == .lookingUp else { return }
        let radio = central
        let cache = peerCache
        let hint = nameHint
        switch link.lookup(
            live: { radio.retrieveConnectedPeripherals(withServices: [ATVVGATT.serviceUUID]) },
            saved: cache.load,
            retrieve: { radio.retrievePeripherals(withIdentifiers: [$0]).first },
            id: { $0.identifier }, matches: { Self.matches($0.name, hint: hint) }
        ) {
        case .live(let candidate): requestConnection(to: candidate, origin: .system)
        case .remembered(let candidate): requestConnection(to: candidate, origin: .remembered, timeout: 4)
        case .scan: scan()
        }
    }

    private func connectedCandidate() -> CBPeripheral? {
        let visible = central.retrieveConnectedPeripherals(withServices: [ATVVGATT.serviceUUID])
        return link.systemCandidate(visible, id: { $0.identifier }, matches: matches)
    }

    private func scan() {
        guard isStarted, central.state == .poweredOn, link.phase == .scanning else { return }
        resumeCancellationWatchdog()
        if !central.isScanning {
            central.scanForPeripherals(withServices: nil,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        }
        guard connectedPeripheralPoll == nil else { return }
        connectedPeripheralPoll = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            guard let self, self.isStarted, self.central.state == .poweredOn, self.link.phase == .scanning,
                  let candidate = self.connectedCandidate() else { return }
            self.requestConnection(to: candidate, origin: .systemPoll)
        }
    }

    private func stopConnectedPeripheralPoll() {
        connectedPeripheralPoll?.invalidate()
        connectedPeripheralPoll = nil
    }

    private enum ConnectionOrigin { case system, remembered, systemPoll, scan }

    private func requestConnection(to target: CBPeripheral, origin: ConnectionOrigin, timeout: TimeInterval = 8) {
        guard isStarted, central.state == .poweredOn, matches(target),
              let ticket = selectConnection(target.identifier) else { return }
        markRemoteSeen()
        stopConnectedPeripheralPoll()
        if central.isScanning { central.stopScan() }
        peripheral = target
        target.delegate = self
        linkTraceAttempt = ticket
        trace("connect-request origin=\(origin) timeoutSeconds=\(timeout)")
        central.connect(target, options: nil)
        print("[\(logTag)] 正在连接遥控器")

        let source = central
        let work = DispatchWorkItem { [weak self, weak source, weak target] in
            guard let self, let source, let target, self.central === source, source.state == .poweredOn,
                  self.peripheral === target else { return }
            withExtendedLifetime(target) {
                self.connectionAttemptExpired(target.identifier, ticket: ticket, effects: self.cancellationEffects(for: target))
            }
        }
        connectTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
    }

    private func cancellationEffects(for target: CBPeripheral) -> CancellationEffects {
        let source = central
        return CancellationEffects(
            isCurrent: { [weak self, weak source] in
                guard let self, let source else { return false }
                return self.central === source && source.state == .poweredOn
            },
            cancel: { [weak source, weak target] in
                if let source, let target { source.cancelPeripheralConnection(target) }
            },
            scan: { [weak self] in self?.scan() },
            retireSource: { [weak source] in
                source?.delegate = nil
                if source?.isScanning == true { source?.stopScan() }
            },
            createSource: { [weak self] in
                guard let self else { return }
                self.central = CBCentralManager(delegate: self, queue: .main)
            }
        )
    }

    private func selectConnection(_ id: UUID) -> UInt64? {
        guard let ticket = link.selected(id) else { return nil }
        cancelCancellationWatchdog()
        return ticket
    }

    private func connectionAttemptExpired(_ id: UUID, ticket: UInt64, effects: CancellationEffects) {
        guard isStarted, effects.isCurrent(), link.attemptExpired(id, ticket: ticket) else { return }
        registerCancellation(id, effects: effects)
        trace("cancel-request reason=connect-timeout")
        // Clear the old peripheral before asking CoreBluetooth to cancel: even a
        // reentrant acknowledgement must be classified as that cancellation.
        releaseConnection(reason: 0xFC, announce: false)
        // Observer reentrancy may stop or replace this source. Cancellation is
        // still cleanup when stopped, but must never target a different source.
        guard effects.isCurrent(), link.awaitsCancellation(of: id) else { return }
        effects.cancel()
        resumeCancellationWatchdog()
        if isStarted, effects.isCurrent(), link.phase == .scanning { effects.scan() }
    }

    private func registerCancellation(_ id: UUID, effects: CancellationEffects) {
        pendingCancellations[id] = PendingCancellation(deadline: cancellationClock() + 5, effects: effects)
    }

    private func resumeCancellationWatchdog() {
        guard isStarted, cancellationWait == nil, link.phase == .scanning,
              let (id, pending) = pendingCancellations.min(by: { $0.value.deadline < $1.value.deadline }),
              link.awaitsCancellation(of: id), pending.effects.isCurrent() else { return }
        let effects = pending.effects
        let ticket = cancellationGeneration
        let delay = max(0, pending.deadline - cancellationClock())
        let work = scheduleCancellation(delay) { [weak self] in
            guard let self, self.isStarted, effects.isCurrent(),
                  self.cancellationWait?.ticket == ticket,
                  self.cancellationGeneration == ticket,
                  self.link.phase == .scanning, self.link.awaitsCancellation(of: id) else { return }
            // Keep the timer registered through synchronous observers, so
            // an ACK for another peer cannot rearm the expired timer.
            self.releaseConnection(reason: 0xFC, announce: false)
            guard self.isStarted, effects.isCurrent(), self.cancellationGeneration == ticket,
                  self.link.phase == .scanning, self.link.awaitsCancellation(of: id),
                  self.pendingCancellations[id] != nil else { return }
            self.cancelCancellationWatchdog()
            self.trace("cancel-ack-timeout action=replace-source resume=scan", current: false)
            effects.retireSource()
            _ = self.link.radioUnavailable()
            self.pendingCancellations.removeAll()
            self.renewCentralWhenPoweredOn = false
            self.scanAfterSourceReplacement = true
            effects.createSource()
        }
        cancellationWait = (id, ticket, work)
        trace("cancel-ack-wait timeoutSeconds=\(delay)", current: false)
    }

    /// A replacement must wait for a genuinely observed candidate (scan or
    /// existing connected-peer poll), not immediately retry a cached UUID.
    private func activatePoweredSource(lookup: () -> Void, scan: () -> Void) {
        guard isStarted, link.activate() else { return }
        if scanAfterSourceReplacement {
            scanAfterSourceReplacement = false
            link.noCandidate()
            scan()
        } else {
            lookup()
        }
    }

    private func releaseConnection(reason: UInt8, announce: Bool) {
        connectTimeout?.cancel(); connectTimeout = nil
        retryWork?.cancel(); retryWork = nil
        stopConnectedPeripheralPoll()
        peripheral?.delegate = nil
        peripheral = nil
        linkTraceAttempt = nil
        batteryDiscoveryRequested = false
        let endedRate = clearVoiceTransport(reason: reason)
        // These callbacks can query the transport synchronously. Publish only
        // after the whole link and its audio state have been torn down.
        battery.reset()
        if announce { onConnectionChanged?(false) }
        if let endedRate { audio.notifyEnd(reason: reason, rate: endedRate) }
    }

    private func clearVoiceTransport(reason: UInt8, excluding services: [CBService] = []) -> Int? {
        voiceSetupTimeout?.cancel()
        voiceSetupTimeout = nil
        setup.clear(excluding: services)
        voiceGATT = nil
        hasResetSessionForConnection = false
        let rate = voice.unbind()
        audio.retire(reason: reason, hadStream: rate != nil)
        return rate
    }

    /// The attempt is local to this bridge. Never stringify SDK objects,
    /// device identifiers, or NSError messages/userInfo in these records.
    private func trace(_ event: @autoclosure () -> String, current: Bool = true) {
        func line() -> String {
            let attempt = current ? linkTraceAttempt : nil
            return "[\(logTag)-GATT] attempt=\(attempt.map(String.init) ?? "-") \(event())"
        }
        if let traceSink { traceSink(line()) }
        else { Log.detail(line()) }
    }

    private static func traceError(_ error: Error?) -> String {
        guard let error = error as NSError? else { return "none" }
        let domain: String
        switch error.domain {
        case CBError.errorDomain: domain = "corebluetooth"
        case CBATTError.errorDomain: domain = "att"
        default: domain = "other"
        }
        return "\(domain):\(error.code)"
    }

    private func matches(_ candidate: CBPeripheral) -> Bool {
        Self.matches(candidate.name, hint: nameHint)
    }

    private static func matches(_ name: String?, hint: String?) -> Bool {
        guard let hint else { return true }
        return name?.localizedCaseInsensitiveContains(hint) == true
    }

    @discardableResult
    private func writeCommand(_ data: Data) -> Bool {
        guard link.isConnected, let peripheral, let gatt = voiceGATT else { return false }
        peripheral.writeValue(data, for: gatt.command, type: gatt.writeType)
        return true
    }

    private func publishAudio(_ output: ATVVAudioDelivery.Output) {
        switch output {
        case let .stream(active, rate): onStreamingChanged?(active, rate)
        case let .began(reason, rate): onAudioStarted?(reason, rate)
        case let .ended(reason): onAudioStopped?(reason)
        case .demand: onSearchRequested?()
        case let .openFailed(code): onMicrophoneOpenFailed?(code)
        case .frame: onAudioFrame?()
        case let .level(db, peak): onLevel?(db, peak)
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEBridge: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard self.central === central else { return }
        trace("radio-state state=\(central.state.rawValue)")
        updateRadioState(central.state)
        if central.state == .poweredOn {
            if renewCentralWhenPoweredOn {
                // A new delegate source distinguishes callbacks across radio
                // epochs even if the peripheral UUID or object is reused.
                renewCentralWhenPoweredOn = false
                trace("radio-replace")
                central.delegate = nil
                self.central = CBCentralManager(delegate: self, queue: .main)
                return
            }
            activatePoweredSource(lookup: findPeripheral, scan: scan)
            return
        }
        let hadLink = link.isConnected
        let wasActive = link.phase != .inactive
        invalidateRadioSource()
        if wasActive { releaseConnection(reason: 0xFC, announce: hadLink) }
    }

    private func invalidateRadioSource() {
        cancelCancellationWatchdog()
        pendingCancellations.removeAll()
        // Keep the no-cached-retry gate through the replacement manager's
        // initial unknown/resetting/off states, until it can actually scan.
        if !scanAfterSourceReplacement { recoveredVoiceSetupPeers.removeAll() }
        if link.radioUnavailable() { renewCentralWhenPoweredOn = true }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        guard self.central === central, central.state == .poweredOn, matches(peripheral),
              let candidate = link.scanCandidate(peripheral, id: { $0.identifier }, systemConnected: connectedCandidate)
        else { return }
        requestConnection(to: candidate, origin: .scan)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard self.central === central, isStarted, central.state == .poweredOn, self.peripheral === peripheral,
              link.connected(peripheral.identifier) else {
            trace("connect-result outcome=ignored", current: false)
            return
        }
        cancelCancellationWatchdog()
        trace("connect-result outcome=connected")
        connectTimeout?.cancel(); connectTimeout = nil
        peerCache.remember(peripheral.identifier)
        onConnectionChanged?(true)
        guard link.isConnected, self.peripheral === peripheral else { return }
        discoverServices(on: peripheral, voice: true, battery: true)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard self.central === central else {
            trace("connect-failed scope=stale-radio", current: false)
            return
        }
        connectionEnded(peripheral, reason: "connect-failed", error: error)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard self.central === central else {
            trace("disconnect scope=stale-radio", current: false)
            return
        }
        connectionEnded(peripheral, reason: "disconnect", error: error)
    }

    private func connectionEnded(_ target: CBPeripheral, reason: String, error: Error?) {
        let current = peripheral === target
        let cancelling = link.awaitsCancellation(of: target.identifier)
        let effect = classifyConnectionEnd(target.identifier, isCurrentObject: current)
        let disposition: String
        switch effect {
        case .ignore: disposition = "none"
        case .lookup: disposition = "lookup"
        case .refreshScan: disposition = "refresh-scan"
        case .unbind(.scan): disposition = "unbind-scan"
        case .unbind(.retry): disposition = "unbind-retry"
        }
        let scope = current ? "active" : (cancelling ? "cancel-ack" : "stale")
        trace("\(reason) scope=\(scope) error=\(Self.traceError(error)) action=\(disposition)", current: current)
        switch effect {
        case .ignore: return
        case .lookup: findPeripheral()
        case .refreshScan:
            if central.state == .poweredOn, central.isScanning { central.stopScan() }
            scan()
        case .unbind(let recovery):
            // A current failed attempt also clears provider-side pending audio.
            releaseConnection(reason: 0xFC, announce: true)
            switch recovery {
            case .scan: scan()
            case .retry(let ticket): scheduleReconnect(ticket)
            }
        }
    }

    private func classifyConnectionEnd(_ id: UUID, isCurrentObject: Bool) -> BLELinkLifecycle.EndEffect {
        if !isCurrentObject, link.awaitsCancellation(of: id) {
            pendingCancellations.removeValue(forKey: id)
            if cancellationWait?.id == id { cancelCancellationWatchdog() }
        }
        return link.connectionEnded(id, isCurrentObject: isCurrentObject)
    }

    private func scheduleReconnect(_ ticket: UInt64) {
        guard isStarted, link.phase == .retrying(ticket) else { return }
        let source = central
        let work = DispatchWorkItem { [weak self, weak source] in
            guard let self, let source, self.isStarted, self.central === source,
                  source.state == .poweredOn, self.link.retryDue(ticket) else { return }
            self.retryWork = nil
            self.findPeripheral()
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }
}

// MARK: - CBPeripheralDelegate

extension BLEBridge: CBPeripheralDelegate {
    private func discoverServices(on target: CBPeripheral, voice: Bool, battery refreshBattery: Bool) {
        var requested = [CBUUID]()
        if refreshBattery {
            battery.beginSession(target)
            batteryDiscoveryRequested = true
            requested.append(RemoteBatteryMonitor.serviceUUID)
        }
        if voice {
            requested.append(ATVVGATT.serviceUUID)
            enterVoicePhase(.discovery)
        }
        if !requested.isEmpty {
            trace("services-request voice=\(voice) battery=\(refreshBattery)")
            target.discoverServices(requested)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard link.isConnected, self.peripheral === peripheral else {
            trace("services-result scope=unbound", current: false)
            return
        }
        guard error == nil, let services = peripheral.services else {
            // Service callbacks are not request-tagged; the voice deadline
            // handles loss without mistaking a BAS-only error for voice loss.
            let code = Self.traceError(error)
            trace("services-result phase=\(setup.phase) error=\(code)")
            print("[\(logTag)] 服务发现失败: \(code)")
            return
        }
        trace("services-result phase=\(setup.phase) voiceCount=\(services.filter { $0.uuid == ATVVGATT.serviceUUID }.count)")
        if batteryDiscoveryRequested {
            // A callback for voice discovery can contain cached (or not yet
            // available) BAS entries. Leave a pending BAS request intact.
            for service in services where battery.discover(on: service, peripheral: peripheral) {
                batteryDiscoveryRequested = false
            }
        }
        discoverNextVoiceService(on: peripheral, services: services)
    }

    private func discoverNextVoiceService(on peripheral: CBPeripheral, services: [CBService]) {
        guard link.isConnected, self.peripheral === peripheral,
              let service = setup.pickService(from: services) else { return }
        trace("characteristics-request service=voice")
        peripheral.discoverCharacteristics(ATVVGATT.characteristicUUIDs, for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard link.isConnected, self.peripheral === peripheral else {
            trace("characteristics-result scope=unbound", current: false)
            return
        }
        if battery.discoveredCharacteristics(on: service, peripheral: peripheral, error: error) { return }
        guard setup.candidate === service else {
            if service.uuid == ATVVGATT.serviceUUID { trace("characteristics-result scope=stale-service") }
            return
        }
        let characteristics = service.characteristics
        guard error == nil, let characteristics,
              let gatt = ATVVGATT(service: service, characteristics: characteristics) else {
            trace("characteristics-result outcome=rejected layout=\(ATVVGATT.diagnosticLayout(characteristics ?? [])) error=\(Self.traceError(error))")
            setup.reject(service)
            discoverNextVoiceService(on: peripheral, services: peripheral.services ?? [])
            return
        }
        trace("characteristics-result outcome=bound")
        startVoiceSubscriptions(gatt) { peripheral.setNotifyValue(true, for: $0) }
        negotiateVoiceCapabilities()
    }

    private func startVoiceSubscriptions(_ gatt: ATVVGATT, request: (CBCharacteristic) -> Void) {
        voiceGATT = gatt
        enterVoicePhase(.subscriptions)
        for endpoint in gatt.subscriptions {
            if endpoint.isNotifying {
                _ = recordVoiceSubscription(endpoint, notifying: true, error: nil, cached: true)
            } else {
                trace("notify-request endpoint=\(gatt.diagnosticRole(of: endpoint))")
                request(endpoint)
            }
        }
    }

    private func recordVoiceSubscription(_ endpoint: CBCharacteristic, notifying: Bool, error: Error?,
                                         cached: Bool = false) -> ATVVGATT.Subscription? {
        let enabled = error == nil && notifying
        let result = voiceGATT?.subscriptionChanged(endpoint, enabled: enabled)
        trace("notify-result endpoint=\(voiceGATT?.diagnosticRole(of: endpoint) ?? "unbound") notifying=\(notifying) enabled=\(enabled) source=\(cached ? "cached" : "callback") error=\(Self.traceError(error)) outcome=\(result.map { String(describing: $0) } ?? "unbound")")
        return result
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard link.isConnected, self.peripheral === peripheral else {
            trace("notify-result scope=unbound-link", current: false)
            return
        }
        guard let result = recordVoiceSubscription(characteristic, notifying: characteristic.isNotifying, error: error) else { return }
        switch result {
        case .ignored: return
        case .audioLost:
            if voiceGATT?.negotiated == true { restoreAudioSubscription(characteristic, on: peripheral) }
            else { failVoiceSetup(on: peripheral, reason: "audio notification lost during setup") }
        case .controlLost:
            recycleVoiceLink(peripheral, reason: "control-lost")
        case .requiredFailed:
            failVoiceSetup(on: peripheral, reason: "required notification failed")
        case .changed:
            if setup.phase == .restoringAudio, voiceGATT?.ready == true { enterVoicePhase(.ready) }
            if let error { print("[\(logTag)] ATVV subscription error: \(Self.traceError(error))") }
            negotiateVoiceCapabilities()
        }
    }

    private func restoreAudioSubscription(_ endpoint: CBCharacteristic, on target: CBPeripheral) {
        voice.audioNotificationsLost()
        enterVoicePhase(.restoringAudio)
        onAudioPathInterrupted?()
        guard link.isConnected, peripheral === target, setup.phase == .restoringAudio,
              voiceGATT?.audio === endpoint else { return }
        trace("notify-request endpoint=audio source=restore")
        target.setNotifyValue(true, for: endpoint)
    }

    private func negotiateVoiceCapabilities(retryOf previous: Int? = nil) {
        guard let attempt = voiceGATT?.requestCapabilities(retryOf: previous),
              writeCommand(voice.capabilityQuery) else { return }
        trace("capabilities-request query=\(attempt)")
        print("[\(logTag)] TX getCapabilities attempt=\(attempt)")
        enterVoicePhase(.capabilities(attempt))
    }

    private func enterVoicePhase(_ phase: ATVVSetup.Phase) {
        voiceSetupTimeout?.cancel()
        voiceSetupTimeout = nil
        guard let deadline = setup.enter(phase), let timeout = phase.timeout else { return }
        let work = DispatchWorkItem { [weak self] in self?.expireVoiceSetup(deadline) }
        voiceSetupTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
    }

    private func expireVoiceSetup(_ deadline: ATVVSetup.Deadline) {
        guard link.isConnected, let target = peripheral, setup.consume(deadline) else {
            trace("setup-deadline phase=\(deadline.phase) outcome=ignored", current: false)
            return
        }
        trace("setup-deadline phase=\(deadline.phase) outcome=accepted")
        voiceSetupTimeout = nil
        switch deadline.phase {
        case .discovery:
            failVoiceSetup(on: target, reason: "service discovery timed out")
        case .subscriptions:
            switch recordVoiceSubscriptionDeadline() {
            case .requiredMissing: failVoiceSetup(on: target, reason: "required notification timed out")
            case .optionalFallback: negotiateVoiceCapabilities()
            default: break
            }
        case .capabilities(let attempt):
            guard voiceGATT?.acceptsCapabilities == true else { return }
            if attempt == 1 { negotiateVoiceCapabilities(retryOf: attempt) }
            else { failVoiceSetup(on: target, reason: "capabilities response timed out") }
        case .restoringAudio:
            failVoiceSetup(on: target, reason: "audio subscription could not be restored")
        case .idle, .ready, .failed: break
        }
    }

    private func recordVoiceSubscriptionDeadline() -> ATVVGATT.SubscriptionDeadline? {
        let before = voiceGATT?.diagnosticSubscriptionStatus ?? "unbound"
        let result = voiceGATT?.subscriptionsExpired()
        trace("subscription-deadline \(before) outcome=\(result.map { String(describing: $0) } ?? "unbound")")
        return result
    }

    private func failVoiceSetup(on target: CBPeripheral, reason: String) {
        if retireFailedVoiceSetup(for: target.identifier, reason: reason) { recycleVoiceLink(target, reason: "setup-failure") }
    }

    /// Returns whether the current link may be recycled for one bounded retry.
    private func retireFailedVoiceSetup(for peer: UUID, reason: String) -> Bool {
        let wasNegotiated = voiceGATT?.negotiated == true
        let retry = recoveredVoiceSetupPeers.insert(peer).inserted
        enterVoicePhase(.failed)
        let keptControl = voiceGATT?.terminate(keepingControl: !retry && !wasNegotiated) == true
        trace("setup-failed retry=\(retry) controlKept=\(keptControl) reason=\(reason)")
        print("[\(logTag)] ATVV setup failed: \(reason)")
        guard retry else {
            // No synthetic UP if physical UP can still arrive on this binding.
            if !wasNegotiated && !keptControl { onVoiceButtonBeforeNegotiation?(false) }
            return false
        }
        return true
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard link.isConnected, self.peripheral === peripheral else { return }
        let voiceMatched = invalidatedServices.contains { $0 === setup.candidate || $0 === voiceGATT?.service }
        trace("services-invalidated voiceListed=\(invalidatedServices.contains { $0.uuid == ATVVGATT.serviceUUID }) voiceMatched=\(voiceMatched) batteryListed=\(invalidatedServices.contains { $0.uuid == RemoteBatteryMonitor.serviceUUID })")
        let voiceInvalidated = invalidateVoiceBinding(invalidatedServices)
        let batteryInvalidated = invalidatedServices.contains { $0.uuid == RemoteBatteryMonitor.serviceUUID }
        guard link.isConnected, self.peripheral === peripheral else { return }
        discoverServices(on: peripheral, voice: voiceInvalidated, battery: batteryInvalidated)
    }

    @discardableResult
    private func invalidateVoiceBinding(_ services: [CBService]) -> Bool {
        guard services.contains(where: { $0 === setup.candidate || $0 === voiceGATT?.service }) else { return false }
        // ATVV is also the source of the G9 voice-key UP. If that path
        // vanishes, release any held output safely; leave HID and BAS alone.
        let reason: UInt8 = 0xFC
        let endingRate = clearVoiceTransport(reason: reason, excluding: services)
        onVoiceTransportLost?()
        if let endingRate { audio.notifyEnd(reason: reason, rate: endingRate) }
        return true
    }

    /// Cancel the app's GATT connection, not the independent system HID link.
    /// Use the link quarantine so old callbacks cannot target the new session.
    private func recycleVoiceLink(_ target: CBPeripheral, reason: String) {
        withExtendedLifetime(target) {
            recycleVoiceLink(target.identifier, reason: reason, effects: cancellationEffects(for: target), lookup: findPeripheral)
        }
    }

    private func recycleVoiceLink(_ id: UUID, reason: String, effects: CancellationEffects, lookup: () -> Void) {
        guard link.isConnected, isStarted, effects.isCurrent() else { return }
        trace("cancel-request reason=\(reason)")
        link.deactivate(cancelling: id)
        registerCancellation(id, effects: effects)
        releaseConnection(reason: 0xFC, announce: true)
        if effects.isCurrent(), link.awaitsCancellation(of: id) { effects.cancel() }
        guard isStarted, effects.isCurrent(), !renewCentralWhenPoweredOn, link.activate() else { return }
        lookup()
        // When the peer is quarantined, lookup falls through to scan. A
        // missing cancellation ACK must not strand that peer indefinitely.
        resumeCancellationWatchdog()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard link.isConnected, self.peripheral === peripheral else { return }
        if battery.received(characteristic, peripheral: peripheral, error: error) { return }
        guard error == nil, let data = characteristic.value else { return }
        receiveVoiceValue(data, from: characteristic)
    }

    private func receiveVoiceValue(_ data: Data, from characteristic: CBCharacteristic) {
        guard let route = voiceGATT?.route(characteristic) else { return }
        switch route {
        case .audio: voice.receiveAudio(data)
        case .control, .commandResponse: handleControl(data, route: route)
        }
    }

    private func handleControl(_ data: Data, route: ATVVGATT.Route) {
        let event = voice.controlMessage(data)
        if case .capabilities(let caps) = event {
            guard voiceGATT?.acceptsCapabilities == true else { return }
            do {
                try voice.acceptCapabilities(caps)
                voiceGATT?.capabilitiesAccepted()
                if let peer = peripheral?.identifier { recoveredVoiceSetupPeers.remove(peer) }
                enterVoicePhase(.ready)
                trace("capabilities-result outcome=ready")
                print("[\(logTag)] caps ok v\(caps.version) frame=\(caps.frameSize)")
                if resetSessionOnConnect && !hasResetSessionForConnection {
                    hasResetSessionForConnection = true
                    voice.resetRemoteStream()
                }
            } catch { print("[\(logTag)] caps error: \(error.localizedDescription)") }
            return
        }
        guard voiceGATT?.negotiated == true, !resetSessionOnConnect || hasResetSessionForConnection else {
            // The current control endpoint can report a physical gesture before
            // audio negotiation. Never treat command responses as keyboard input
            // here, or start the stream / demand policy just to emit an edge.
            guard route == .control else { return }
            switch event {
            case .audioStart(reason: 3, codec: _, streamID: _): onVoiceButtonBeforeNegotiation?(true)
            case .audioStop(reason: 2): onVoiceButtonBeforeNegotiation?(false)
            default: break
            }
            return
        }
        // G9's voice-key release can still arrive while audio is resubscribed.
        if case .audioSync = event { audio.synchronized() }
        voice.receiveControl(event, audioReady: isAudioReady)
    }
}

#if DEBUG
extension BLEBridge {
    static func voiceButtonBeforeNegotiationSelfTest() -> Bool {
        func check(_ passed: @autoclosure () -> Bool, _ detail: String) -> Bool {
            if passed() { return true }
            Swift.print("[BLE-KEY-TEST] FAIL: \(detail)")
            return false
        }
        func endpoint(_ uuid: CBUUID, _ properties: CBCharacteristicProperties) -> CBMutableCharacteristic {
            CBMutableCharacteristic(type: uuid, properties: properties, value: nil, permissions: [])
        }
        let service = CBMutableService(type: ATVVGATT.serviceUUID, primary: true)
        let control = endpoint(ATVVGATT.controlUUID, .notify)
        let audio = endpoint(ATVVGATT.audioUUID, .notify)
        let command = endpoint(ATVVGATT.commandUUID, [.writeWithoutResponse, .notify])
        let oldControl = endpoint(ATVVGATT.controlUUID, .notify)
        let controller = RemoteMicrophoneController()
        controller.schedule = { _, work in DispatchWorkItem(block: work) }
        var edges: [Bool] = []
        var audioEffects = 0
        controller.voiceButtons.onEdge = { _, down in edges.append(down) }
        controller.open = { _ in audioEffects += 1; return .sent }
        controller.close = { _ in audioEffects += 1 }
        let bridge = BLEBridge(nameHint: nil, savedUUIDFilename: "unused-fixture", logTag: "BLE-KEY-TEST",
            resetSessionOnConnect: true,
            pcmOutput: RemotePCMOutput(onStreamStart: { audioEffects += 1 }, receive: { _, _ in audioEffects += 1 }))
        bridge.allowsAudio = { false }
        bridge.onAudioStarted = { reason, _ in
            audioEffects += 1
            controller.audioStarted(.chromecast, reason: reason)
        }
        bridge.onAudioStopped = { reason in
            audioEffects += 1
            controller.audioStopped(.chromecast, reason: reason)
        }
        bridge.onVoiceTransportLost = { controller.disconnected(.chromecast) }
        bridge.onStreamingChanged = { _, _ in audioEffects += 1 }
        bridge.onVoiceButtonBeforeNegotiation = { controller.voiceButtonBeforeNegotiation(.chromecast, down: $0) }
        guard let binding = ATVVGATT(service: service, characteristics: [control, audio, command]) else { return false }
        bridge.voiceGATT = binding
        let down = Data([0x04, 3, 2, 7])
        let up = Data([0x00, 2])
        bridge.receiveVoiceValue(down, from: control)
        guard check(edges.isEmpty, "unsubscribed control must not emit a key") else { return false }
        _ = bridge.voiceGATT?.subscriptionChanged(control, enabled: true)
        _ = bridge.voiceGATT?.subscriptionChanged(command, enabled: true)
        bridge.receiveVoiceValue(down, from: oldControl)
        bridge.receiveVoiceValue(down, from: command)
        bridge.receiveVoiceValue(Data([0x04, 0, 2, 7]), from: control)
        guard check(edges.isEmpty, "old endpoint, command response and non-physical START must not emit a key") else { return false }
        bridge.receiveVoiceValue(down, from: control)
        bridge.receiveVoiceValue(down, from: control)
        bridge.receiveVoiceValue(Data([0x00, 0]), from: control)
        bridge.receiveVoiceValue(up, from: oldControl)
        bridge.receiveVoiceValue(up, from: command)
        guard edges == [true] else {
            Swift.print("[BLE-KEY-TEST] FAIL: subscribed physical DOWN was lost or released before audio negotiation; edges=\(edges)")
            return false
        }
        bridge.receiveVoiceValue(up, from: control)
        bridge.receiveVoiceValue(up, from: control)
        guard edges == [true, false], audioEffects == 0, !bridge.voice.streaming, !controller.isReceiving else {
            Swift.print("[BLE-KEY-TEST] FAIL: physical pair must neither duplicate nor start audio; edges=\(edges), audioEffects=\(audioEffects)")
            return false
        }

        // A hold can start before capabilities and finish in the existing
        // negotiated path, including a STOP with no intervening PCM or START.
        edges.removeAll()
        bridge.receiveVoiceValue(down, from: control)
        _ = bridge.voiceGATT?.subscriptionChanged(audio, enabled: true)
        guard check(bridge.voiceGATT?.requestCapabilities() == 1, "fixture capability request") else { return false }
        bridge.receiveVoiceValue(Data([0x0B, 1, 0, 3, 3, 0, 160]), from: control)
        guard check(bridge.voiceGATT?.negotiated == true && edges == [true], "negotiation must not consume the hold") else { return false }
        bridge.receiveVoiceValue(up, from: control)
        guard check(edges == [true, false] && audioEffects == 1 && !bridge.voice.streaming && !controller.isReceiving,
                    "negotiated STOP must release the pre-negotiation DOWN without starting audio") else { return false }

        // Only the new endpoint may affect a hold after service invalidation.
        bridge.voiceGATT = binding
        _ = bridge.voiceGATT?.subscriptionChanged(control, enabled: true)
        bridge.hasResetSessionForConnection = false
        edges.removeAll()
        audioEffects = 0
        bridge.receiveVoiceValue(down, from: control)
        guard check(bridge.invalidateVoiceBinding([service]) && edges == [true, false], "retiring the control route must balance its hold") else { return false }
        bridge.receiveVoiceValue(up, from: control)
        let replacement = CBMutableService(type: ATVVGATT.serviceUUID, primary: true)
        guard let newBinding = ATVVGATT(service: replacement, characteristics: [oldControl, audio, command]) else { return false }
        bridge.voiceGATT = newBinding
        _ = bridge.voiceGATT?.subscriptionChanged(oldControl, enabled: true)
        bridge.receiveVoiceValue(down, from: oldControl)
        bridge.receiveVoiceValue(up, from: control)
        guard check(edges == [true, false, true], "late UP on old endpoint must not release new hold") else { return false }
        bridge.receiveVoiceValue(up, from: oldControl)
        guard check(edges == [true, false, true, false] && audioEffects == 0, "replacement route emits only its own physical pair") else { return false }
        // Exhaust both capability attempts on the still-subscribed endpoint.
        // Audio setup failure must not synthesize UP or disable the next key pair.
        let peer = UUID()
        bridge.recoveredVoiceSetupPeers.insert(peer)
        edges.removeAll()
        _ = bridge.voiceGATT?.subscriptionChanged(command, enabled: true)
        _ = bridge.voiceGATT?.subscriptionChanged(audio, enabled: true)
        guard check(bridge.voiceGATT?.requestCapabilities() == 1 &&
                    bridge.voiceGATT?.requestCapabilities(retryOf: 1) == 2, "fixture exhausts capability requests") else { return false }
        bridge.receiveVoiceValue(down, from: oldControl)
        guard check(!bridge.retireFailedVoiceSetup(for: peer, reason: "fixture retry exhausted") &&
                    edges == [true], "terminal audio failure must preserve the held physical key on the subscribed control endpoint") else { return false }
        bridge.receiveVoiceValue(up, from: control)
        bridge.receiveVoiceValue(up, from: command)
        bridge.receiveVoiceValue(Data([0x00, 0]), from: oldControl)
        guard check(edges == [true], "stale endpoint, command reply and non-physical STOP must not release the held key") else { return false }
        bridge.receiveVoiceValue(up, from: oldControl)
        bridge.receiveVoiceValue(Data([0x0B, 1, 0, 3, 3, 0, 160]), from: oldControl)
        bridge.receiveVoiceValue(down, from: oldControl)
        bridge.receiveVoiceValue(up, from: oldControl)
        guard check(edges == [true, false, true, false] && !controller.voiceButtons.isHeld(.chromecast) &&
                    audioEffects == 0 && !bridge.isAudioReady && bridge.voiceGATT?.route(audio) == nil &&
                    bridge.voiceGATT?.negotiated == false && bridge.voiceGATT?.requestCapabilities() == nil,
                    "degraded route keeps repeated physical pairs without reopening audio") else { return false }
        bridge.receiveVoiceValue(down, from: oldControl)
        guard check(bridge.invalidateVoiceBinding([replacement]) && edges == [true, false, true, false, true, false],
                    "losing the retained control binding still balances the held key") else { return false }
        Swift.print("[BLE-KEY-TEST] pre-negotiation edges, duplicate/reply rejection, negotiated STOP, retired endpoints and audio setup failure; no Bluetooth")
        return true
    }

    static func voiceNotificationDiagnosticsSelfTest() -> Bool {
        guard voiceNotificationDiagnosticsFixture(controlFirst: false),
              voiceNotificationDiagnosticsFixture(controlFirst: true) else { return false }
        Swift.print("[G9-DIAG-TEST] AUDIO-first / CONTROL-first notification fixtures and unbound deadline rejection pass; no radio/delegate replay")
        return true
    }

    private static func voiceNotificationDiagnosticsFixture(controlFirst: Bool) -> Bool {
        let bridge = BLEBridge(nameHint: nil, savedUUIDFilename: "unused-fixture", logTag: "G9-DIAG-TEST",
                               resetSessionOnConnect: true, pcmOutput: RemotePCMOutput { _, _ in })
        let peer = UUID()
        guard bridge.link.activate(), let attempt = bridge.link.selected(peer), bridge.link.connected(peer) else { return false }
        bridge.linkTraceAttempt = attempt
        let service = CBMutableService(type: ATVVGATT.serviceUUID, primary: true)
        let control = CBMutableCharacteristic(type: ATVVGATT.controlUUID, properties: .notify, value: nil, permissions: [])
        let oldControl = CBMutableCharacteristic(type: ATVVGATT.controlUUID, properties: .notify, value: nil, permissions: [])
        let audio = CBMutableCharacteristic(type: ATVVGATT.audioUUID, properties: .notify, value: nil, permissions: [])
        let command = CBMutableCharacteristic(type: ATVVGATT.commandUUID, properties: [.write, .notify], value: nil, permissions: [])
        guard let gatt = ATVVGATT(service: service, characteristics: [control, audio, command]) else { return false }
        let privateText = "DO-NOT-LOG-THIS"
        let injectedError = NSError(domain: privateText, code: 7, userInfo: [NSLocalizedDescriptionKey: privateText])
        var traces = [String](), requests = [CBCharacteristic]()
        bridge.traceSink = { traces.append($0) }
        guard let earlierDeadline = bridge.setup.enter(.discovery) else { return false }
        bridge.startVoiceSubscriptions(gatt) { requests.append($0) }
        defer { _ = bridge.clearVoiceTransport(reason: 0xFC) }

        func controlACK() -> Bool { bridge.recordVoiceSubscription(control, notifying: true, error: nil) == .changed }
        func audioFailure() -> Bool { bridge.recordVoiceSubscription(audio, notifying: true, error: injectedError) == .changed }
        guard requests.elementsEqual([audio, control, command], by: { $0 === $1 }),
              (controlFirst ? controlACK() : audioFailure()),
              bridge.recordVoiceSubscription(oldControl, notifying: true, error: nil) == .ignored,
              (controlFirst ? audioFailure() : controlACK()),
              bridge.recordVoiceSubscriptionDeadline() == .requiredMissing,
              bridge.voiceGATT?.route(control) == .control, !bridge.isAudioReady else {
            Swift.print("[G9-DIAG-TEST] FAIL: unexpected notification state with controlFirst=\(controlFirst)")
            return false
        }

        // This reaches the production timer entry, but there is no bound
        // CBPeripheral; it proves unbound rejection, not delegate delivery or
        // radio recovery. ATVVSetupSelfTest separately exercises generation checks.
        guard let pending = bridge.voiceSetupTimeout else { return false }
        bridge.expireVoiceSetup(earlierDeadline)
        guard bridge.setup.phase == .subscriptions, bridge.voiceSetupTimeout === pending, !pending.isCancelled,
              bridge.voiceGATT?.route(control) == .control,
              traces.last?.contains("attempt=- setup-deadline phase=discovery outcome=ignored") == true else {
            Swift.print("[G9-DIAG-TEST] FAIL: unbound timeout consumed or misattributed during subscriptions")
            return false
        }
        bridge.recoveredVoiceSetupPeers.insert(peer)
        guard !bridge.retireFailedVoiceSetup(for: peer, reason: "required notification timed out"),
              bridge.voiceGATT?.route(control) == .control, bridge.voiceGATT?.route(oldControl) == nil,
              bridge.recordVoiceSubscription(audio, notifying: true, error: nil) == .ignored else {
            Swift.print("[G9-DIAG-TEST] FAIL: exhausted recovery must retain only valid control")
            return false
        }
        let audioError = "notify-result endpoint=audio notifying=true enabled=false source=callback error=other:7 outcome=changed"
        let acceptedControl = "notify-result endpoint=control notifying=true enabled=true source=callback error=none outcome=changed"
        let lateAudio = "notify-result endpoint=audio notifying=true enabled=true source=callback error=none outcome=ignored"
        let exhausted = "setup-failed retry=false controlKept=true reason=required notification timed out"
        let required = ["notify-request endpoint=audio", "notify-request endpoint=control", "notify-request endpoint=command",
                        "notify-result endpoint=unbound notifying=true enabled=true source=callback error=none outcome=ignored",
                        "subscription-deadline missingRequired=audio commandPending=true outcome=requiredMissing"]
        func index(of event: String) -> Int? { traces.firstIndex { $0.contains("attempt=\(attempt) \(event)") } }
        guard required.allSatisfy({ index(of: $0) != nil }),
              let controlIndex = index(of: acceptedControl), let errorIndex = index(of: audioError),
              let exhaustedIndex = index(of: exhausted), let lateIndex = index(of: lateAudio),
              (controlFirst ? controlIndex < errorIndex : errorIndex < controlIndex),
              max(controlIndex, errorIndex) < exhaustedIndex, exhaustedIndex < lateIndex,
              !traces.contains(where: { $0.contains(privateText) || $0.contains(peer.uuidString) }) else {
            Swift.print("[G9-DIAG-TEST] FAIL: missing, out-of-order or nonredacted trace with controlFirst=\(controlFirst)")
            return false
        }
        return true
    }

    static func voiceServiceInvalidationSelfTest() -> Bool {
        let bridge = BLEBridge(nameHint: nil, savedUUIDFilename: "unused-fixture", logTag: "BLE-GATT-TEST",
                               resetSessionOnConnect: true, pcmOutput: RemotePCMOutput { _, _ in })
        let id = UUID()
        guard bridge.link.activate(), bridge.link.selected(id) != nil, bridge.link.connected(id) else { return false }
        let service = CBMutableService(type: ATVVGATT.serviceUUID, primary: true)
        let battery = CBMutableService(type: RemoteBatteryMonitor.serviceUUID, primary: true)
        bridge.batteryDiscoveryRequested = true
        bridge.enterVoicePhase(.discovery)
        guard bridge.setup.pickService(from: [service]) === service else { return false }
        bridge.voice.receiveControl(.audioStart(reason: 0, codec: .adpcm16k, streamID: 0), audioReady: true)
        guard let pendingSetup = bridge.voiceSetupTimeout else { return false }
        var events = [String]()
        bridge.onVoiceTransportLost = { events.append("voice") }
        bridge.onConnectionChanged = { _ in events.append("link") }
        bridge.onStreamingChanged = { active, rate in if !active && rate == 16_000 { events.append("stream") } }
        guard !bridge.invalidateVoiceBinding([battery]), !pendingSetup.isCancelled,
              bridge.invalidateVoiceBinding([service]), pendingSetup.isCancelled,
              bridge.batteryDiscoveryRequested, bridge.link.isConnected,
              bridge.voice.codec == nil, bridge.setup.phase == .idle,
              !bridge.invalidateVoiceBinding([service]), events == ["voice", "stream"] else {
            Swift.print("[BLE-GATT-TEST] FAIL: voice-only invalidation must leave link and BAS alone")
            return false
        }
        Swift.print("[BLE-GATT-TEST] voice-only invalidation clears the stream, not the link or BAS")
        return true
    }

    private static func cancellationWatchdogBoundariesSelfTest() -> Bool {
        func fixture() -> BLEBridge {
            let bridge = BLEBridge(nameHint: nil, savedUUIDFilename: "unused-fixture", logTag: "BLE-CANCEL-TEST",
                                   resetSessionOnConnect: true, pcmOutput: RemotePCMOutput { _, _ in })
            bridge.isStarted = true
            bridge.traceSink = { _ in }
            return bridge
        }
        for scenario in ["ack", "stopped", "radio-off", "old-source", "new-generation", "new-candidate", "duplicate-timeout"] {
            let bridge = fixture(), id = UUID()
            var queued = [() -> Void](), tasks = [DispatchWorkItem]()
            bridge.scheduleCancellation = { _, action in
                queued.append(action)
                let work = DispatchWorkItem(block: action)
                tasks.append(work)
                return work
            }
            var current = true, replacements = 0
            let effects = CancellationEffects(isCurrent: { current }, cancel: {}, scan: {},
                                              retireSource: { current = false }, createSource: { replacements += 1 })
            guard bridge.link.activate(), let ticket = bridge.link.selected(id) else { return false }
            bridge.connectionAttemptExpired(id, ticket: ticket, effects: effects)
            guard queued.count == 1, !tasks[0].isCancelled else { return false }
            guard bridge.classifyConnectionEnd(UUID(), isCurrentObject: false) == .ignore,
                  !tasks[0].isCancelled, bridge.cancellationWait != nil else { return false }
            switch scenario {
            case "ack":
                guard bridge.classifyConnectionEnd(id, isCurrentObject: false) == .refreshScan,
                      tasks[0].isCancelled, bridge.cancellationWait == nil, bridge.link.canSelect(id) else { return false }
            case "stopped":
                // stop's entry fence is independently sufficient, even if cancelled work executes.
                bridge.isStarted = false
                bridge.cancelCancellationWatchdog()
                guard tasks[0].isCancelled else { return false }
            case "radio-off":
                bridge.invalidateRadioSource()
                guard tasks[0].isCancelled, bridge.link.phase == .inactive else { return false }
            case "old-source": current = false
            case "new-candidate":
                let candidate = UUID()
                guard bridge.selectConnection(candidate) != nil, tasks[0].isCancelled else { return false }
                queued[0]()
                guard replacements == 0, bridge.link.pendingCancellationID == id && !bridge.pendingCancellations.isEmpty,
                      bridge.classifyConnectionEnd(candidate, isCurrentObject: true) == .unbind(.scan) else { return false }
                bridge.resumeCancellationWatchdog()
                guard queued.count == 2, !tasks[1].isCancelled else { return false }
            case "new-generation":
                // Real wait registration replaces the ticket; deliberately run the old raw action.
                bridge.cancelCancellationWatchdog()
                bridge.resumeCancellationWatchdog()
                guard queued.count == 2, tasks[0].isCancelled, !tasks[1].isCancelled else { return false }
            default:
                bridge.connectionAttemptExpired(id, ticket: ticket, effects: effects)
                guard queued.count == 1 else { return false }
            }
            queued[0]()
            if scenario == "duplicate-timeout" {
                guard replacements == 1 else { return false }
                queued[0]()
                guard replacements == 1 else { return false }
            } else {
                guard replacements == 0 else { return false }
            }
            if scenario == "new-generation" || scenario == "new-candidate" {
                guard bridge.cancellationWait != nil, !tasks[1].isCancelled else { return false }
                queued[1]()
                guard replacements == 1 else { return false }
            }
        }
        // A second candidate timing out and then acknowledging must not lose
        // the first pending cancellation. The lifecycle set is authoritative.
        do {
            let bridge = fixture(), first = UUID(), second = UUID()
            var queued = [() -> Void](), replaced = 0
            bridge.scheduleCancellation = { _, action in queued.append(action); return DispatchWorkItem(block: action) }
            let effects = CancellationEffects(isCurrent: { true }, cancel: {}, scan: {},
                                              retireSource: {}, createSource: { replaced += 1 })
            guard bridge.link.activate(), let a = bridge.selectConnection(first) else { return false }
            bridge.connectionAttemptExpired(first, ticket: a, effects: effects)
            guard let b = bridge.selectConnection(second) else { return false }
            bridge.connectionAttemptExpired(second, ticket: b, effects: effects)
            guard queued.count == 2, bridge.classifyConnectionEnd(second, isCurrentObject: false) == .refreshScan,
                  bridge.link.awaitsCancellation(of: first), !bridge.pendingCancellations.isEmpty else { return false }
            bridge.resumeCancellationWatchdog()
            guard queued.count == 2, bridge.cancellationWait?.id == first else { return false }
            queued[0]()
            guard replaced == 0 else { return false }
            queued[1]()
            guard replaced == 1, bridge.link.pendingCancellationID == nil else { return false }
        }
        // An immediate ACK during cancel must not leave an orphaned watchdog.
        let bridge = fixture(), id = UUID()
        var scheduled = 0
        bridge.scheduleCancellation = { _, action in scheduled += 1; return DispatchWorkItem(block: action) }
        guard bridge.link.activate(), let ticket = bridge.link.selected(id) else { return false }
        let immediate = CancellationEffects(isCurrent: { true }, cancel: {
            _ = bridge.classifyConnectionEnd(id, isCurrentObject: false)
        }, scan: {}, retireSource: {}, createSource: {})
        bridge.connectionAttemptExpired(id, ticket: ticket, effects: immediate)
        guard scheduled == 0, !bridge.link.awaitsCancellation(of: id) else { return false }
        for duringWatchdog in [false, true] {
            let bridge = fixture(), id = UUID()
            var queued = [() -> Void](), cancelled = 0, replacements = 0
            bridge.scheduleCancellation = { _, action in queued.append(action); return DispatchWorkItem(block: action) }
            guard bridge.link.activate(), let ticket = bridge.link.selected(id) else { return false }
            let effects = CancellationEffects(isCurrent: { true }, cancel: { cancelled += 1 }, scan: {},
                                              retireSource: { replacements += 1 }, createSource: { replacements += 1 })
            if duringWatchdog {
                bridge.connectionAttemptExpired(id, ticket: ticket, effects: effects)
                guard queued.count == 1 else { return false }
            }
            // The production releaseConnection publishes this actual audio observer.
            bridge.voice.receiveControl(.audioStart(reason: 0, codec: .adpcm16k, streamID: 0), audioReady: true)
            bridge.onStreamingChanged = { active, _ in
                if !active { bridge.isStarted = false; bridge.cancelCancellationWatchdog(); bridge.link.deactivate() }
            }
            if duringWatchdog { queued[0]() }
            else { bridge.connectionAttemptExpired(id, ticket: ticket, effects: effects) }
            guard !bridge.isStarted, replacements == 0, cancelled == 1, bridge.cancellationWait == nil else { return false }
        }
        // An observer can receive ACK and select the same UUID before the old
        // timeout returns. Do not send the old cancellation to that new attempt.
        for duringWatchdog in [false, true] {
            let bridge = fixture(), id = UUID()
            var queued = [() -> Void](), cancelled = 0, replaced = 0, reused: UInt64?
            bridge.scheduleCancellation = { _, action in queued.append(action); return DispatchWorkItem(block: action) }
            guard bridge.link.activate(), let ticket = bridge.selectConnection(id) else { return false }
            let effects = CancellationEffects(isCurrent: { true }, cancel: { cancelled += 1 }, scan: {},
                                              retireSource: { replaced += 1 }, createSource: { replaced += 1 })
            if duringWatchdog { bridge.connectionAttemptExpired(id, ticket: ticket, effects: effects) }
            bridge.voice.receiveControl(.audioStart(reason: 0, codec: .adpcm16k, streamID: 0), audioReady: true)
            bridge.onStreamingChanged = { active, _ in
                if !active {
                    _ = bridge.classifyConnectionEnd(id, isCurrentObject: false)
                    reused = bridge.selectConnection(id)
                }
            }
            if duringWatchdog { queued[0]() }
            else { bridge.connectionAttemptExpired(id, ticket: ticket, effects: effects) }
            guard let reused, reused != ticket, bridge.link.phase == .connecting(id, reused), replaced == 0,
                  cancelled == (duringWatchdog ? 1 : 0), bridge.cancellationWait == nil else { return false }
        }
        Swift.print("[BLE-CANCEL-TEST] ACK, stopped, radio-off, stale source/ticket, unrelated ACK, candidate failure/resume, duplicate timeout, reentrant stop/ACK fences pass; no radio")
        return true
    }

    private static func voiceRecycleCancellationSelfTest() -> Bool {
        for acknowledges in [false, true] {
            let bridge = BLEBridge(nameHint: nil, savedUUIDFilename: "unused-fixture", logTag: "BLE-RECYCLE-TEST",
                                   resetSessionOnConnect: true, pcmOutput: RemotePCMOutput { _, _ in })
            bridge.isStarted = true
            let id = UUID()
            guard bridge.link.activate(), bridge.link.selected(id) != nil, bridge.link.connected(id) else { return false }
            bridge.recoveredVoiceSetupPeers.insert(id)
            var queued = [() -> Void]()
            var events = [String]()
            var current = true
            bridge.scheduleCancellation = { _, action in queued.append(action); return DispatchWorkItem(block: action) }
            bridge.onConnectionChanged = { connected in events.append(connected ? "connected" : "released") }
            let effects = CancellationEffects(isCurrent: { current }, cancel: { events.append("cancel") }, scan: {},
                                              retireSource: { current = false; events.append("retire") },
                                              createSource: { events.append("create") })
            bridge.recycleVoiceLink(id, reason: "setup-failure", effects: effects, lookup: {
                bridge.link.deferSavedLookupIfCancelling(id)
                bridge.link.noCandidate()
            })
            guard events == ["released", "cancel"], !bridge.link.canSelect(id) else { return false }
            guard queued.count == 1 else {
                Swift.print("[BLE-CANCEL-TEST] FAIL: setup recycle leaves the peer quarantined and schedules no cancel ACK watchdog")
                return false
            }
            if acknowledges {
                guard bridge.classifyConnectionEnd(id, isCurrentObject: false) == .lookup,
                      bridge.link.canSelect(id) else { return false }
                queued[0]()
                guard events == ["released", "cancel"] else { return false }
            } else {
                queued[0]()
                guard events == ["released", "cancel", "retire", "create"], bridge.recoveredVoiceSetupPeers.contains(id) else { return false }
                bridge.invalidateRadioSource()
                bridge.activatePoweredSource(lookup: { events.append("unexpected lookup") }, scan: { events.append("scan") })
                guard bridge.link.canSelect(id), bridge.recoveredVoiceSetupPeers.contains(id),
                      let next = bridge.selectConnection(id), next > 1, bridge.link.connected(id) else { return false }
                queued[0]()
                guard bridge.link.isConnected, events == ["released", "cancel", "retire", "create", "scan"] else { return false }
            }
        }
        Swift.print("[BLE-CANCEL-TEST] setup recycle recovers with or without ACK; stale work cannot disrupt the new link or reset its retry budget")
        return true
    }

    private static func interleavedVoiceCancellationSelfTest() -> Bool {
        func run(secondTimesOut: Bool, aAcknowledges: Bool = false) -> Bool {
            let bridge = BLEBridge(nameHint: nil, savedUUIDFilename: "unused-fixture", logTag: "BLE-INTERLEAVE-TEST",
                                   resetSessionOnConnect: true, pcmOutput: RemotePCMOutput { _, _ in })
            bridge.isStarted = true
            let a = UUID(), b = UUID()
            var tasks = [() -> Void](), replacements = 0
            var current = true, bTicket: UInt64?
            var now: TimeInterval = 0
            var delays = [TimeInterval]()
            bridge.cancellationClock = { now }
            bridge.scheduleCancellation = { delay, action in
                delays.append(delay)
                tasks.append(action)
                return DispatchWorkItem(block: action)
            }
            let effects = CancellationEffects(isCurrent: { current }, cancel: {}, scan: {},
                                              retireSource: { current = false }, createSource: { replacements += 1 })
            guard bridge.link.activate(), bridge.selectConnection(a) != nil, bridge.link.connected(a),
                  bridge.retireFailedVoiceSetup(for: a, reason: "fixture A initial failure") else { return false }
            bridge.recycleVoiceLink(a, reason: "setup-failure", effects: effects, lookup: {
                bTicket = bridge.selectConnection(b)
            })
            guard let bTicket, bridge.link.awaitsCancellation(of: a), tasks.isEmpty else { return false }
            now = 4
            if secondTimesOut {
                bridge.connectionAttemptExpired(b, ticket: bTicket, effects: effects)
            } else {
                guard bridge.classifyConnectionEnd(b, isCurrentObject: true) == .unbind(.scan) else { return false }
                bridge.resumeCancellationWatchdog()
            }
            guard tasks.count == 1, delays == [1], bridge.cancellationWait?.id == a else { return false }
            if aAcknowledges {
                now = 4.5
                guard bridge.classifyConnectionEnd(a, isCurrentObject: false) == .refreshScan else { return false }
                bridge.resumeCancellationWatchdog()
                guard delays == [1, 4.5], bridge.cancellationWait?.id == b else { return false }
                tasks[0]()
                guard replacements == 0 else { return false }
                now = 9
                tasks[1]()
            } else {
                now = 5
                tasks[0]()
            }
            guard replacements == 1 else { return false }
            bridge.invalidateRadioSource()
            bridge.activatePoweredSource(lookup: {}, scan: {})
            guard bridge.selectConnection(a) != nil, bridge.link.connected(a),
                  bridge.classifyConnectionEnd(b, isCurrentObject: false) == .ignore else { return false }
            tasks[0]()
            return replacements == 1 && bridge.link.isConnected
                && !bridge.retireFailedVoiceSetup(for: a, reason: "fixture A budget already spent")
        }
        let quickFailure = run(secondTimesOut: false)
        let budget = run(secondTimesOut: true)
        Swift.print("[BLE-INTERLEAVE-TEST] \(quickFailure ? "PASS" : "FAIL") A missing ACK, B quick failure")
        Swift.print("[BLE-INTERLEAVE-TEST] \(budget ? "PASS" : "FAIL") A budget after B connect and ACK timeout")
        let staggeredACK = run(secondTimesOut: true, aAcknowledges: true)
        Swift.print("[BLE-INTERLEAVE-TEST] \(staggeredACK ? "PASS" : "FAIL") A ACK leaves B's original deadline; only B timeout retires source")
        return quickFailure && budget && staggeredACK
    }

    /// Replays the captured active disconnect -> remembered timeout -> missing ACK.
    /// Real bridge/lifecycle entry; only radio effects and delayed execution are inert.
    static func cancellationRecoverySelfTest() -> Bool {
        let bridge = BLEBridge(nameHint: nil, savedUUIDFilename: "unused-fixture", logTag: "BLE-CANCEL-TEST",
                               resetSessionOnConnect: true, pcmOutput: RemotePCMOutput { _, _ in })
        bridge.isStarted = true
        bridge.traceSink = { Swift.print($0) }
        var queued = [() -> Void]()
        bridge.scheduleCancellation = { delay, action in
            guard delay > 0 else { return DispatchWorkItem {} }
            queued.append(action)
            return DispatchWorkItem(block: action)
        }
        let id = UUID()
        guard bridge.link.activate(), bridge.link.selected(id) == 1, bridge.link.connected(id),
              case .unbind(.retry(let retry)) = bridge.link.connectionEnded(id, isCurrentObject: true),
              bridge.link.retryDue(retry),
              case .remembered = bridge.link.lookup(live: { [UUID]() }, saved: { id }, retrieve: { $0 },
                                                   id: { $0 }, matches: { _ in true }),
              let ticket = bridge.link.selected(id), ticket == 3 else { return false }
        var events = [String]()
        var sourceCurrent = true, quarantineWasIntact = false, newSourceWasClean = false
        let effects = CancellationEffects(isCurrent: { sourceCurrent }, cancel: { events.append("cancel") },
            scan: { events.append("scan") }, retireSource: {
                quarantineWasIntact = bridge.link.awaitsCancellation(of: id)
                sourceCurrent = false
                events.append("retire")
            }, createSource: {
                newSourceWasClean = bridge.link.phase == .inactive && !bridge.link.awaitsCancellation(of: id)
                    && bridge.connectTimeout == nil && bridge.retryWork == nil && bridge.connectedPeripheralPoll == nil
                events.append("create")
            })
        bridge.connectionAttemptExpired(id, ticket: ticket, effects: effects)
        guard events == ["cancel", "scan"], bridge.link.phase == .scanning,
              bridge.link.awaitsCancellation(of: id), !bridge.link.canSelect(id) else { return false }
        guard queued.count == 1 else {
            Swift.print("[BLE-CANCEL-TEST] FAIL: missing cancel ACK leaves returned peer permanently quarantined; no bounded recovery scheduled")
            return false
        }
        queued[0]()
        guard events == ["cancel", "scan", "retire", "create"], quarantineWasIntact, newSourceWasClean,
              !bridge.link.awaitsCancellation(of: id) else { return false }
        // Late old-source work cannot start a second replacement or affect the new link.
        queued[0]()
        // Initial unknown/resetting/off does not turn replacement into a cached reconnect loop.
        bridge.invalidateRadioSource()
        bridge.activatePoweredSource(lookup: { events.append("unexpected-cache") }, scan: { events.append("new-scan") })
        guard events == ["cancel", "scan", "retire", "create", "new-scan"], queued.count == 1,
              bridge.link.phase == .scanning, bridge.link.canSelect(id),
              let next = bridge.selectConnection(id), next != ticket, bridge.link.connected(id) else { return false }
        bridge.connectionAttemptExpired(id, ticket: ticket, effects: effects)
        queued[0]()
        guard bridge.link.isConnected, queued.count == 1, events.count == 5 else { return false }
        Swift.print("[BLE-CANCEL-TEST] missing ACK retires source before clearing quarantine; replacement scans without cached retry; returned peer selectable; no radio")
        return cancellationWatchdogBoundariesSelfTest() && voiceRecycleCancellationSelfTest() && interleavedVoiceCancellationSelfTest()
    }

    /// Exercises the real bridge observer path without creating its lazy central.
    static func disconnectObserverSelfTest() -> Bool {
        let bridge = BLEBridge(nameHint: nil, savedUUIDFilename: "unused-fixture", logTag: "BLE-LINK-TEST",
                               resetSessionOnConnect: true, pcmOutput: RemotePCMOutput { _, _ in })
        let id = UUID()
        guard bridge.link.activate(), bridge.link.selected(id) != nil, bridge.link.connected(id) else { return false }
        bridge.voice.receiveControl(.audioStart(reason: 0, codec: .adpcm16k, streamID: 0), audioReady: true)
        guard bridge.audio.hasStream, bridge.link.ended(id) != nil else { return false }
        var observed = [String]()
        bridge.onConnectionChanged = { [weak bridge] connected in
            if !connected, let bridge, !bridge.isAudioReady, bridge.voice.codec == nil,
               !bridge.audio.hasStream, bridge.openMicrophone() == .retryAfter(0.15) {
                observed.append("cleared")
            }
        }
        bridge.onStreamingChanged = { active, rate in if !active && rate == 16_000 { observed.append("rate") } }
        bridge.onAudioStopped = { reason in if reason == 0xFC { observed.append("stop") } }
        bridge.releaseConnection(reason: 0xFC, announce: true)
        guard observed == ["cleared", "rate", "stop"] else {
            Swift.print("[BLE-LINK-TEST] FAIL: disconnect observers must see complete teardown and the ending stream rate")
            return false
        }
        Swift.print("[BLE-LINK-TEST] disconnect observers see cleared state and the ending stream rate; no radio")
        return true
    }
}
#endif
