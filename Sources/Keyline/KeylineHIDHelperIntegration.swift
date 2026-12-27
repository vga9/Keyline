import Darwin
import Foundation
import KeylineHIDHelperInstall
import KeylineHIDProtocol
import Security

// MARK: - Production installation probe and resources

enum HIDHelperLocalSignature {
    static func requirement(identifier: String) -> SecRequirement? {
        let identity = HIDHelperSelfSignature.currentIdentity()
        guard let text = HIDHelperCodeSignatureRequirement.trustRequirement(
            identifier: identifier, identity: identity
        ) else { return nil }
        var parsed: SecRequirement?
        return SecRequirementCreateWithString(text as CFString, [], &parsed) == errSecSuccess ? parsed : nil
    }

    static func verifyStaticCode(path: String, requirement: SecRequirement) -> Bool {
        var staticCode: SecStaticCode?
        let url = URL(fileURLWithPath: path) as CFURL
        guard SecStaticCodeCreateWithPath(url, [], &staticCode) == errSecSuccess,
              let staticCode else { return false }
        return SecStaticCodeCheckValidity(staticCode, [], requirement) == errSecSuccess
    }

    static func currentLeafSHA1() -> String? {
        guard let leaf = HIDHelperSelfSignature.currentIdentity().leafCertificateSHA1,
              HIDHelperCodeSignatureRequirement.validLeafSHA1(leaf) else { return nil }
        return leaf
    }
}

enum HIDHelperSystemResources {
    static func bundleURL() -> URL { Bundle.main.bundleURL }

    static func helperURL() -> URL {
        bundleURL().appendingPathComponent(HIDHelperInstallResources.bundledHelperRelativePath)
    }

    static func plistURL() -> URL {
        bundleURL().appendingPathComponent(HIDHelperInstallResources.bundledPlistRelativePath)
    }

    static func installerURL() -> URL {
        bundleURL().appendingPathComponent(HIDHelperInstallResources.bundledInstallerRelativePath)
    }

    static func regularFile(_ url: URL) -> Bool {
        var info = stat()
        guard url.path.withCString({ lstat($0, &info) }) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFREG
    }

    static func bundledHelperIsValid() -> Bool {
        guard regularFile(helperURL()),
              let requirement = HIDHelperLocalSignature.requirement(
                  identifier: HIDHelperConstants.helperBundleIdentifier
              ),
              let inspection = HIDHelperBinaryIdentity.inspect(path: helperURL().path),
              inspection.markerVersion == HIDHelperConstants.helperVersion,
              inspection.isARM64Executable else { return false }
        return HIDHelperLocalSignature.verifyStaticCode(path: helperURL().path, requirement: requirement)
    }

    static func bundledInstallerIsValid() -> Bool {
        guard regularFile(installerURL()),
              let requirement = HIDHelperLocalSignature.requirement(
                  identifier: HIDHelperConstants.installerBundleIdentifier
              ) else { return false }
        return HIDHelperLocalSignature.verifyStaticCode(path: installerURL().path, requirement: requirement)
    }
}

enum HIDHelperSystemProbe {
    static func status(expectedVersion: String = HIDHelperConstants.helperVersion) -> HIDHelperInstallationStatus {
        let probe = HIDHelperInstallProbe(locations: .system) { path in
            guard let requirement = HIDHelperLocalSignature.requirement(
                identifier: HIDHelperConstants.helperBundleIdentifier
            ) else { return false }
            return HIDHelperLocalSignature.verifyStaticCode(path: path, requirement: requirement)
        }
        return probe.status(expectedVersion: expectedVersion)
    }
}

final class HIDHelperSystemAdminInstaller {
    static let shared = HIDHelperSystemAdminInstaller()

    private let runner: HIDHelperAdminCommandRunning
    private let queue = DispatchQueue(label: "local.keyline.mac.hid-helper-installer", qos: .userInitiated)

    init(runner: HIDHelperAdminCommandRunning = HIDHelperProcessAdminRunner()) {
        self.runner = runner
    }

    func run(_ action: HIDHelperInstallAction, completion: @escaping (HIDHelperAdminOutcome) -> Void) {
        queue.async { [runner] in
            guard HIDHelperSystemResources.bundledInstallerIsValid() else {
                DispatchQueue.main.async { completion(.failed(code: -2)) }
                return
            }
            let appPath = HIDHelperSystemResources.bundleURL().path
            guard let leafSHA1 = HIDHelperLocalSignature.currentLeafSHA1() else {
                DispatchQueue.main.async { completion(.failed(code: -3)) }
                return
            }
            switch action {
            case .uninstall:
                do {
                    let command = try HIDHelperAdminCommandBuilder.uninstall(
                        appPath: appPath, certificateSHA1: leafSHA1
                    )
                    runner.run(command) { outcome in
                        DispatchQueue.main.async { completion(outcome) }
                    }
                } catch {
                    DispatchQueue.main.async { completion(.failed(code: -2)) }
                }
            case .install, .update:
                self.runInstallOrUpdate(action: action, appPath: appPath,
                                        certificateSHA1: leafSHA1, completion: completion)
            }
        }
    }

    private func runInstallOrUpdate(action: HIDHelperInstallAction,
                                    appPath: String,
                                    certificateSHA1: String,
                                    completion: @escaping (HIDHelperAdminOutcome) -> Void) {
        guard HIDHelperSystemResources.bundledHelperIsValid(),
              let helperData = try? Data(contentsOf: HIDHelperSystemResources.helperURL()),
              let inspection = HIDHelperBinaryIdentity.inspect(data: helperData),
              inspection.markerVersion == HIDHelperConstants.helperVersion,
              inspection.isARM64Executable else {
            DispatchQueue.main.async { completion(.failed(code: -4)) }
            return
        }
        do {
            let command = try HIDHelperAdminCommandBuilder.install(
                appPath: appPath,
                certificateSHA1: certificateSHA1,
                version: HIDHelperConstants.helperVersion,
                helperSHA256: inspection.sha256
            )
            runner.run(command) { outcome in
                DispatchQueue.main.async { completion(outcome) }
            }
        } catch {
            DispatchQueue.main.async { completion(.failed(code: -4)) }
        }
    }
}

// MARK: - App integration boundary

struct HIDHelperIntegration {
    var installationStatus: () -> HIDHelperInstallationStatus
    var expectedHelperVersion: String
    var makeClient: (@escaping (String) -> Void) -> any HIDHelperClient
    var loadUpdateCandidate: () -> HIDHelperUpdateCandidate?
    var runAdminAction: (HIDHelperInstallAction, @escaping (HIDHelperAdminOutcome) -> Void) -> Void
    var scheduleReconnect: (TimeInterval, @escaping () -> Void) -> Void
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    static let system = HIDHelperIntegration(
        installationStatus: { HIDHelperSystemProbe.status() },
        expectedHelperVersion: HIDHelperConstants.helperVersion,
        makeClient: { log in XPCKeylineHIDHelperClient(log: log) },
        loadUpdateCandidate: {
            guard let data = try? Data(contentsOf: HIDHelperSystemResources.helperURL()),
                  let inspection = HIDHelperBinaryIdentity.inspect(data: data),
                  inspection.markerVersion == HIDHelperConstants.helperVersion,
                  inspection.isARM64Executable,
                  HIDHelperSystemResources.bundledHelperIsValid() else { return nil }
            return HIDHelperUpdateCandidate(
                version: HIDHelperConstants.helperVersion,
                data: data,
                sha256: inspection.sha256
            )
        },
        runAdminAction: { action, completion in
            HIDHelperSystemAdminInstaller.shared.run(action, completion: completion)
        },
        scheduleReconnect: { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    )
}

// MARK: - Real app-side XPC client

/// Real app-side XPC client. Only bounded versioned Data is exchanged; the
/// helper is validated with the same certificate identity requirement before
/// activation. A helper update is streamed in bounded chunks and verified by
/// the running helper before it atomically replaces itself.
final class XPCKeylineHIDHelperClient: NSObject, HIDHelperClient, HIDHelperClientProtocol {
    var onEvent: ((HIDHelperClientEvent) -> Void)?

    private static let handshakeSessionID: UInt64 = UInt64.max
    private static let updateSessionID: UInt64 = UInt64.max - 1

    private let log: (String) -> Void
    private let startTimeout: TimeInterval
    private let stopTimeout: TimeInterval
    private let updateTimeout: TimeInterval
    private var connection: NSXPCConnection?
    private var generation = 0
    private var activeSession: UInt64?
    private var pendingHandshake: ((Result<HIDHelperHandshake, HIDHelperClientFailure>) -> Void)?
    private var handshakeTimeoutItem: DispatchWorkItem?
    private var pendingStart: [UInt64: (Result<Void, HIDHelperClientFailure>) -> Void] = [:]
    private var startTimeouts: [UInt64: DispatchWorkItem] = [:]
    private var pendingUpdate: ((Result<Void, HIDHelperClientFailure>) -> Void)?
    private var updateTimeoutItem: DispatchWorkItem?
    private var stopCompletion: (() -> Void)?
    private var stopTimeoutItem: DispatchWorkItem?
    private var invalidatingIntentionally = false

    init(log: @escaping (String) -> Void = { _ in },
         startTimeout: TimeInterval = 5,
         stopTimeout: TimeInterval = 2,
         updateTimeout: TimeInterval = 30) {
        self.log = log
        self.startTimeout = startTimeout
        self.stopTimeout = stopTimeout
        self.updateTimeout = updateTimeout
    }

    func handshake(completion: @escaping (Result<HIDHelperHandshake, HIDHelperClientFailure>) -> Void) {
        guard pendingHandshake == nil, pendingUpdate == nil, pendingStart.isEmpty else {
            completion(.failure(.unavailable))
            return
        }
        guard let connection = ensureConnection(),
              let data = HIDHelperMessageCodec.encode(.hello(sessionID: Self.handshakeSessionID)) else {
            log("[CAST-HID] helper unavailable reason=connection")
            completion(.failure(.unavailable))
            return
        }
        pendingHandshake = completion
        let timeout = DispatchWorkItem { [weak self] in
            self?.finishHandshake(.failure(.unavailable))
        }
        handshakeTimeoutItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + startTimeout, execute: timeout)
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ [weak self] _ in
            DispatchQueue.main.async { self?.handleTransportFailure() }
        }) as? HIDHelperServiceProtocol else {
            finishHandshake(.failure(.unavailable))
            return
        }
        proxy.send(data, withReply: { [weak self] replyData in
            DispatchQueue.main.async {
                self?.handleHandshakeReply(replyData)
            }
        })
    }

    func start(sessionID: UInt64, completion: @escaping (Result<Void, HIDHelperClientFailure>) -> Void) {
        guard sessionID > 0 else {
            completion(.failure(.rejected(.invalidRequest)))
            return
        }
        guard activeSession == nil, pendingStart[sessionID] == nil,
              pendingHandshake == nil, pendingUpdate == nil else {
            completion(.failure(.rejected(.busy)))
            return
        }
        guard let connection = ensureConnection(),
              let data = HIDHelperMessageCodec.encode(.startCapture(sessionID: sessionID)) else {
            log("[CAST-HID] helper unavailable reason=connection")
            completion(.failure(.unavailable))
            return
        }
        pendingStart[sessionID] = completion
        let timeout = DispatchWorkItem { [weak self] in
            self?.finishStart(sessionID: sessionID, result: .failure(.unavailable))
        }
        startTimeouts[sessionID] = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + startTimeout, execute: timeout)
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ [weak self] _ in
            DispatchQueue.main.async { self?.handleTransportFailure() }
        }) as? HIDHelperServiceProtocol else {
            finishStart(sessionID: sessionID, result: .failure(.unavailable))
            return
        }
        proxy.send(data, withReply: { [weak self] replyData in
            DispatchQueue.main.async {
                self?.handleStartReply(replyData, expectedSession: sessionID)
            }
        })
    }

    func performSelfUpdate(_ candidate: HIDHelperUpdateCandidate,
                           completion: @escaping (Result<Void, HIDHelperClientFailure>) -> Void) {
        guard pendingUpdate == nil, pendingHandshake == nil, pendingStart.isEmpty,
              activeSession == nil else {
            completion(.failure(.rejected(.busy)))
            return
        }
        guard HIDHelperVersion.isValid(candidate.version),
              HIDHelperBinaryIdentity.validSHA256(candidate.sha256),
              candidate.sha256.lowercased() == HIDHelperBinaryIdentity.sha256Hex(candidate.data).lowercased(),
              !candidate.data.isEmpty,
              candidate.data.count <= HIDHelperConstants.maxHelperBinaryBytes else {
            completion(.failure(.rejected(.updateVersionRejected)))
            return
        }
        guard connection != nil else {
            log("[CAST-HID] helper update rejected reason=connection")
            completion(.failure(.unavailable))
            return
        }
        pendingUpdate = completion
        let timeout = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.failPendingUpdate(.unavailable)
        }
        updateTimeoutItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + updateTimeout, execute: timeout)
        guard let begin = HIDHelperMessageCodec.encode(.updateBegin(
            sessionID: Self.updateSessionID,
            totalBytes: UInt32(candidate.data.count),
            version: candidate.version,
            expectedSHA256: candidate.sha256
        )) else {
            failPendingUpdate(.rejected(.updateVersionRejected))
            return
        }
        sendUpdateRequest(begin) { [weak self] result in
            guard let self, self.pendingUpdate != nil else { return }
            switch result {
            case .success(.updateAccepted(let session)) where session == Self.updateSessionID:
                self.sendNextUpdateChunk(candidate, offset: 0)
            case .success(.failed(_, let failure)):
                self.failPendingUpdate(.rejected(failure))
            case .failure(let failure):
                self.failPendingUpdate(failure)
            default:
                self.failPendingUpdate(.unavailable)
            }
        }
    }

    private func sendNextUpdateChunk(_ candidate: HIDHelperUpdateCandidate, offset: Int) {
        guard pendingUpdate != nil else { return }
        if offset >= candidate.data.count {
            guard let commit = HIDHelperMessageCodec.encode(.updateCommit(sessionID: Self.updateSessionID)) else {
                failPendingUpdate(.rejected(.invalidRequest))
                return
            }
            sendUpdateRequest(commit) { [weak self] result in
                guard let self, self.pendingUpdate != nil else { return }
                switch result {
                case .success(.updateCommitted(let session)) where session == Self.updateSessionID:
                    self.invalidateConnection()
                    self.finishUpdate(.success(()))
                case .success(.failed(_, let failure)):
                    self.failPendingUpdate(.rejected(failure))
                case .failure(let failure):
                    self.failPendingUpdate(failure)
                default:
                    self.failPendingUpdate(.unavailable)
                }
            }
            return
        }
        let end = min(offset + HIDHelperConstants.maxUpdateChunkBytes, candidate.data.count)
        let startIndex = candidate.data.startIndex
        let chunk = candidate.data.subdata(in: candidate.data.index(startIndex, offsetBy: offset)
                                           ..< candidate.data.index(startIndex, offsetBy: end))
        guard let encoded = HIDHelperMessageCodec.encode(.updateChunk(
            sessionID: Self.updateSessionID, offset: UInt32(offset), data: chunk
        )) else {
            failPendingUpdate(.rejected(.invalidRequest))
            return
        }
        sendUpdateRequest(encoded) { [weak self] result in
            guard let self, self.pendingUpdate != nil else { return }
            switch result {
            case .success(.updateAccepted(let session)) where session == Self.updateSessionID:
                self.sendNextUpdateChunk(candidate, offset: end)
            case .success(.failed(_, let failure)):
                self.failPendingUpdate(.rejected(failure))
            case .failure(let failure):
                self.failPendingUpdate(failure)
            default:
                self.failPendingUpdate(.unavailable)
            }
        }
    }

    private func sendUpdateRequest(_ data: Data,
                                   completion: @escaping (Result<HIDHelperReply, HIDHelperClientFailure>) -> Void) {
        guard let connection else {
            completion(.failure(.unavailable))
            return
        }
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ [weak self] _ in
            DispatchQueue.main.async { self?.handleTransportFailure() }
        }) as? HIDHelperServiceProtocol else {
            completion(.failure(.unavailable))
            return
        }
        proxy.send(data, withReply: { replyData in
            DispatchQueue.main.async {
                guard let reply = HIDHelperMessageCodec.decodeReply(replyData) else {
                    completion(.failure(.unavailable))
                    return
                }
                completion(.success(reply))
            }
        })
    }

    func stop(sessionID: UInt64, completion: @escaping () -> Void) {
        let finishAndInvalidate = { [weak self] in
            guard let self else { completion(); return }
            self.stopTimeoutItem?.cancel()
            self.stopTimeoutItem = nil
            self.stopCompletion = nil
            self.invalidateConnection()
            completion()
        }
        guard let connection, sessionID > 0,
              let data = HIDHelperMessageCodec.encode(.stopCapture(sessionID: sessionID)) else {
            finishAndInvalidate()
            return
        }
        stopCompletion = completion
        let timeout = DispatchWorkItem { [weak self] in
            self?.finishStop()
        }
        stopTimeoutItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + stopTimeout, execute: timeout)
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ [weak self] _ in
            DispatchQueue.main.async { self?.handleTransportFailure() }
        }) as? HIDHelperServiceProtocol else {
            finishAndInvalidate()
            return
        }
        proxy.send(data, withReply: { [weak self] _ in
            DispatchQueue.main.async {
                self?.finishStop()
            }
        })
    }

    func invalidate() {
        finishPendingWithoutEvent()
        invalidateConnection()
    }

    /// Helper sends bounded event Data on its exported client interface.
    func receive(_ data: Data) {
        guard !data.isEmpty, data.count <= HIDHelperConstants.maxMessageBytes,
              let event = HIDHelperMessageCodec.decodeEvent(data) else {
            log("[CAST-HID] helper event rejected reason=malformed")
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.connection != nil, !self.invalidatingIntentionally else { return }
            self.onEvent?(.event(event))
        }
    }

    private func ensureConnection() -> NSXPCConnection? {
        if let connection { return connection }
        let identity = HIDHelperSelfSignature.currentIdentity()
        guard let requirement = HIDHelperCodeSignatureRequirement.helperRequirement(identity: identity) else {
            log("[CAST-HID] helper unavailable reason=signature")
            return nil
        }
        let next = NSXPCConnection(
            machServiceName: HIDHelperConstants.machServiceName,
            options: .privileged
        )
        next.remoteObjectInterface = NSXPCInterface(with: HIDHelperServiceProtocol.self)
        next.exportedInterface = NSXPCInterface(with: HIDHelperClientProtocol.self)
        next.exportedObject = self
        next.setCodeSigningRequirement(requirement)
        generation += 1
        let token = generation
        let handler: () -> Void = { [weak self] in
            DispatchQueue.main.async { self?.handleUnexpectedInvalidation(generation: token) }
        }
        next.interruptionHandler = handler
        next.invalidationHandler = handler
        next.activate()
        connection = next
        return next
    }

    private func handleHandshakeReply(_ data: Data) {
        guard pendingHandshake != nil else { return }
        guard let reply = HIDHelperMessageCodec.decodeReply(data) else {
            finishHandshake(.failure(.unavailable))
            return
        }
        switch reply {
        case .helloAck(let sessionID, let helperProtocolVersion, let helperVersion)
            where sessionID == Self.handshakeSessionID:
            finishHandshake(.success(HIDHelperHandshake(
                helperProtocolVersion: helperProtocolVersion, helperVersion: helperVersion
            )))
        case .failed(let sessionID, let failure)
            where sessionID == 0 || sessionID == Self.handshakeSessionID:
            finishHandshake(.failure(.rejected(failure)))
        default:
            finishHandshake(.failure(.unavailable))
        }
    }

    private func finishHandshake(_ result: Result<HIDHelperHandshake, HIDHelperClientFailure>) {
        handshakeTimeoutItem?.cancel()
        handshakeTimeoutItem = nil
        guard let completion = pendingHandshake else { return }
        pendingHandshake = nil
        completion(result)
    }

    private func handleStartReply(_ data: Data, expectedSession: UInt64) {
        guard pendingStart[expectedSession] != nil,
              let reply = HIDHelperMessageCodec.decodeReply(data) else {
            finishStart(sessionID: expectedSession, result: .failure(.unavailable))
            return
        }
        switch reply {
        case .started(let sessionID) where sessionID == expectedSession:
            activeSession = sessionID
            finishStart(sessionID: expectedSession, result: .success(()))
        case .failed(let sessionID, let failure) where sessionID == expectedSession || sessionID == 0:
            finishStart(sessionID: expectedSession, result: .failure(.rejected(failure)))
        default:
            finishStart(sessionID: expectedSession, result: .failure(.unavailable))
        }
    }

    private func finishStart(sessionID: UInt64, result: Result<Void, HIDHelperClientFailure>) {
        startTimeouts.removeValue(forKey: sessionID)?.cancel()
        guard let completion = pendingStart.removeValue(forKey: sessionID) else { return }
        if case .failure = result { activeSession = nil }
        completion(result)
    }

    private func finishUpdate(_ result: Result<Void, HIDHelperClientFailure>) {
        updateTimeoutItem?.cancel()
        updateTimeoutItem = nil
        guard let completion = pendingUpdate else { return }
        pendingUpdate = nil
        completion(result)
    }

    private func failPendingUpdate(_ failure: HIDHelperClientFailure) {
        invalidateConnection()
        finishUpdate(.failure(failure))
    }

    private func finishStop() {
        guard let completion = stopCompletion else { return }
        stopTimeoutItem?.cancel()
        stopTimeoutItem = nil
        stopCompletion = nil
        invalidateConnection()
        completion()
    }

    private func handleTransportFailure() {
        finishPendingWithoutEvent()
        invalidateConnection()
    }

    private func finishPendingWithoutEvent() {
        let handshake = pendingHandshake
        pendingHandshake = nil
        handshakeTimeoutItem?.cancel()
        handshakeTimeoutItem = nil
        handshake?(.failure(.unavailable))
        let update = pendingUpdate
        pendingUpdate = nil
        updateTimeoutItem?.cancel()
        updateTimeoutItem = nil
        update?(.failure(.unavailable))
        let starts = pendingStart
        pendingStart.removeAll()
        for timeout in startTimeouts.values { timeout.cancel() }
        startTimeouts.removeAll()
        activeSession = nil
        for completion in starts.values { completion(.failure(.unavailable)) }
        if let completion = stopCompletion {
            stopTimeoutItem?.cancel()
            stopTimeoutItem = nil
            stopCompletion = nil
            completion()
        }
    }

    private func invalidateConnection() {
        guard let previous = connection else { return }
        connection = nil
        activeSession = nil
        invalidatingIntentionally = true
        previous.invalidate()
        invalidatingIntentionally = false
    }

    private func handleUnexpectedInvalidation(generation token: Int) {
        guard token == generation, connection != nil else { return }
        connection = nil
        finishPendingWithoutEvent()
        guard !invalidatingIntentionally else { return }
        onEvent?(.connectionLost)
    }
}
