import Foundation
import KeylineHIDProtocol

/// Result of the helper's single privileged seize attempt. Classification is
/// pure so tests can cover 0xC1/0xC5/0xE2 and arbitrary codes without IOKit.
public enum HIDHelperManagerOpenResult: Equatable {
    case success
    case failure(HIDHelperWireFailure)

    public static func classify(_ result: Int32) -> HIDHelperManagerOpenResult {
        switch UInt32(bitPattern: result) {
        case 0x00000000:
            return .success
        case 0xE00002C1:
            return .failure(.managerNotPrivileged)
        case 0xE00002E2:
            return .failure(.managerNotPermitted)
        case 0xE00002C5:
            return .failure(.managerExclusiveAccess)
        default:
            return .failure(.managerOther(code: UInt32(bitPattern: result)))
        }
    }
}

public enum HIDHelperDeviceEvent: Equatable {
    case deviceConnected
    case deviceDisconnected
    case topologyChanged
    case matchFailed(HIDHelperWireFailure)
    case input(usagePage: UInt32, usage: UInt32, value: Int32)
    case report(reportID: UInt32, data: Data)
}

/// Minimal hardware boundary. The production implementation is the only code
/// allowed to touch IOKit; tests inject a state-only fake.
public protocol HIDHelperDeviceControlling: AnyObject {
    var onEvent: ((HIDHelperDeviceEvent) -> Void)? { get set }
    /// One seize attempt. On failure the implementation must leave no manager
    /// open; on success the manager remains seized until `stop()`.
    func start() -> HIDHelperManagerOpenResult
    func stop()
}

public enum HIDHelperConnectionRejection: Equatable {
    case unauthorized
    case busy

    public var label: String {
        switch self {
        case .unauthorized: return "unauthorized"
        case .busy: return "busy"
        }
    }
}

public enum HIDHelperConnectionAdmission: Equatable {
    case accepted
    case rejected(HIDHelperConnectionRejection)
}

/// Single authorized client gate. Authorization itself is evaluated by a
/// CodeSigning seam; this type only enforces one active connection at a time.
public final class HIDHelperConnectionGate {
    private let lock = NSLock()
    private var active = false

    public init() {}

    public var hasActiveClient: Bool {
        lock.withLock { active }
    }

    public func admit(authorized: Bool) -> HIDHelperConnectionAdmission {
        lock.withLock {
            guard authorized else { return .rejected(.unauthorized) }
            guard !active else { return .rejected(.busy) }
            active = true
            return .accepted
        }
    }

    public func close() {
        lock.withLock { active = false }
    }
}

/// Peer authorization policy with an injected validity evaluator so tests can
/// prove foreign/invalid callers are rejected without touching real processes.
public struct HIDHelperPeerAuthorization {
    public let requirementString: String?

    public init(identity: HIDHelperSigningIdentity?,
                expectedIdentifier: String = HIDHelperConstants.clientBundleIdentifier) {
        if let identity {
            requirementString = HIDHelperCodeSignatureRequirement.clientRequirement(
                bundleIdentifier: expectedIdentifier, identity: identity
            )
        } else {
            requirementString = nil
        }
    }

    public func authorize(pid: Int32, evaluate: (Int32, String) -> Bool) -> Bool {
        guard let requirementString, pid > 0 else { return false }
        return evaluate(pid, requirementString)
    }

    /// Audit-token authorization seam: the token identifies the guest task
    /// without a PID-reuse race between connection acceptance and validation.
    public func authorize(auditToken: Data, evaluate: (Data, String) -> Bool) -> Bool {
        guard let requirementString, !auditToken.isEmpty else { return false }
        return evaluate(auditToken, requirementString)
    }
}

/// Candidate helper file verification boundary. Production verifies the
/// staged Mach-O's code signature against the helper's own pinned certificate
/// identity and identifier; tests inject accept/reject results.
public protocol HIDHelperCandidateSignatureVerifying {
    func verifyCandidate(atPath path: String) -> Bool
}

public protocol HIDHelperUpdating: AnyObject {
    func begin(sessionID: UInt64, totalBytes: UInt32, version: String, expectedSHA256: String) -> HIDHelperWireFailure?
    func append(sessionID: UInt64, offset: UInt32, data: Data) -> HIDHelperWireFailure?
    func commit(sessionID: UInt64) -> Result<Void, HIDHelperWireFailure>
    func abort(sessionID: UInt64)
}

/// Default updater used by tests/standalone state machines: rejects updates so
/// there is no accidental write path when no privileged updater is installed.
public final class HIDHelperDisabledUpdater: HIDHelperUpdating {
    public init() {}
    public func begin(sessionID: UInt64, totalBytes: UInt32, version: String, expectedSHA256: String) -> HIDHelperWireFailure? {
        .updateWriteFailed
    }
    public func append(sessionID: UInt64, offset: UInt32, data: Data) -> HIDHelperWireFailure? {
        .updateWriteFailed
    }
    public func commit(sessionID: UInt64) -> Result<Void, HIDHelperWireFailure> {
        .failure(.updateWriteFailed)
    }
    public func abort(sessionID: UInt64) {}
}

/// Pure update transaction state used to validate chunk sequencing and to keep
/// old-helper rollback semantics testable without filesystem/root access.
public struct HIDHelperUpdateTransaction: Equatable {
    public struct Active: Equatable {
        public let sessionID: UInt64
        public let totalBytes: UInt32
        public let version: String
        public let expectedSHA256: String
        public var received: UInt32
    }

    public private(set) var active: Active?
    public init() {}

    public mutating func begin(sessionID: UInt64, totalBytes: UInt32, version: String,
                               expectedSHA256: String) -> HIDHelperWireFailure? {
        guard sessionID > 0, totalBytes > 0,
              totalBytes <= UInt32(HIDHelperConstants.maxHelperBinaryBytes),
              HIDHelperVersion.isValid(version),
              HIDHelperBinaryIdentity.validSHA256(expectedSHA256) else { return .invalidRequest }
        guard active == nil else { return .busy }
        active = Active(sessionID: sessionID, totalBytes: totalBytes, version: version,
                        expectedSHA256: expectedSHA256.lowercased(), received: 0)
        return nil
    }

    public mutating func append(sessionID: UInt64, offset: UInt32, data: Data) -> HIDHelperWireFailure? {
        guard var current = active, current.sessionID == sessionID else { return .sessionMismatch }
        guard !data.isEmpty, data.count <= HIDHelperConstants.maxUpdateChunkBytes else { return .invalidRequest }
        guard offset == current.received else { return .invalidRequest }
        let (next, overflow) = current.received.addingReportingOverflow(UInt32(data.count))
        guard !overflow, next <= current.totalBytes else { return .updateTooLarge }
        current.received = next
        active = current
        return nil
    }

    public mutating func finish(sessionID: UInt64) -> HIDHelperWireFailure? {
        guard let current = active, current.sessionID == sessionID else { return .sessionMismatch }
        guard current.received == current.totalBytes else { return .updateWriteFailed }
        return nil
    }

    public mutating func clear(sessionID: UInt64) -> HIDHelperWireFailure? {
        guard let current = active, current.sessionID == sessionID else { return .sessionMismatch }
        active = nil
        return nil
    }
}

/// Minimal state machine for the privileged helper. It never parses button
/// semantics: reports are forwarded byte-for-byte (within bounded size) to the
/// already test-covered app bridge, which owns all mapping behavior.
public final class HIDHelperService {
    public typealias Log = (String) -> Void
    public var onEvent: ((HIDHelperEvent) -> Void)?
    public var onUpdateCommitted: (() -> Void)?

    private let device: HIDHelperDeviceControlling
    private let updater: HIDHelperUpdating
    private let log: Log
    private var clientIsConnected = false
    private var activeSession: UInt64?
    private var activeUpdateSession: UInt64?
    private var captured = false
    private var reportCount: UInt64 = 0
    private var droppedReportCount: UInt64 = 0

    public init(device: HIDHelperDeviceControlling,
                updater: HIDHelperUpdating = HIDHelperDisabledUpdater(),
                log: @escaping Log = { _ in }) {
        self.device = device
        self.updater = updater
        self.log = log
        self.device.onEvent = { [weak self] event in self?.handle(deviceEvent: event) }
    }

    public var sessionForTesting: UInt64? { activeSession }
    public var updateSessionForTesting: UInt64? { activeUpdateSession }
    public var isCapturedForTesting: Bool { captured }
    public var reportCountForTesting: UInt64 { reportCount }
    public var droppedReportCountForTesting: UInt64 { droppedReportCount }

    public func clientConnected() {
        guard !clientIsConnected else { return }
        clientIsConnected = true
        log("[HID-HELPER] client connected")
    }

    public func clientDisconnected() {
        guard clientIsConnected else { return }
        releaseUpdate(reason: "clientDisconnected")
        releaseSession(reason: "clientDisconnected")
        clientIsConnected = false
        log("[HID-HELPER] client disconnected")
    }

    /// Synchronous cleanup for SIGTERM/SIGINT or explicit daemon shutdown.
    public func shutdown() {
        guard clientIsConnected || activeSession != nil || activeUpdateSession != nil else { return }
        releaseUpdate(reason: "shutdown")
        releaseSession(reason: "shutdown")
        clientIsConnected = false
        log("[HID-HELPER] shutdown complete")
    }

    public func handle(request: HIDHelperRequest) -> HIDHelperReply {
        guard clientIsConnected else {
            log("[HID-HELPER] request rejected reason=unauthorized")
            return .failed(sessionID: 0, failure: .unauthorized)
        }
        switch request {
        case .hello(let sessionID):
            guard sessionID > 0 else {
                log("[HID-HELPER] request rejected reason=invalidRequest")
                return .failed(sessionID: 0, failure: .invalidRequest)
            }
            log("[HID-HELPER] handshake protocol=\(HIDHelperConstants.protocolVersion) version=\(HIDHelperConstants.helperVersion)")
            return .helloAck(
                sessionID: sessionID,
                helperProtocolVersion: HIDHelperConstants.protocolVersion,
                helperVersion: HIDHelperConstants.helperVersion
            )
        case .startCapture(let sessionID):
            guard sessionID > 0 else {
                log("[HID-HELPER] request rejected reason=invalidRequest")
                return .failed(sessionID: 0, failure: .invalidRequest)
            }
            if activeUpdateSession != nil {
                log("[HID-HELPER] request rejected reason=busy mode=update")
                return .failed(sessionID: sessionID, failure: .busy)
            }
            if let activeSession {
                if activeSession == sessionID {
                    return .started(sessionID: sessionID)
                }
                log("[HID-HELPER] request rejected reason=busy mode=seize")
                return .failed(sessionID: sessionID, failure: .busy)
            }
            reportCount = 0
            droppedReportCount = 0
            let result = device.start()
            switch result {
            case .success:
                activeSession = sessionID
                captured = false
                log("[HID-HELPER] session started mode=seize")
                return .started(sessionID: sessionID)
            case .failure(let failure):
                log("[HID-HELPER] manager open failed reason=\(logDescription(failure)) mode=seize")
                return .failed(sessionID: sessionID, failure: failure)
            }
        case .stopCapture(let sessionID):
            guard sessionID > 0 else {
                log("[HID-HELPER] request rejected reason=invalidRequest")
                return .failed(sessionID: 0, failure: .invalidRequest)
            }
            guard let activeSession else {
                return .stopped(sessionID: sessionID)
            }
            guard activeSession == sessionID else {
                log("[HID-HELPER] request rejected reason=sessionMismatch")
                return .failed(sessionID: sessionID, failure: .sessionMismatch)
            }
            releaseSession(reason: "clientStop")
            return .stopped(sessionID: sessionID)
        case .updateBegin(let sessionID, let totalBytes, let version, let expectedSHA256):
            guard sessionID > 0 else {
                log("[HID-HELPER] request rejected reason=invalidRequest")
                return .failed(sessionID: 0, failure: .invalidRequest)
            }
            guard activeSession == nil, activeUpdateSession == nil else {
                log("[HID-HELPER] update rejected reason=busy")
                return .failed(sessionID: sessionID, failure: .busy)
            }
            if let failure = updater.begin(sessionID: sessionID, totalBytes: totalBytes,
                                           version: version, expectedSHA256: expectedSHA256) {
                log("[HID-HELPER] update begin rejected reason=\(failure.label) version=\(version)")
                return .failed(sessionID: sessionID, failure: failure)
            }
            activeUpdateSession = sessionID
            log("[HID-HELPER] update begin version=\(version) bytes=\(totalBytes)")
            return .updateAccepted(sessionID: sessionID)
        case .updateChunk(let sessionID, let offset, let data):
            guard activeUpdateSession == sessionID else {
                log("[HID-HELPER] update chunk rejected reason=sessionMismatch")
                return .failed(sessionID: sessionID, failure: .sessionMismatch)
            }
            if let failure = updater.append(sessionID: sessionID, offset: offset, data: data) {
                log("[HID-HELPER] update chunk rejected reason=\(failure.label)")
                releaseUpdate(reason: "chunkRejected")
                return .failed(sessionID: sessionID, failure: failure)
            }
            return .updateAccepted(sessionID: sessionID)
        case .updateCommit(let sessionID):
            guard activeUpdateSession == sessionID else {
                log("[HID-HELPER] update commit rejected reason=sessionMismatch")
                return .failed(sessionID: sessionID, failure: .sessionMismatch)
            }
            let result = updater.commit(sessionID: sessionID)
            activeUpdateSession = nil
            switch result {
            case .success:
                log("[HID-HELPER] update committed")
                DispatchQueue.main.async { [weak self] in self?.onUpdateCommitted?() }
                return .updateCommitted(sessionID: sessionID)
            case .failure(let failure):
                log("[HID-HELPER] update commit rejected reason=\(failure.label)")
                return .failed(sessionID: sessionID, failure: failure)
            }
        case .updateAbort(let sessionID):
            guard sessionID > 0 else {
                log("[HID-HELPER] request rejected reason=invalidRequest")
                return .failed(sessionID: 0, failure: .invalidRequest)
            }
            if activeUpdateSession == sessionID {
                releaseUpdate(reason: "clientAbort")
            }
            return .updateAborted(sessionID: sessionID)
        }
    }

    private func releaseUpdate(reason: String) {
        guard let sessionID = activeUpdateSession else { return }
        updater.abort(sessionID: sessionID)
        activeUpdateSession = nil
        log("[HID-HELPER] update aborted reason=\(reason)")
    }

    private func releaseSession(reason: String) {
        guard activeSession != nil else { return }
        device.stop()
        activeSession = nil
        captured = false
        log("[HID-HELPER] session stopped reason=\(reason) reports=\(reportCount) dropped=\(droppedReportCount)")
        reportCount = 0
        droppedReportCount = 0
    }

    private func handle(deviceEvent event: HIDHelperDeviceEvent) {
        guard let sessionID = activeSession else { return }
        switch event {
        case .deviceConnected:
            guard !captured else { return }
            captured = true
            onEvent?(.state(sessionID: sessionID, state: .captured))
            log("[HID-HELPER] state=captured mode=seize")
        case .deviceDisconnected:
            guard captured else { return }
            captured = false
            onEvent?(.state(sessionID: sessionID, state: .disconnected))
            log("[HID-HELPER] state=disconnected mode=seize")
        case .topologyChanged:
            guard captured else { return }
            onEvent?(.inputReset(sessionID: sessionID))
            log("[HID-HELPER] input reset reason=topologyChanged mode=seize")
        case .matchFailed(let failure):
            guard !captured else { return }
            onEvent?(.failed(sessionID: sessionID, failure: failure))
            log("[HID-HELPER] device match failed reason=\(logDescription(failure)) mode=seize")
        case .input(let usagePage, let usage, let value):
            guard usagePage >= 1, usagePage <= HIDHelperConstants.maxUsagePage,
                  usage >= 1, usage <= HIDHelperConstants.maxUsage else {
                dropReport(reason: "bounds")
                return
            }
            guard captured else {
                dropReport(reason: "notCaptured")
                return
            }
            reportCount += 1
            onEvent?(.input(sessionID: sessionID, usagePage: usagePage, usage: usage, value: value))
        case .report(let reportID, let data):
            guard reportID >= 1, reportID <= HIDHelperConstants.maxReportID,
                  !data.isEmpty, data.count <= HIDHelperConstants.maxReportBytes else {
                dropReport(reason: "bounds")
                return
            }
            guard captured else {
                dropReport(reason: "notCaptured")
                return
            }
            reportCount += 1
            onEvent?(.report(sessionID: sessionID, reportID: reportID, data: data))
        }
    }

    private func dropReport(reason: String) {
        droppedReportCount += 1
        if droppedReportCount == 1 {
            log("[HID-HELPER] report dropped reason=\(reason) mode=seize")
        }
    }

    private func logDescription(_ failure: HIDHelperWireFailure) -> String {
        if let code = failure.ioreturnHex {
            return "\(failure.label) code=\(code)"
        }
        return failure.label
    }
}
