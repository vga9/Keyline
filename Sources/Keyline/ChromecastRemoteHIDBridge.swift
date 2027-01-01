import ApplicationServices
import Foundation
import KeylineHIDHelperInstall
import KeylineHIDProtocol

/// Capture failure carried through the existing capture state, footer and badge.
enum HIDOpenFailure: Equatable {
    case notPrivileged
    case notPermitted
    case exclusiveAccess
    case helperUnavailable
    case helperApprovalRequired
    case helperNotInstalled
    case helperNeedsReinstall
    case helperNeedsUpdate
    case other(IOReturn)

    init(helperFailure: HIDHelperWireFailure) {
        switch helperFailure {
        case .managerNotPrivileged: self = .notPrivileged
        case .managerNotPermitted: self = .helperApprovalRequired
        case .managerExclusiveAccess, .busy: self = .exclusiveAccess
        case .managerOther(let code): self = .other(Int32(bitPattern: code))
        case .unauthorized, .invalidRequest, .sessionMismatch, .unsupportedVersion,
             .updateTooLarge, .updateVersionRejected, .updateSignatureRejected,
             .updateHashRejected, .updateArchitectureRejected, .updateWriteFailed:
            self = .helperUnavailable
        }
    }

    var result: IOReturn {
        switch self {
        case .notPrivileged, .helperUnavailable, .helperApprovalRequired,
             .helperNotInstalled, .helperNeedsReinstall, .helperNeedsUpdate:
            return kIOReturnNotPrivileged
        case .notPermitted: return kIOReturnNotPermitted
        case .exclusiveAccess: return kIOReturnExclusiveAccess
        case .other(let result): return result
        }
    }

    var label: String {
        switch self {
        case .helperUnavailable: return "helperUnavailable"
        case .helperApprovalRequired: return "helperApprovalRequired"
        case .helperNotInstalled: return "helperNotInstalled"
        case .helperNeedsReinstall: return "helperNeedsReinstall"
        case .helperNeedsUpdate: return "helperNeedsUpdate"
        case .notPrivileged: return "notPrivileged"
        case .notPermitted: return "notPermitted"
        case .exclusiveAccess: return "exclusiveAccess"
        case .other: return "other"
        }
    }

    var hexCode: String {
        switch self {
        case .notPrivileged, .notPermitted, .exclusiveAccess, .other:
            return Self.hex(result)
        default:
            return label
        }
    }

    /// ExclusiveAccess may be another Keyline instance or another HID consumer.
    var requiresOtherKeylineCheck: Bool { self == .exclusiveAccess }

    var isHelperRelated: Bool {
        switch self {
        case .helperUnavailable, .helperApprovalRequired, .helperNotInstalled,
             .helperNeedsReinstall, .helperNeedsUpdate:
            return true
        default:
            return false
        }
    }

    static func hex(_ result: IOReturn) -> String {
        String(format: "0x%08X", UInt32(bitPattern: result))
    }
}

enum HIDHelperFailureAction: Equatable {
    case installHelper
    case updateHelper
    case repairHelper
    case openInputMonitoring
}

enum HIDHelperAdminOperation: Equatable {
    case install, uninstall, repair, update
}

enum HIDHelperAdminFeedback: Equatable {
    case failed(HIDHelperAdminOperation, code: Int32)
}

/// Pure report decoder shared by the helper path and fixtures. It preserves
/// the established Chromecast Consumer report behavior byte-for-byte:
/// report ID 1, either `[1, usage]` or bare `[usage]`, with usage 0 as release.
/// All usage values are forwarded; there is no 8-usage allowlist.
enum HIDRemoteReportDecoder {
    enum Update: Equatable {
        case pressed(UInt8)
        case release
    }

    static func decode(reportID: UInt32, data: Data) -> Update? {
        data.withUnsafeBytes { raw in
            decode(reportID: reportID, bytes: raw.bindMemory(to: UInt8.self))
        }
    }

    static func decode(reportID: UInt32, bytes: UnsafeBufferPointer<UInt8>) -> Update? {
        guard reportID == 1, let byte = bytes.first else { return nil }
        let usage: UInt8
        if byte == 1 {
            guard bytes.count > 1 else { return nil }
            usage = bytes[1]
        } else {
            usage = byte
        }
        return usage == 0 ? .release : .pressed(usage)
    }
}

/// Unified root-helper capture for all matching G9N9N HID collections. The
/// ordinary app process never opens IOHIDManager or calls SeizeDevice; the
/// privileged helper owns exclusive capture for both Consumer- and
/// keyboard-class devices. Voice gestures remain on the independent ATVV
/// control channel. Main-run-loop use only.
final class ChromecastRemoteHIDBridge {
    static let vendorID = 0x18D1
    static let productID = 0x9450
    private static let matchSummary = "VID:0x18D1,PID:0x9450"

    private enum HelperPhase: Equatable {
        case idle
        case handshaking
        case starting(UInt64)
        case active(UInt64, captured: Bool)
        case updating

        var isRunning: Bool { self != .idle }

        var sessionID: UInt64? {
            switch self {
            case .starting(let sessionID), .active(let sessionID, _): return sessionID
            case .idle, .handshaking, .updating: return nil
            }
        }

        var isCaptured: Bool {
            guard case .active(_, let captured) = self else { return false }
            return captured
        }
    }

    private let emitButton: (RemoteButtonEdge) -> Void
    private let log: (String) -> Void
    private let helper: HIDHelperIntegration
    private var helperClient: (any HIDHelperClient)?
    private var helperClientGeneration = 0
    private var helperPhase: HelperPhase = .idle
    private var helperFailure: HIDOpenFailure?
    private var nextHelperSessionID: UInt64 = 0
    private var autoAdminUpdateAttempted = false
    private var adminActionInProgress = false
    private var adminActionToken = 0
    private var postUpdatePending = false
    private var postUpdateAttempts = 0
    private var postUpdateHealthDeadline: TimeInterval = 0
    private var updateDeferred = false
    private var automaticRetryAttempts = 0
    private var nextAutomaticRetryAt: TimeInterval = 0
    private var unknownInputCount = 0
    private var modifierInputCount = 0
    private var manualRepairRequired = false

    // Unified held-input ownership across legacy raw reports and structured
    // usage values. Multiple source usages may map to the same button identity.
    private var heldSources: [String: String] = [:]
    private var heldCounts: [String: Int] = [:]
    private var heldOrder: [String] = []
    private var rawHeldUsage: UInt8?

    var onConnectionChanged: ((Bool) -> Void)?
    var onAdminActionInProgressChanged: ((Bool) -> Void)?
    var onAdminFeedback: ((HIDHelperAdminFeedback) -> Void)?

    private struct AdminActionSnapshot {
        let wasRunning: Bool
        let priorFailure: HIDOpenFailure?
        let priorUpdateDeferred: Bool
    }

    init(emitButton: @escaping (RemoteButtonEdge) -> Void,
         helper: HIDHelperIntegration = .system,
         log: @escaping (String) -> Void = { print($0) }) {
        self.emitButton = emitButton
        self.helper = helper
        self.log = log
    }

    deinit {
        helperClient?.invalidate()
        helperClient = nil
    }

    var isRunning: Bool { helperPhase.isRunning || adminActionInProgress }
    var isAdminActionInProgress: Bool { adminActionInProgress }
    var isCapturing: Bool { helperPhase.isCaptured }
    var helperInstallationStatus: HIDHelperInstallationStatus { helper.installationStatus() }
    var captureState: HIDCaptureState {
        if isCapturing { return .captured }
        if let helperFailure { return .openFailed(helperFailure) }
        return .waiting
    }

    func start() {
        guard !isRunning, AXIsProcessTrusted(), PermissionRequestSupport.inputMonitoringGranted else { return }
        guard automaticRetryAllowed() else { return }
        beginStart()
    }

    /// Automatic retries are state-gated: actionable install/reinstall/update
    /// states wait for an explicit user action, and transport failures back off
    /// instead of re-attempting updates on every safety-timer tick.
    private func automaticRetryAllowed() -> Bool {
        if manualRepairRequired { return false }
        guard let failure = helperFailure else { return true }
        switch failure {
        case .helperNeedsUpdate, .helperNotInstalled, .helperNeedsReinstall, .helperApprovalRequired:
            return false
        case .helperUnavailable, .exclusiveAccess, .notPrivileged, .notPermitted, .other:
            let now = helper.now()
            guard now >= nextAutomaticRetryAt else { return false }
            automaticRetryAttempts += 1
            let base: TimeInterval = failure == .helperUnavailable ? 15 : 5
            let delay = min(base * pow(2, Double(max(0, automaticRetryAttempts - 1))), 120)
            nextAutomaticRetryAt = now + delay
            return true
        }
    }

    private func scheduleRetryGate(for failure: HIDOpenFailure) {
        switch failure {
        case .helperUnavailable, .exclusiveAccess, .notPrivileged, .notPermitted, .other:
            if automaticRetryAttempts == 0 { automaticRetryAttempts = 1 }
            let base: TimeInterval = failure == .helperUnavailable ? 15 : 5
            let delay = min(base * pow(2, Double(max(0, automaticRetryAttempts - 1))), 120)
            nextAutomaticRetryAt = helper.now() + delay
        case .helperNeedsUpdate, .helperNotInstalled, .helperNeedsReinstall, .helperApprovalRequired:
            nextAutomaticRetryAt = .infinity
        }
    }

    private func resetRetryState() {
        automaticRetryAttempts = 0
        nextAutomaticRetryAt = 0
    }

    private func beginStart() {
        helperFailure = nil
        guard helperClient == nil, helperPhase == .idle, !adminActionInProgress else { return }
        switch helper.installationStatus() {
        case .notInstalled:
            failHelper(.helperNotInstalled, reason: "notInstalled")
        case .incomplete:
            failHelper(.helperNeedsReinstall, reason: "incomplete")
        case .invalidSignature:
            failHelper(.helperNeedsReinstall, reason: "invalidSignature")
        case .current, .outdated:
            connectHelper()
        }
    }

    private func connectHelper() {
        guard helperClient == nil, helperPhase == .idle, !adminActionInProgress else { return }
        helperClientGeneration &+= 1
        let generation = helperClientGeneration
        let client = helper.makeClient(log)
        client.onEvent = { [weak self] event in
            self?.handleHelperClientEvent(event, generation: generation)
        }
        helperClient = client
        helperPhase = .handshaking
        helperFailure = nil
        log("[CAST-HID] requesting helper mode=root-helper match=\(Self.matchSummary)")
        client.handshake { [weak self] result in
            self?.helperHandshakeCompleted(generation: generation, result: result)
        }
    }

    private func helperHandshakeCompleted(
        generation: Int,
        result: Result<HIDHelperHandshake, HIDHelperClientFailure>
    ) {
        guard generation == helperClientGeneration, helperPhase == .handshaking else { return }
        switch result {
        case .success(let handshake):
            let evaluation = HIDHelperHandshakePolicy.evaluate(
                handshake: handshake,
                expectedProtocolVersion: HIDHelperConstants.protocolVersion,
                expectedHelperVersion: helper.expectedHelperVersion
            )
            switch evaluation {
            case .compatible:
                postUpdatePending = false
                postUpdateAttempts = 0
                postUpdateHealthDeadline = 0
                updateDeferred = false
                autoAdminUpdateAttempted = false
                manualRepairRequired = false
                resetRetryState()
                startHelperCapture(generation: generation)
            case .needsUpdate:
                if postUpdatePending {
                    // The new helper failed health confirmation and the watchdog
                    // restored the previous same-protocol helper. Keep capture
                    // usable and surface update through the explicit settings
                    // action rather than looping self-update attempts.
                    postUpdatePending = false
                    postUpdateAttempts = 0
                    postUpdateHealthDeadline = 0
                    updateDeferred = true
                    helperFailure = nil
                    log("[CAST-HID] helper update deferred mode=root-helper")
                    startHelperCapture(generation: generation)
                } else if updateDeferred {
                    // A cancelled administrator update restores the old helper
                    // without immediately re-prompting or self-updating again.
                    helperFailure = nil
                    startHelperCapture(generation: generation)
                } else {
                    beginSelfUpdate(from: handshake.helperVersion, generation: generation)
                }
            case .unsupportedProtocol, .invalidVersion:
                postUpdatePending = false
                postUpdateHealthDeadline = 0
                log("[CAST-HID] helper update required reason=protocolMismatch mode=root-helper")
                discardHelperClient()
                fallbackAdminUpdateOrFail(reason: "protocolMismatch")
            }
        case .failure(let clientFailure):
            discardHelperClient()
            handleHandshakeFailure(clientFailure)
        }
    }

    private func handleHandshakeFailure(_ failure: HIDHelperClientFailure) {
        if postUpdatePending, failure == .unavailable {
            handlePostUpdateHealthFailure()
            return
        }
        let status = helper.installationStatus()
        switch status {
        case .notInstalled:
            failHelper(.helperNotInstalled, reason: "notInstalled")
        case .incomplete:
            failHelper(.helperNeedsReinstall, reason: "incomplete")
        case .invalidSignature:
            failHelper(.helperNeedsReinstall, reason: "invalidSignature")
        case .outdated:
            fallbackAdminUpdateOrFail(reason: "handshakeFailed")
        case .current:
            switch failure {
            case .rejected(.unsupportedVersion), .rejected(.invalidRequest):
                fallbackAdminUpdateOrFail(reason: "protocolMismatch")
            case .rejected(let wireFailure):
                let mapped = HIDOpenFailure(helperFailure: wireFailure)
                if mapped == .helperUnavailable {
                    log("[CAST-HID] helper unavailable reason=\(helperFailureDescription(wireFailure)) mode=root-helper")
                }
                failHelper(mapped, reason: helperFailureDescription(wireFailure))
            case .unavailable:
                failHelper(.helperUnavailable, reason: "connectionFailed")
            }
        }
    }

    private func handlePostUpdateHealthFailure() {
        guard postUpdatePending else { return }
        postUpdateAttempts += 1
        let now = helper.now()
        // Log sparsely so persistent failures over the watchdog window do not
        // flood logs; the repair state below logs the final timeout once.
        if postUpdateAttempts == 1 || postUpdateAttempts % 5 == 0 {
            log("[CAST-HID] helper update health retry attempt=\(postUpdateAttempts) mode=root-helper")
        }
        // Keep retrying across the watchdog rollback window. A quickly
        // crashing candidate exhausts a handful of attempts in seconds, but the
        // detached watchdog only restores the old helper after the health
        // confirmation timeout; retries must continue until then so the old
        // helper is discovered again instead of entering permanent manual repair.
        if now < postUpdateHealthDeadline {
            helper.scheduleReconnect(HIDHelperUpdateTiming.postUpdateHealthRetryInterval) { [weak self] in
                guard let self, self.postUpdatePending, !self.adminActionInProgress, !self.isRunning else { return }
                self.beginStart()
            }
            return
        }
        postUpdatePending = false
        postUpdateAttempts = 0
        postUpdateHealthDeadline = 0
        autoAdminUpdateAttempted = true
        manualRepairRequired = true
        log("[CAST-HID] helper update failed reason=healthTimeout mode=root-helper")
        failHelper(.helperUnavailable, reason: "updateHealthFailed")
    }

    private func startHelperCapture(generation: Int) {
        guard generation == helperClientGeneration, helperPhase == .handshaking,
              let client = helperClient else { return }
        nextHelperSessionID &+= 1
        if nextHelperSessionID == 0 { nextHelperSessionID = 1 }
        let sessionID = nextHelperSessionID
        helperPhase = .starting(sessionID)
        log("[CAST-HID] helper handshake ok mode=root-helper")
        client.start(sessionID: sessionID) { [weak self] result in
            self?.helperStartCompleted(sessionID: sessionID, generation: generation, result: result)
        }
    }

    private func helperStartCompleted(
        sessionID: UInt64,
        generation: Int,
        result: Result<Void, HIDHelperClientFailure>
    ) {
        guard generation == helperClientGeneration,
              case .starting(let current) = helperPhase,
              current == sessionID else { return }
        switch result {
        case .success:
            helperPhase = .active(sessionID, captured: false)
            helperFailure = nil
            log("[CAST-HID] helper waiting for Chromecast Remote")
        case .failure(let clientFailure):
            discardHelperClient()
            let failure: HIDOpenFailure
            let reason: String
            switch clientFailure {
            case .unavailable:
                failure = .helperUnavailable
                reason = "connectionFailed"
            case .rejected(let wireFailure):
                failure = HIDOpenFailure(helperFailure: wireFailure)
                reason = helperFailureDescription(wireFailure)
            }
            failHelper(failure, reason: reason)
        }
    }

    private func beginSelfUpdate(from currentVersion: String, generation: Int) {
        guard generation == helperClientGeneration, helperPhase == .handshaking,
              let client = helperClient else { return }
        guard HIDHelperUpdatePolicy.supportsProtectedSelfUpdate(helperVersion: currentVersion) else {
            log("[CAST-HID] helper self-update blocked reason=unprotectedOldHelper mode=root-helper")
            if autoAdminUpdateAttempted {
                discardHelperClient()
                failHelper(.helperNeedsUpdate, reason: "unprotectedOldHelper")
            } else {
                // Keep the handshake state so performAdminAction captures
                // wasRunning=true and can restore it if admin auth is cancelled.
                fallbackAdminUpdateOrFail(reason: "unprotectedOldHelper")
            }
            return
        }
        guard let candidate = helper.loadUpdateCandidate(),
              candidate.version == helper.expectedHelperVersion,
              HIDHelperBinaryIdentity.validSHA256(candidate.sha256),
              candidate.sha256.lowercased() == HIDHelperBinaryIdentity.sha256Hex(candidate.data).lowercased(),
              HIDHelperVersion.isNewer(candidate.version, than: currentVersion) else {
            log("[CAST-HID] helper self-update unavailable reason=candidate mode=root-helper")
            discardHelperClient()
            fallbackAdminUpdateOrFail(reason: "updateCandidateInvalid")
            return
        }
        helperPhase = .updating
        log("[CAST-HID] updating helper from=\(currentVersion) to=\(candidate.version) mode=root-helper")
        client.performSelfUpdate(candidate) { [weak self] result in
            self?.helperSelfUpdateCompleted(generation: generation, result: result)
        }
    }

    private func helperSelfUpdateCompleted(
        generation: Int,
        result: Result<Void, HIDHelperClientFailure>
    ) {
        guard generation == helperClientGeneration, helperPhase == .updating else { return }
        switch result {
        case .success:
            discardHelperClient()
            postUpdatePending = true
            postUpdateAttempts = 0
            postUpdateHealthDeadline = helper.now() + HIDHelperUpdateTiming.postUpdateHealthRetryWindow
            helperFailure = nil
            log("[CAST-HID] helper updated to=\(helper.expectedHelperVersion) mode=root-helper")
            helper.scheduleReconnect(HIDHelperUpdateTiming.postUpdateReconnectDelay) { [weak self] in
                guard let self, !self.adminActionInProgress, !self.isRunning else { return }
                self.beginStart()
            }
        case .failure(let failure):
            discardHelperClient()
            postUpdatePending = false
            postUpdateHealthDeadline = 0
            log("[CAST-HID] helper self-update failed reason=\(clientFailureReason(failure)) mode=root-helper")
            fallbackAdminUpdateOrFail(reason: "selfUpdateFailed")
        }
    }

    private func fallbackAdminUpdateOrFail(reason: String) {
        if !autoAdminUpdateAttempted {
            autoAdminUpdateAttempted = true
            log("[CAST-HID] helper update required reason=\(reason) mode=root-helper")
            performAdminAction(.update)
        } else {
            failHelper(.helperNeedsUpdate, reason: reason)
        }
    }

    func performHelperAction(_ action: HIDHelperFailureAction) {
        switch action {
        case .installHelper:
            performAdminAction(.install)
        case .updateHelper:
            performAdminAction(.update)
        case .repairHelper:
            repairHelper()
        case .openInputMonitoring:
            break
        }
    }

    /// Explicit repair/reinstall entry: bypasses the "already current" skip so
    /// a helper whose files look current but whose LaunchDaemon is not loaded,
    /// crashed, or is otherwise unavailable can be reinstalled.
    func repairHelper() {
        performAdminAction(.install, force: true)
    }

    func performAdminAction(_ action: HIDHelperInstallAction) {
        performAdminAction(action, force: false)
    }

    private func performAdminAction(_ action: HIDHelperInstallAction, force: Bool) {
        guard !adminActionInProgress else { return }
        if action == .install || action == .update, !force {
            let status = helper.installationStatus()
            if status.isCurrent {
                // Idempotent: an already-current helper needs no authorization
                // dialog; simply reconnect if the bridge is idle.
                if helperClient == nil, helperPhase == .idle, !isRunning {
                    beginStart()
                }
                return
            }
        }
        let operation: HIDHelperAdminOperation
        if force && action == .install { operation = .repair }
        else {
            switch action {
            case .install: operation = .install
            case .update: operation = .update
            case .uninstall: operation = .uninstall
            }
        }
        let snapshot = AdminActionSnapshot(
            wasRunning: helperPhase.isRunning,
            priorFailure: helperFailure,
            priorUpdateDeferred: updateDeferred
        )
        let wasCaptured = isCapturing
        discardHelperClient()
        releaseAllHeldInputs()
        if wasCaptured { onConnectionChanged?(false) }
        helperFailure = nil
        postUpdatePending = false
        postUpdateAttempts = 0
        postUpdateHealthDeadline = 0
        updateDeferred = false
        autoAdminUpdateAttempted = false
        manualRepairRequired = false
        resetRetryState()
        adminActionInProgress = true
        onAdminActionInProgressChanged?(true)
        adminActionToken &+= 1
        let token = adminActionToken
        let label = action == .install ? "install" : (action == .update ? "update" : "uninstall")
        log("[CAST-HID] helper admin action=\(label) mode=root-helper")
        helper.runAdminAction(action) { [weak self] outcome in
            guard let self, self.adminActionInProgress, self.adminActionToken == token else { return }
            self.adminActionInProgress = false
            switch outcome {
            case .success:
                self.log("[CAST-HID] helper admin completed action=\(label)")
                if action == .uninstall {
                    self.failHelper(.helperNotInstalled, reason: "uninstalled")
                } else {
                    if action == .update {
                        // The admin-authorized installer keeps a pending
                        // journal and detached rollback watchdog until the new
                        // helper confirms health. Retry across that window so a
                        // failed start can recover to the previous helper.
                        self.postUpdatePending = true
                        self.postUpdateAttempts = 0
                        self.postUpdateHealthDeadline = self.helper.now()
                            + HIDHelperUpdateTiming.postUpdateHealthRetryWindow
                    }
                    self.helper.scheduleReconnect(HIDHelperUpdateTiming.postUpdateReconnectDelay) { [weak self] in
                        guard let self, !self.isRunning else { return }
                        self.beginStart()
                    }
                }
            case .cancelled:
                self.log("[CAST-HID] helper admin cancelled action=\(label)")
                self.restoreAfterAdminCancellation(snapshot: snapshot, operation: operation)
            case .failed(let code):
                self.log("[CAST-HID] helper admin failed action=\(label) reason=adminFailed code=\(code)")
                self.handleAdminFailure(snapshot: snapshot, operation: operation, code: code)
            }
            // Report completion only after the bridge outcome is applied so
            // observers can immediately push the settled installation status
            // and capture state instead of waiting for the reconnect timer.
            self.onAdminActionInProgressChanged?(false)
        }
    }

    private func installedLike(_ status: HIDHelperInstallationStatus) -> Bool {
        switch status {
        case .current, .outdated: return true
        default: return false
        }
    }

    private func restoreAfterAdminCancellation(snapshot: AdminActionSnapshot,
                                               operation: HIDHelperAdminOperation) {
        let status = helper.installationStatus()
        switch operation {
        case .uninstall:
            restoreInstalledHelper(snapshot: snapshot, status: status, fallback: .helperNotInstalled)
        case .update:
            if snapshot.wasRunning, installedLike(status) {
                reconnectRestoredHelper(snapshot: snapshot, updateDeferredIfOutdated: true)
            } else {
                restoreFailureWithoutLog(snapshot.priorFailure
                    ?? failureForRestore(snapshot: snapshot, status: status, fallback: .helperNeedsUpdate))
            }
        case .repair:
            if snapshot.wasRunning, installedLike(status) {
                reconnectRestoredHelper(snapshot: snapshot, updateDeferredIfOutdated: true)
            } else {
                restoreFailureWithoutLog(snapshot.priorFailure
                    ?? failureForRestore(snapshot: snapshot, status: status, fallback: .helperUnavailable))
            }
        case .install:
            if installedLike(status) {
                reconnectRestoredHelper(snapshot: snapshot, updateDeferredIfOutdated: true)
            } else {
                restoreFailureWithoutLog(snapshot.priorFailure
                    ?? failureForRestore(snapshot: snapshot, status: status, fallback: .helperNotInstalled))
            }
        }
    }

    private func handleAdminFailure(snapshot: AdminActionSnapshot,
                                    operation: HIDHelperAdminOperation,
                                    code: Int32) {
        switch operation {
        case .uninstall:
            restoreInstalledHelper(snapshot: snapshot, status: helper.installationStatus(),
                                   fallback: .helperNotInstalled)
        case .install:
            failHelper(.helperNotInstalled, reason: "adminFailed")
        case .repair:
            failHelper(.helperUnavailable, reason: "adminFailed")
        case .update:
            failHelper(.helperNeedsUpdate, reason: "adminFailed")
        }
        onAdminFeedback?(.failed(operation, code: code))
    }

    private func restoreInstalledHelper(snapshot: AdminActionSnapshot,
                                        status: HIDHelperInstallationStatus,
                                        fallback: HIDOpenFailure) {
        if installedLike(status) {
            reconnectRestoredHelper(snapshot: snapshot, updateDeferredIfOutdated: true)
        } else {
            restoreFailureWithoutLog(failureForRestore(snapshot: snapshot, status: status, fallback: fallback))
        }
    }

    private func failureForRestore(snapshot: AdminActionSnapshot,
                                   status: HIDHelperInstallationStatus,
                                   fallback: HIDOpenFailure) -> HIDOpenFailure {
        switch status {
        case .notInstalled: return .helperNotInstalled
        case .incomplete, .invalidSignature: return .helperNeedsReinstall
        case .outdated: return snapshot.priorFailure ?? .helperNeedsUpdate
        case .current: return snapshot.priorFailure ?? fallback
        }
    }

    private func reconnectRestoredHelper(snapshot: AdminActionSnapshot,
                                         updateDeferredIfOutdated: Bool) {
        helperFailure = nil
        postUpdatePending = false
        postUpdateAttempts = 0
        postUpdateHealthDeadline = 0
        manualRepairRequired = false
        resetRetryState()
        updateDeferred = updateDeferredIfOutdated || snapshot.priorUpdateDeferred
        beginStart()
    }

    private func restoreFailureWithoutLog(_ failure: HIDOpenFailure) {
        helperFailure = failure
        scheduleRetryGate(for: failure)
        onConnectionChanged?(false)
    }

    func stop() {
        let didCapture = isCapturing
        let sessionID = helperPhase.sessionID
        let client = helperClient
        helperClient = nil
        helperClientGeneration &+= 1
        helperPhase = .idle
        let wasAdminActionInProgress = adminActionInProgress
        adminActionInProgress = false
        if wasAdminActionInProgress { onAdminActionInProgressChanged?(false) }
        adminActionToken &+= 1
        helperFailure = nil
        postUpdatePending = false
        postUpdateAttempts = 0
        postUpdateHealthDeadline = 0
        updateDeferred = false
        autoAdminUpdateAttempted = false
        manualRepairRequired = false
        resetRetryState()
        if let client {
            if let sessionID {
                client.stop(sessionID: sessionID) {}
            } else {
                client.invalidate()
            }
        }
        releaseAllHeldInputs()
        if didCapture { onConnectionChanged?(false) }
    }

    private func discardHelperClient() {
        let client = helperClient
        helperClient = nil
        helperClientGeneration &+= 1
        helperPhase = .idle
        client?.invalidate()
    }

    private func failHelper(_ failure: HIDOpenFailure, reason: String) {
        helperFailure = failure
        scheduleRetryGate(for: failure)
        if failure == .helperUnavailable || failure == .helperApprovalRequired
            || failure == .helperNotInstalled || failure == .helperNeedsReinstall
            || failure == .helperNeedsUpdate {
            log("[CAST-HID] helper unavailable reason=\(reason) mode=root-helper")
        } else {
            log("[CAST-HID] helper capture failed: reason=\(reason) mode=root-helper")
        }
        onConnectionChanged?(false)
    }

    private func handleHelperClientEvent(_ event: HIDHelperClientEvent, generation: Int) {
        guard generation == helperClientGeneration else { return }
        switch event {
        case .connectionLost:
            discardHelperClient()
            releaseAllHeldInputs()
            postUpdatePending = false
            postUpdateHealthDeadline = 0
            helperFailure = .helperUnavailable
            scheduleRetryGate(for: .helperUnavailable)
            log("[CAST-HID] helper connection lost mode=root-helper")
            onConnectionChanged?(false)
        case .event(let helperEvent):
            handleHelperEvent(helperEvent)
        }
    }

    private func handleHelperEvent(_ event: HIDHelperEvent) {
        switch event {
        case .state(let sessionID, let state):
            if case .starting(let current) = helperPhase,
               current == sessionID, state == .captured {
                // A matching event can only precede the started reply if XPC
                // reorders callbacks; keep the captured transition instead of
                // waiting forever for the reply to change phase.
                helperPhase = .active(current, captured: true)
                helperFailure = nil
                log("[CAST-HID] connected VID=0x18d1 PID=0x9450 mode=root-helper")
                onConnectionChanged?(true)
                return
            }
            guard case .active(let current, let captured) = helperPhase,
                  current == sessionID else { return }
            switch state {
            case .captured:
                guard !captured else { return }
                helperPhase = .active(current, captured: true)
                helperFailure = nil
                resetRetryState()
                log("[CAST-HID] connected VID=0x18d1 PID=0x9450 mode=root-helper")
                onConnectionChanged?(true)
            case .disconnected:
                guard captured else { return }
                helperPhase = .active(current, captured: false)
                releaseAllHeldInputs()
                log("[CAST-HID] disconnected mode=root-helper")
                onConnectionChanged?(false)
            }
        case .inputReset(let sessionID):
            guard case .active(let current, let captured) = helperPhase,
                  current == sessionID, captured else { return }
            releaseAllHeldInputs()
            log("[CAST-HID] helper input reset reason=topologyChanged mode=root-helper")
        case .report(let sessionID, let reportID, let data):
            guard case .active(let current, _) = helperPhase,
                  current == sessionID else { return }
            handleReport(reportID: reportID, bytes: data)
        case .input(let sessionID, let usagePage, let usage, let value):
            guard case .active(let current, _) = helperPhase,
                  current == sessionID else { return }
            handleStructuredInput(usagePage: usagePage, usage: usage, value: value)
        case .failed(let sessionID, let wireFailure):
            guard case .active(let current, let captured) = helperPhase,
                  current == sessionID, !captured else { return }
            let failure = HIDOpenFailure(helperFailure: wireFailure)
            helperFailure = failure
            scheduleRetryGate(for: failure)
            log("[CAST-HID] helper device match failed: reason=\(helperFailureDescription(wireFailure)) mode=root-helper")
            onConnectionChanged?(false)
        }
    }

    private func helperFailureDescription(_ failure: HIDHelperWireFailure) -> String {
        if let code = failure.ioreturnHex {
            return "\(failure.label) code=\(code)"
        }
        return failure.label
    }

    private func clientFailureReason(_ failure: HIDHelperClientFailure) -> String {
        switch failure {
        case .unavailable: return "unavailable"
        case .rejected(let wireFailure): return helperFailureDescription(wireFailure)
        }
    }

    #if DEBUG
    func startForTesting() {
        guard !isRunning else { return }
        guard automaticRetryAllowed() else { return }
        beginStart()
    }
    func performAdminActionForTesting(_ action: HIDHelperInstallAction) {
        performAdminAction(action)
    }
    func repairHelperForTesting() {
        repairHelper()
    }
    var openFailureForTesting: HIDOpenFailure? { helperFailure }
    var captureStateForTesting: HIDCaptureState { captureState }
    var heldButtonsForTesting: [String] { heldOrder }
    var unknownInputCountForTesting: Int { unknownInputCount }
    var modifierInputCountForTesting: Int { modifierInputCount }
    var updateDeferredForTesting: Bool { updateDeferred }
    var manualRepairRequiredForTesting: Bool { manualRepairRequired }
    var postUpdateAttemptsForTesting: Int { postUpdateAttempts }
    var isAdminActionInProgressForTesting: Bool { adminActionInProgress }

    func handleReport(reportID: UInt32, data: Data) {
        apply(HIDRemoteReportDecoder.decode(reportID: reportID, data: data))
    }
    func handleInput(usagePage: UInt32, usage: UInt32, value: Int32) {
        applyInput(usagePage: usagePage, usage: usage, value: value)
    }
    #endif

    private func handleReport(reportID: UInt32, bytes: Data) {
        apply(HIDRemoteReportDecoder.decode(reportID: reportID, data: bytes))
    }

    private func apply(_ update: HIDRemoteReportDecoder.Update?) {
        guard let update else { return }
        switch update {
        case .pressed(let usage): updateRawUsage(usage)
        case .release: updateRawUsage(nil)
        }
    }

    private func updateRawUsage(_ next: UInt8?) {
        let previous = rawHeldUsage
        guard previous != next else { return }
        if previous != nil { releaseSource("raw") }
        rawHeldUsage = next
        if let next { pressButton(String(format: "%02X", next), source: "raw") }
    }

    private func handleStructuredInput(usagePage: UInt32, usage: UInt32, value: Int32) {
        applyInput(usagePage: usagePage, usage: usage, value: value)
    }

    private func applyInput(usagePage: UInt32, usage: UInt32, value: Int32) {
        let source = "u:\(usagePage):\(usage)"
        if value == 0 {
            releaseSource(source)
            return
        }
        guard value > 0 else { return }
        switch HIDRemoteUsageDecoder.classify(usagePage: usagePage, usage: usage) {
        case .button(let buttonID):
            pressButton(buttonID, source: source)
        case .modifier:
            modifierInputCount += 1
        case .unsupported:
            unknownInputCount += 1
            if unknownInputCount == 1 {
                log("[CAST-HID] helper input ignored reason=unsupportedUsage mode=root-helper")
            }
        }
    }

    private func pressButton(_ buttonID: String, source: String) {
        guard heldSources[source] == nil else { return }
        heldSources[source] = buttonID
        let count = (heldCounts[buttonID] ?? 0) + 1
        heldCounts[buttonID] = count
        if count == 1 {
            heldOrder.append(buttonID)
            emit(buttonID, down: true)
        }
    }

    private func releaseSource(_ source: String) {
        guard let buttonID = heldSources.removeValue(forKey: source) else { return }
        let count = max((heldCounts[buttonID] ?? 1) - 1, 0)
        if count == 0 {
            heldCounts.removeValue(forKey: buttonID)
            heldOrder.removeAll { $0 == buttonID }
            emit(buttonID, down: false)
        } else {
            heldCounts[buttonID] = count
        }
    }

    private func releaseAllHeldInputs() {
        let buttons = heldOrder.reversed()
        heldSources.removeAll()
        heldCounts.removeAll()
        heldOrder.removeAll()
        rawHeldUsage = nil
        for buttonID in buttons {
            emit(buttonID, down: false)
        }
    }

    private func emit(_ buttonID: String, down: Bool) {
        emitButton(RemoteButtonEdge(remote: .chromecast, button: buttonID, down: down))
    }
}
