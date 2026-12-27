// Keyline for macOS. Faithful scoped button mapping plus optional remote audio.
// A physical voice-key edge is a keyboard edge; ATVV transport and explicit
// capture control are independent. No input-method sessions or default-input leases.

import AppKit
import ApplicationServices
import CoreGraphics
import CoreAudio
import AVFoundation
import Darwin
import Foundation

// MARK: - Menu bar UI

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var statusMenu: NSMenu?
    private var audioEndpointID: AudioDeviceID?
    private var audioDriverObservation: AudioDriverObservation?
    private var audioDriverCheck: Task<Void, Never>?
    private var audioDriverRecheck = false
    private var audioDriverUnavailable = false
    private var launchAtLoginItem: NSMenuItem!
    private var presentedLanguage: AppLanguage?

    private var chromecastHIDConnected = false
    private var chromecastBLEConnected = false
    private var chromecastRemoteStreaming = false
    private var remoteStreaming = false

    private var safetyMessage: String?
    private var voiceSessionStatus: String?
    private var remoteActionStatus: String?
    private var safetyTimer: Timer?
    private var audioDemandTimer: Timer?
    private let audioDemandQueue = DispatchQueue(label: "com.keyline.audio-demand", qos: .utility)
    private var audioDemandSamplePending = false
    private var audioDemandGeneration: UInt64 = 0
    private var unlockObserver: NSObjectProtocol?
    private var permissionRuntimePolicy = PermissionRuntimePolicy()
    private var workspaceObservers = [NSObjectProtocol]()
    private var lockObserver: NSObjectProtocol?
    private var preferencesObserver: NSObjectProtocol?
    private let runtimeStatus = RuntimeStatusReporter(
        file: AppStorage.applicationSupportDirectory.appendingPathComponent("runtime-status.json")
    )

    private let provider: any RemoteProvider = RemoteProviders.google(pcmOutput: RemotePCMOutput(
        onStreamStart: { AudioPipe.shared.beginRemotePCMStream() }, receive: AppController.receiveRemotePCM
    ))
    private let remoteMicrophone = RemoteMicrophoneController()
    private let schemeStore: RemoteSchemeStore
    private let debugWindow: DebugWindowController

    @MainActor init(schemeStore: RemoteSchemeStore) {
        self.schemeStore = schemeStore
        self.debugWindow = DebugWindowController(store: schemeStore)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let showMainWindow = LaunchPresentation.showsMainWindow(event: NSAppleEventManager.shared().currentAppleEvent)
        if showMainWindow { NSApp.setActivationPolicy(.regular) }
        else { debugWindow.prepareForBackgroundLaunch() }
        AppStorage.prepare()
        Log.setEnabled(AppStorage.loggingEnabled)
        writeRuntimeHealth()
        let appVersion = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "development"
        print("[APP] ===== \(ProductIdentity.name) \(appVersion) started =====")
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "development"
        print("[DIAGNOSTICS] session=\(UUID().uuidString) pid=\(getpid()) level=\(KeylineDiagnostics.current.rawValue) configured-key metadata only; no text or audio samples")
        print("[APP] build=\(build) scope=schemes voiceDelivery=system-HID accessibility=\(AXIsProcessTrusted()) inputMonitoring=\(PermissionRequestSupport.inputMonitoringGranted)")

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let statusImage = LogoAsset.image.copy() as? NSImage
        statusImage?.size = NSSize(width: 18, height: 18)
        statusItem.button?.image = statusImage
        statusItem.button?.imagePosition = .imageOnly
        statusItem.button?.title = ""
        if let button = statusItem.button {
            StatusMenu.configure(button: button, target: self, action: #selector(statusItemClicked))
        }
        NSApp.applicationIconImage = LogoAsset.image

        do { try LaunchAtLogin.migrateIfAllowed() } catch { Log.write("[LOGIN] \(error.localizedDescription)") }
        applyPresentationPreferences()
        preferencesObserver = NotificationCenter.default.addObserver(forName: KeylinePreferences.changed, object: nil, queue: .main) { [weak self] _ in self?.applyPresentationPreferences() }
        refreshMenuState()
        wireDebugWindow()
        Self.connectSchemeRuntime(to: schemeStore) { [weak self] in self?.refreshSchemeCapture() }
        remoteMicrophone.voiceButtons.onEdge = { remote, down in
            RemoteSchemeRuntime.notify(remote: remote, button: "voice", down: down)
            guard let button = RemoteProfiles.button(id: "voice", for: remote) else { return }
            RemoteSchemeRuntime.post(button: button, remote: remote, down: down)
        }
        remoteMicrophone.open = { [weak self] remote in
            guard let self, AudioPipe.shared.isOutputDeviceAvailable else { return .unavailable }
            return self.provider.openMicrophone()
        }
        remoteMicrophone.close = { [weak self] remote in
            DispatchQueue.main.async { [weak self] in
                self?.provider.closeMicrophone(force: true)
            }
        }
        remoteMicrophone.outputChanged = { [weak self] active in
            guard !AudioPipe.shared.setRemoteActive(active), active else { return }
            // Don't recursively mutate capture state from its publish callback.
            DispatchQueue.main.async { [weak self] in if let source = self?.remoteMicrophone.source { self?.remoteMicrophone.openFailed(source) } }
        }
        AudioPipe.shared.onOutputFailure = { [weak self] message in
            print("[AUDIO] \(message)")
            self?.updateStatus()
        }
        remoteMicrophone.report = { [weak self] message in
            print("[AUDIO] \(message)")
            self?.updateStatus()
        }
        provider.onButtonEdge = AppController.receiveHIDButton
        provider.onCaptureChanged = { [weak self] _ in self?.updateStatus() }
        provider.onBluetoothRadioStateChanged = { [weak self] _ in self?.updateStatus() }
        provider.onRemoteSeenChanged = { [weak self] _ in self?.updateStatus() }
        provider.onHelperAdminActionProgressChanged = { [weak self] inProgress in
            guard let self else { return }
            self.debugWindow.updateHelperAdminProgress(inProgress)
            if !inProgress { self.updateStatus() }
        }
        provider.onHelperAdminFailure = { [weak self] operation, code in
            self?.debugWindow.reportHelperAdminFailure(operation, code: code)
        }
        provider.onHIDConnectionChanged = { [weak self] connected in
            guard let self else { return }
            self.chromecastHIDConnected = connected
            if !connected { RemoteSchemeRuntime.releaseInputs(remote: self.provider.id); self.remoteMicrophone.voiceButtons.release(self.provider.id) }
            self.updateStatus()
        }
        for (remote, bridge) in [(provider.id, provider)] {
            bridge.allowsAudio = { [weak self] in self?.remoteMicrophone.allowsAudio(remote) == true }
            bridge.onConnectionChanged = { [weak self] connected in
                guard let self else { return }
                self.chromecastBLEConnected = connected
                if connected { RemoteSchemeRuntime.selectedRemote = remote }
                else { self.remoteMicrophone.disconnected(remote) }
                self.updateStatus()
            }
            bridge.onAudioPathInterrupted = { [weak self] in self?.refreshAudioDemand() }
            bridge.onVoiceButtonBeforeNegotiation = { [weak self] down in
                self?.remoteMicrophone.voiceButtonBeforeNegotiation(remote, down: down)
            }
            bridge.onVoiceTransportLost = { [weak self] in
                self?.remoteMicrophone.disconnected(remote)
                self?.updateStatus()
            }
            bridge.onStreamingChanged = { [weak self] streaming, _ in
                guard let self else { return }
                self.chromecastRemoteStreaming = streaming
                self.refreshCombinedStreaming(); self.updateStatus()
            }
            bridge.onSearchRequested = { [weak self] in self?.remoteMicrophone.searchRequested(remote) }
            bridge.onAudioStarted = { [weak self] reason, _ in
                self?.remoteMicrophone.audioStarted(remote, reason: reason)
            }
            bridge.onAudioStopped = { [weak self] reason in
                self?.remoteMicrophone.audioStopped(remote, reason: reason)
            }
            bridge.onAudioFrame = { [weak self] in self?.remoteMicrophone.audioFrame(remote) }
            bridge.onMicrophoneOpenFailed = { [weak self] _ in self?.remoteMicrophone.openFailed(remote) }
            bridge.onLevel = { [weak self] db, _ in
                guard self?.remoteMicrophone.allowsAudio(remote) == true else { return }
                self?.debugWindow.updateRemoteLevel(db)
            }
        }
        provider.onBatteryChanged = { [weak self] _ in self?.updateStatus() }
        remoteMicrophone.changed = { [weak self] in
            self?.updateStatus()
        }
        installSafetyObservers()
        reconcilePermissionResources()

        // Consent permits capture but never starts IO. Only an active capture
        // opens this process's output; control connections stay independent.
        _ = AudioPipe.shared
        AudioPipe.shared.onRouteChanged = { [weak self] _ in
            self?.updateStatus()
        }

        if showMainWindow {
            DispatchQueue.main.async { [weak self] in self?.debugWindow.show() }
        }
    }

    private func applyPresentationPreferences() {
        precondition(Thread.isMainThread)
        if presentedLanguage != AppLanguage.selected {
            MainActor.assumeIsolated {
                let builtMenu = StatusMenu.make(target: self,
                    login: #selector(toggleLaunchAtLogin),
                    settings: #selector(openSettings),
                    about: #selector(openAbout), quit: #selector(quit))
                builtMenu.menu.delegate = self
                launchAtLoginItem = builtMenu.login
                statusMenu = builtMenu.menu
                presentedLanguage = AppLanguage.selected
            }
        }
        refreshMenuState()
        let visible = UserDefaults.standard.object(forKey: "keyline.showMenuBar") as? Bool ?? true
        statusItem.isVisible = visible
        debugWindow.refreshPresentationPolicy()
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        guard safetyTimer != nil else { return }
        reconcilePermissionResources()
        debugWindow.applicationBecameActive()
        do { try LaunchAtLogin.retireApprovedLegacy() } catch { Log.write("[LOGIN] \(error.localizedDescription)") }
        refreshMenuState()
    }
    func applicationDidResignActive(_ notification: Notification) { debugWindow.observeWindowActivity(.inactive) }
    func applicationDidHide(_ notification: Notification) { debugWindow.observeWindowActivity(.hidden) }
    func applicationDidUnhide(_ notification: Notification) { debugWindow.observeWindowActivity(.unhidden) }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        debugWindow.show(); return false
    }
    @MainActor @objc private func statusItemClicked() {
        switch StatusMenu.clickAction(for: NSApp.currentEvent?.type) {
        case .openWindow:
            StatusMenu.openWorkspace { [weak self] in self?.showWorkspaceInProcess() }
        case .showMenu:
            guard let button = statusItem.button, let menu = statusMenu else { return }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY + 4), in: button)
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshMenuState()
    }

    private func updateStatus() {
        let anyHID = chromecastHIDConnected
        let anyBLE = chromecastBLEConnected
        let output = AudioPipe.shared
        let audio = RemoteAudioPresentation(capture: remoteMicrophone, output: output)
        let statusText: String
        if output.outputFailure != nil {
            statusText = L10n.key(audio.title)
        } else if let safetyMessage {
            statusText = safetyMessage

        } else if audio.isTransferring || remoteMicrophone.teardownUnconfirmed ||
                  (output.isRemoteInputEnabled && remoteMicrophone.demand != .idle) {
            statusText = L10n.key(audio.title)
        } else if let voiceSessionStatus {
            statusText = voiceSessionStatus
        } else if anyHID && anyBLE {
            statusText = L10n.text("已就绪", "Ready")
        } else if anyHID || anyBLE {
            statusText = L10n.text("正在连接语音服务", "Connecting voice service")
        } else {
            statusText = L10n.text("等待遥控器", "Waiting for remote")
        }
        statusItem.button?.toolTip = "\(ProductIdentity.name) · \(statusText)"
        let driverIssue = audioDriverUnavailable ? "音频驱动失效，请重新检查" : nil
        debugWindow.update(
            status: remoteActionStatus.map { statusText + "\n按键：" + $0 } ?? statusText,
            remoteStreaming: audio.isTransferring,
            audioStatus: driverIssue ?? audio.title,
            audioIssue: driverIssue ?? audio.issue,
            audioClients: remoteMicrophone.clientCount,
            remoteInputEnabled: AudioPipe.shared.isRemoteInputEnabled,
            chromecastConnected: chromecastHIDConnected || chromecastBLEConnected,
            chromecastBLEConnected: chromecastBLEConnected,
            chromecastCapture: provider.captureState,
            helperInstallationStatus: provider.helperInstallationStatus,
            battery: provider.batteryLevel,
            remoteLevelDB: nil,
            bluetoothRadioState: provider.bluetoothRadioState,
            hasSeenRemote: provider.hasSeenRemote
        )
    }

    private func wireDebugWindow() {
        debugWindow.onStartBluetoothConnection { [weak self] in self?.provider.startConnection() }
        debugWindow.onReopenForInputPermission { [weak self] in self?.restartAppNow() }
        debugWindow.onInstallHIDHelper = { [weak self] action in self?.provider.performHelperInstallAction(action) }
        debugWindow.onRepairHIDHelper = { [weak self] in self?.provider.repairHIDHelper() }
        debugWindow.onReadHelperInstallationStatus = { [weak self] in self?.provider.helperInstallationStatus ?? .notInstalled }
        RemoteActionReporter.shared.onActionResult = { [weak self] message in
            self?.remoteActionStatus = message
            self?.updateStatus()
        }
        debugWindow.onStopMicrophone = { [weak self] in
            self?.stopMicrophoneNow()
        }
        debugWindow.onRemoteInputEnabledChanged = { [weak self] endpoint in
            guard let self else { return }
            if let endpoint {
                self.audioDriverUnavailable = false
                AppStorage.keylineAudioEnabled = true
                self.applyAudioEndpoint(endpoint)
                self.checkAudioDriver()
            } else {
                self.stopMicrophoneNow()
            }
        }
    }

    private func reportSafetyError(_ message: String) {
        safetyMessage = message
        print("[SAFETY] \(message)")
        DispatchQueue.main.async { [weak self] in self?.updateStatus() }
    }

    private func writeRuntimeHealth() {
        runtimeStatus.update(enabled: Log.isEnabled) {
            let inputAccess = PermissionRequestSupport.inputAccess
            return [
                "pid": Int(getpid()), "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?",
                "batteryPercent": provider.batteryLevel.map { $0.percent as Any } ?? NSNull(),
                "timestamp": Date().timeIntervalSince1970,
                "loggingEnabled": Log.isEnabled, "diagnostics": KeylineDiagnostics.current.rawValue,
                "language": AppLanguage.selected.rawValue,
                "accessibility": AXIsProcessTrusted(), "inputMonitoring": inputAccess.granted,
                "inputMonitoringEvents": inputAccess.events, "inputMonitoringHID": inputAccess.hid,
                "chromecastHID": chromecastHIDConnected,
                "chromecastBLE": chromecastBLEConnected,
                "chromecastCaptureRequested": RemoteSchemeRuntime.needsCapture(provider.id),
                "chromecastManagerOpen": provider.isRunning,
                "schemeRevision": RemoteSchemeRuntime.revision,
                "shortcutRecorderActive": KeyboardCaptureNSView.isFocusedRecordingActive,
                "chromecastCaptured": provider.isCapturing,
                "remoteAudioEnabled": AudioPipe.shared.isRemoteInputEnabled,
                "audioDemand": String(describing: remoteMicrophone.demand),
                "audioStatus": RemoteAudioPresentation(capture: remoteMicrophone, output: AudioPipe.shared).title,
                "audioSource": provider.id.rawValue,
                "audioClosePending": remoteMicrophone.closePendingCount,
                "audioStopUnconfirmed": remoteMicrophone.teardownUnconfirmed,
                "chromecastAudioReady": provider.isAudioReady,
                "audioReceiving": remoteMicrophone.isReceiving,
                "audioReceivedFrames": remoteMicrophone.receivedFrameCount,
                "audioRenderedFrames": AudioPipe.shared.remoteRenderedFrameCount,
                "audioForwarding": AudioPipe.shared.isSessionOutputActive,
                "audioIORunning": AudioPipe.shared.isOutputIORunning,
                "audioIOAllocated": AudioPipe.shared.hasOutputIO
            ]
        }
    }

    /// Connect once at app startup; a workbench opening or closing never rewires input.
    @MainActor static func connectSchemeRuntime(to store: RemoteSchemeStore, refresh: @escaping () -> Void) {
        RemoteSchemeRuntime.store = store
        store.onDidChange = {
            RemoteSchemeRuntime.reconcileBindings()
            refresh()
        }
    }

    static func receiveRemotePCM(_ frame: RemotePCMFrame, _ inputGain: Float) {
        AudioPipe.shared.feed(frame, inputGain: inputGain)
    }

    static func receiveHIDButton(_ edge: RemoteButtonEdge) {
        RemoteSchemeRuntime.notify(remote: edge.remote, button: edge.button, down: edge.down)
        guard let button = RemoteProfiles.buttons(for: edge.remote).first(where: { $0.id == edge.button }) else { return }
        RemoteSchemeRuntime.post(button: button, remote: edge.remote, down: edge.down)
    }

    private func refreshSchemeCapture() {
        for remote in SupportedRemoteID.allCases { RemoteSchemeRuntime.notify(remote: remote, button: "*", down: false) }
        updateStatus()
    }

    private func reconcilePermissionResources() {
        let state = RuntimePermissionState(accessibility: AXIsProcessTrusted(),
            inputMonitoring: PermissionRequestSupport.inputMonitoringGranted)
        // Admin helper dialogs own the helper lifecycle until their callback
        // settles; their in-progress state is not a usable capture resource
        // and must not be torn down by a permission tick.
        switch permissionRuntimePolicy.reconcile(state,
            providerRunning: provider.isRunning,
            helperAdminActionInProgress: provider.isHelperAdminActionInProgress,
            now: ProcessInfo.processInfo.systemUptime) {
        case .none: break
        case .start:
            // Idempotent starts; don't tear down an already healthy HID manager.
            if !provider.isRunning { provider.start() }
            updateStatus()
        case .stop:
            guard !provider.isHelperAdminActionInProgress else { break }
            // Release mapped inputs before stopping HID listeners.
            RemoteSchemeRuntime.releaseInputs()
            provider.stop()
        }
    }

    private func installSafetyObservers() {
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.debugWindow.observeWindowActivity(.spaceChanged) })
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            self?.debugWindow.foregroundApplicationChanged(notification)
            if RemoteSchemeRuntime.installed {
                RemoteSchemeRuntime.foregroundDidChange()
                self?.refreshSchemeCapture()
            }

        })
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                RemoteSchemeRuntime.releaseInputs()
                self?.remoteMicrophone.suspend(name.rawValue)
            })
        }
        lockObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { [weak self] _ in
            RemoteSchemeRuntime.releaseInputs()
            self?.remoteMicrophone.suspend("screenLock")
        }
        for (notification, reason) in [(NSWorkspace.didWakeNotification, NSWorkspace.willSleepNotification.rawValue),
                                       (NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.sessionDidResignActiveNotification.rawValue)] {
            workspaceObservers.append(center.addObserver(forName: notification, object: nil, queue: .main) { [weak self] _ in
                self?.remoteMicrophone.resume(reason)
            })
        }
        unlockObserver = DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            self?.remoteMicrophone.resume("screenLock")
        }
        if AppStorage.keylineAudioEnabled { checkAudioDriver() }
        safetyTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            RemoteSchemeRuntime.retryReleases()
            AudioPipe.shared.retryOutputCleanup()
            self.reconcilePermissionResources()
            self.writeRuntimeHealth()
        }
    }

    @objc private func openDebugWindow() {
        debugWindow.show()
    }

    /// Fallback when the running process's bundle path is gone or system open
    /// fails: reuse the retained window's existing show/presentation path
    /// instead of leaving an unresolvable system-open request behind.
    @MainActor private func showWorkspaceInProcess() {
        debugWindow.show()
    }

    @objc private func openSettings() {
        debugWindow.show()
        NotificationCenter.default.post(name: .keylineOpenSettings, object: nil)
    }

    @objc private func openAbout() {
        debugWindow.show()
        NotificationCenter.default.post(name: .keylineOpenAbout, object: nil)
    }

    @objc private func stopMicrophone() {
        stopMicrophoneNow()
    }

    private func checkAudioDriver() {
        guard AppStorage.keylineAudioEnabled else { return }
        if audioDriverCheck != nil { audioDriverRecheck = true; return }
        audioDriverCheck = Task { @MainActor [weak self] in
            let readiness = await AudioDriverReadiness.inspect()
            guard let self, !Task.isCancelled, AppStorage.keylineAudioEnabled else { return }
            self.audioDriverCheck = nil
            if case .compatible(let id) = readiness { self.applyAudioEndpoint(id) }
            else { self.applyAudioEndpoint(nil) }
            if self.audioDriverRecheck { self.audioDriverRecheck = false; self.checkAudioDriver() }
        }
    }

    private func applyAudioEndpoint(_ endpoint: AudioDeviceID?) {
        let previous = audioEndpointID
        if previous != endpoint { audioDemandGeneration &+= 1 }
        audioEndpointID = endpoint
        let pipe = AudioPipe.shared
        let policy = AudioModulePolicy.resolve(preference: AppStorage.audioPreference,
            hasEndpoint: endpoint != nil, lostEndpoint: previous != nil && previous != endpoint,
            wasEnabled: pipe.isRemoteInputEnabled,
            microphoneAuthorized: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
        if policy.revokePreference {
            audioDriverUnavailable = true
            AppStorage.keylineAudioEnabled = false
            audioEndpointID = nil
        }
        if policy.enabled != pipe.isRemoteInputEnabled { pipe.setRemoteInputEnabled(policy.enabled) }
        if policy.enabled != remoteMicrophone.enabled { remoteMicrophone.setEnabled(policy.enabled) }
        if AppStorage.keylineAudioEnabled {
            if audioDriverObservation == nil || audioDriverObservation?.endpoint != endpoint {
                audioDriverObservation = AudioDriverObservation(endpoint: endpoint) { [weak self] in self?.checkAudioDriver() }
            }
        } else { audioDriverObservation = nil }
        if policy.enabled && audioDemandTimer == nil {
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.refreshAudioDemand() }
            timer.tolerance = 0.025
            audioDemandTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        } else if !policy.enabled {
            audioDemandTimer?.invalidate(); audioDemandTimer = nil
            remoteMicrophone.setDemand(.idle, source: nil)
        }
        refreshAudioDemand()
        updateStatus()
    }

    private func refreshAudioDemand() {
        guard AudioPipe.shared.isRemoteInputEnabled, let endpoint = audioEndpointID else { return }
        if !provider.isAudioReady && remoteMicrophone.source != nil {
            remoteMicrophone.setDemand(remoteMicrophone.demand, source: nil)
        }
        guard !audioDemandSamplePending else { return }
        audioDemandSamplePending = true
        let generation = audioDemandGeneration
        audioDemandQueue.async { [weak self] in
            // Client activity is sampled only while enabled, for the cached endpoint.
            // HAL reads do not delay input routing on the main queue.
            let demand = CoreAudioClientDemand.sample(device: endpoint)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.audioDemandSamplePending = false
                guard generation == self.audioDemandGeneration, self.audioEndpointID == endpoint,
                      AudioPipe.shared.isRemoteInputEnabled else { return }
                let changed = self.remoteMicrophone.demand != demand
                self.remoteMicrophone.setDemand(demand, source: self.provider.isAudioReady ? self.provider.id : nil)
                if changed { self.updateStatus() }
            }
        }
    }

    private func stopMicrophoneNow() {
        AppStorage.keylineAudioEnabled = false
        audioDriverCheck?.cancel(); audioDriverCheck = nil
        audioDriverRecheck = false
        audioDriverUnavailable = false
        applyAudioEndpoint(nil)
    }

    @objc private func restartApp() {
        restartAppNow()
    }

    private lazy var restartCoordinator = AppRestartCoordinator(
        microphone: remoteMicrophone,
        cancelMappings: { RemoteSchemeRuntime.cancelInputs() },
        refreshDemand: { [weak self] in self?.refreshAudioDemand() },
        prepare: { completion in
            guard let executable = Bundle.main.executableURL else {
                completion(.failure(RestartError.invalidBundle))
                return
            }
            RestartSupport.prepare(bundle: Bundle.main.bundleURL, executable: executable, completion: completion)
        },
        ready: { NSApp.terminate(nil) },
        failed: { error in
            let alert = NSAlert()
            alert.messageText = "重启未执行，当前应用仍在运行"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    )

    private func restartAppNow() { restartCoordinator.restart() }

    private func refreshCombinedStreaming() {
        remoteStreaming = chromecastRemoteStreaming
    }

    private func refreshMenuState() {
        launchAtLoginItem?.state = LaunchAtLogin.requiresApproval ? .mixed : (LaunchAtLogin.isRequested ? .on : .off)
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            try LaunchAtLogin.setEnabled(!LaunchAtLogin.isRequested)
            if LaunchAtLogin.requiresApproval { LaunchAtLogin.openSystemSettings() }
        } catch {
            reportSafetyError(L10n.key("登录启动设置失败"))
            debugWindow.show()
        }
        refreshMenuState()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        debugWindow.observeWindowActivity(.terminating)
        RemoteSchemeRuntime.releaseInputs()
        safetyTimer?.invalidate()
        audioDemandTimer?.invalidate()
        audioDriverCheck?.cancel()
        audioDriverObservation = nil
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach(center.removeObserver)
        if let lockObserver { DistributedNotificationCenter.default().removeObserver(lockObserver) }
        if let unlockObserver { DistributedNotificationCenter.default().removeObserver(unlockObserver) }
        if let preferencesObserver { NotificationCenter.default.removeObserver(preferencesObserver) }
        provider.stop()
        remoteMicrophone.stop()
        provider.stopConnection()
        AudioPipe.shared.stop()
    }
}

// MARK: - Entry

// Offline artwork export: no app controller or device access; never modifies user configuration.
if CommandLine.arguments.dropFirst().first == "--export-remote-artwork" {
    guard CommandLine.arguments.count == 3 else {
        FileHandle.standardError.write(Data("Usage: --export-remote-artwork DIRECTORY\n".utf8))
        exit(EXIT_FAILURE)
    }
    do {
        let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for remote in SupportedRemoteID.allCases {
            try RemoteArtwork.layout(for: remote).svg().write(to: directory.appendingPathComponent(remote.rawValue + ".svg"), atomically: true, encoding: .utf8)
        }
        exit(EXIT_SUCCESS)
    } catch {
        FileHandle.standardError.write(Data("Artwork export failed: \(error)\n".utf8))
        exit(EXIT_FAILURE)
    }
}

#if DEBUG || RECORDING_VALIDATION
// These diagnostics exit before AppController, HID acquisition and normal startup.
if CommandLine.arguments.contains("--recording-permissions-report") {
    let access = PermissionRequestSupport.keyboardAccess
    let input = PermissionRequestSupport.inputAccess
    Swift.print("accessibility=\(access.accessibility) inputEvents=\(input.events) inputHID=\(input.hid)")
    exit(EXIT_SUCCESS)
}
if CommandLine.arguments.contains("--scheme-window-lifecycle-self-test") {
    exit(MainActor.assumeIsolated { SchemeWindowLifecycleSelfTest.run() } ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--shortcut-recording-transaction-self-test") {
    exit(MainActor.assumeIsolated { ShortcutRecordingTransactionSelfTest.run() } ? 0 : 1)
}
if CommandLine.arguments.contains("--shortcut-recording-view-self-test") {
    exit(MainActor.assumeIsolated { ShortcutRecordingViewSelfTest.run() } ? 0 : 1)
}
#endif
#if DEBUG
if CommandLine.arguments.dropFirst().first == RestartSelfTest.signalFlag {
    RestartSupport.resetHelperSignals()
    FileHandle.standardOutput.write(Data("RESET\n".utf8))
    _ = FileHandle.standardInput.readData(ofLength: 1)
    exit(EXIT_SUCCESS)
}
if CommandLine.arguments.dropFirst().first == RestartSelfTest.holderFlag {
    do {
        guard CommandLine.arguments.count == 3 else { exit(EXIT_FAILURE) }
        try RestartSelfTest.holdLock(at: URL(fileURLWithPath: CommandLine.arguments[2]))
        exit(EXIT_SUCCESS)
    } catch { exit(EXIT_FAILURE) }
}
if CommandLine.arguments.contains("--application-catalog-snapshot") {
    let apps = InstalledApplicationCatalog.scan(roots: InstalledApplicationCatalog.defaultRoots)
    let result = apps.map { ["name": $0.name, "bundleIdentifier": $0.bundleIdentifier, "path": $0.url.path] }
    FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]))
    exit(EXIT_SUCCESS)
}
if CommandLine.arguments.contains("--interactive-workspace-preview") {
    MainActor.assumeIsolated { RemoteWorkspacePreview.showInteractive() }
    exit(EXIT_SUCCESS)
}
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--render-workspace-preview" {
    do {
        try MainActor.assumeIsolated { try RemoteWorkspacePreview.render(to: URL(fileURLWithPath: CommandLine.arguments[2])) }
        exit(EXIT_SUCCESS)
    } catch {
        FileHandle.standardError.write(Data("Workspace render failed: \(error)\n".utf8))
        exit(EXIT_FAILURE)
    }
}
if CommandLine.arguments.contains("--user-activity-self-test") {
    exit(RemoteUserActivitySelfTest.run() ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--update-layout-self-test") {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    Task { @MainActor in exit(await UpdateLayoutSelfTest.run() ? EXIT_SUCCESS : EXIT_FAILURE) }
    app.run()
}
if CommandLine.arguments.contains("--settings-layout-self-test") {
    exit(MainActor.assumeIsolated { PointerModuleSettingsView.layoutSelfTest() } ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--hid-button-output-self-test") {
    exit(HIDButtonOutputSelfTest.run() ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--hid-privilege-feedback-self-test") {
    exit(MainActor.assumeIsolated { HIDPrivilegeFeedbackSelfTest.run() } ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--workspace-footer-self-test") {
    exit(MainActor.assumeIsolated { WorkspaceFooterSelfTest.run() } ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--workspace-selection-self-test") {
    exit(MainActor.assumeIsolated { WorkspaceSelectionSelfTest.run() } ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--workspace-window-self-test") {
    exit(MainActor.assumeIsolated { WorkspaceWindowSelfTest.run() } ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--permission-window-self-test") {
    exit(MainActor.assumeIsolated { PermissionWindowTraceSelfTest.run() } ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--bluetooth-window-self-test") {
    exit(BluetoothConnectionAuthorization.selfTest() ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--application-catalog-self-test") {
    Task { @MainActor in exit(await ApplicationCatalogSelfTest.run() ? EXIT_SUCCESS : EXIT_FAILURE) }
    dispatchMain()
}
if CommandLine.arguments.contains("--update-check-self-test") {
    Task { @MainActor in exit(await KeylineUpdateCheckSelfTest.run() ? EXIT_SUCCESS : EXIT_FAILURE) }
    dispatchMain()
}
if CommandLine.arguments.contains("--workspace-contract-self-test") {
    exit(MainActor.assumeIsolated { WorkspaceContractSelfTest.run() } ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--workbench-localization-self-test") {
    exit(MainActor.assumeIsolated { WorkspaceContractSelfTest.localizedBundle() } ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--system-input-self-test") {
    guard MainActor.assumeIsolated({ SystemAudioInputSelfTest.run() }) else { exit(EXIT_FAILURE) }
    Task { @MainActor in
        let worker = await SystemAudioInputSelfTest.settingsReadRunsOffMain()
        let changes = await SystemAudioInputSelfTest.settingsFollowChanges()
        exit(worker && changes ? EXIT_SUCCESS : EXIT_FAILURE)
    }
    dispatchMain()
}
if CommandLine.arguments.contains("--runtime-status-self-test") {
    let passed = RuntimeStatusReporter.selfTest()
    FileHandle.standardOutput.write(Data("[RUNTIME-STATUS] \(passed ? "PASS" : "FAIL") disabled/no snapshot, bounded slow worker, disable cleanup\n".utf8))
    exit(passed ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--audio-demand-self-test") {
    exit(MainActor.assumeIsolated { AudioClientDemandSelfTest.run() } ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--audio-driver-setup-self-test") {
    Task { @MainActor in exit(await AudioDriverSetupSelfTest.run() ? EXIT_SUCCESS : EXIT_FAILURE) }
    dispatchMain()
}
if CommandLine.arguments.contains("--audio-lifecycle-self-test") {
    exit(MainActor.assumeIsolated { AudioLifecycleSelfTest.run() } ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--remote-microphone-self-test") {
    exit(MainActor.assumeIsolated { RemoteMicrophoneSelfTest.run() } ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--modifier-fidelity-self-test") {
    exit(MainActor.assumeIsolated { ModifierFidelitySelfTest.run() } ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--input-lifecycle-self-test") {
    exit(MainActor.assumeIsolated { RemoteInputLifecycleSelfTest.run() } ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--routing-self-test") {
    exit(MainActor.assumeIsolated { RemoteSchemeRuntimeSelfTest.run() } ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--scheme-normalization-self-test") {
    exit(MainActor.assumeIsolated { SchemeNormalizationSelfTest.run() } ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--scheme-self-test") {
    exit(MainActor.assumeIsolated { RemoteSchemeSelfTest.run() } ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--language-lifecycle-self-test") {
    exit(MainActor.assumeIsolated { LanguageLifecycleSelfTest.run() } ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--restart-lifecycle-self-test") {
    exit(MainActor.assumeIsolated { AppRestartLifecycleSelfTest.run() } ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--restart-self-test") {
    exit(RestartSelfTest.run() ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--loopback-device-report") {
    FileHandle.standardOutput.write(Data((CoreAudioDeviceCatalog.loopbackReport() + "\n").utf8))
    exit(EXIT_SUCCESS)
}

if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--render-console-preview" {
    do {
        try MainActor.assumeIsolated {
            try RemoteWorkspacePreview.render(to: URL(fileURLWithPath: CommandLine.arguments[2]))
        }
        exit(EXIT_SUCCESS)
    } catch {
        FileHandle.standardError.write(Data("Preview failed: \(error)\n".utf8))
        exit(EXIT_FAILURE)
    }
}

if CommandLine.arguments.contains("--safety-self-test") {
    exit(SafetySelfTest.run() ? EXIT_SUCCESS : EXIT_FAILURE)
}
#endif

// Removed or unavailable diagnostics must fail before normal initialization.
// In particular a stale test or retired demo command must not start hardware.
let retiredDemos: Set<String> = ["--purchase-demo", "--update-available-demo", "--update-current-demo",
                                 "--updates-window-demo", "--donation-prompt-demo"]
if let option = CommandLine.arguments.dropFirst().first(where: {
    retiredDemos.contains($0) ||
        ($0.hasPrefix("--") && ($0.hasSuffix("-self-test") || $0.hasSuffix("-report") || $0 == "--caps-output-probe"))
}) {
    FileHandle.standardError.write(Data("Unsupported diagnostic option: \(option)\n".utf8))
    exit(EXIT_FAILURE)
}

// This helper MUST bypass normal initialization and the instance lock.
if CommandLine.arguments.dropFirst().first == RestartSupport.helperFlag {
    do {
        guard CommandLine.arguments.count == 4, let parent = Int32(CommandLine.arguments[2]) else {
            throw RestartError.invalidParent
        }
        try RestartSupport.runHelper(parent: parent,
            bundle: URL(fileURLWithPath: CommandLine.arguments[3]), currentBundle: Bundle.main.bundleURL)
        exit(EXIT_SUCCESS)
    } catch {
        FileHandle.standardError.write(Data(("[RESTART] " + error.localizedDescription + "\n").utf8))
        // Only an explicitly requested restart helper reaches this error UI.
        let alert = NSAlert()
        alert.messageText = "应用重启失败"
        alert.informativeText = error.localizedDescription + " 请从 Finder 手动打开应用。"
        alert.runModal()
        exit(EXIT_FAILURE)
    }
}

// Retain the lock descriptor for the full process lifetime. A second local
// instance must not take ownership of the same HID and audio resources.
let instanceLock: SingleInstanceLock
let legacyInstanceLock: SingleInstanceLock
do {
    // Both versions must share this inode even when the old version starts later.
    // This compatibility-only lock is never used for new runtime data.
    legacyInstanceLock = try SingleInstanceLock(url: LegacyIdentityMigration.lockURL(home: FileManager.default.homeDirectoryForCurrentUser))
    instanceLock = try SingleInstanceLock(url: AppStorage.applicationSupportDirectory.appendingPathComponent("instance.lock"))
} catch SingleInstanceLock.LockError.alreadyRunning {
    FileHandle.standardError.write(Data("另一份 Keyline 正在运行。\n".utf8))
    exit(EXIT_SUCCESS)
} catch {
    FileHandle.standardError.write(Data(("启动失败：" + error.localizedDescription + "\n").utf8))
    let alert = NSAlert()
    alert.messageText = "应用无法启动"
    alert.informativeText = error.localizedDescription
    alert.runModal()
    exit(EXIT_FAILURE)
}
// Persistent preferences must migrate before RemoteSchemeStore can create defaults.
do {
    try LegacyIdentityMigration.prepare()
} catch {
    FileHandle.standardError.write(Data("Keyline 设置迁移未完成，原始数据已保留。\n".utf8))
    let alert = NSAlert()
    alert.messageText = "无法迁移 Keyline 设置"
    alert.informativeText = "原始数据未被删除。请检查用户资料目录的写入权限后重试。"
    alert.runModal()
    exit(EXIT_FAILURE)
}
let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppController(schemeStore: RemoteSchemeStore()) }
app.delegate = delegate

// Convert SIGTERM (including `kill`/`pkill`) into a normal AppKit
// termination so Option and the CoreAudio IOProc are always released.
signal(SIGTERM, SIG_IGN)
let terminationSignal = DispatchSource.makeSignalSource(
    signal: SIGTERM,
    queue: .main
)
terminationSignal.setEventHandler {
    NSApp.terminate(nil)
}
terminationSignal.resume()

app.run()
