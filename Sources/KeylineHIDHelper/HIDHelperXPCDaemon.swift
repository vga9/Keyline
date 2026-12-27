import Foundation
import KeylineHIDProtocol
import KeylineHIDHelperCore

enum HelperLog {
    private static let lock = NSLock()

    /// Callers only pass fixed labels, counts and error codes. Never pass HID
    /// reports, key text, serials, paths or screen content through this helper.
    static func write(_ message: String) {
        let data = Data((message + "\n").utf8)
        lock.lock()
        defer { lock.unlock() }
        FileHandle.standardError.write(data)
    }
}

@objc final class HIDHelperXPCSession: NSObject, HIDHelperServiceProtocol {
    private let service: HIDHelperService
    private let log: (String) -> Void

    init(service: HIDHelperService, log: @escaping (String) -> Void) {
        self.service = service
        self.log = log
    }

    func send(_ data: Data, withReply reply: @escaping (Data) -> Void) {
        guard !data.isEmpty, data.count <= HIDHelperConstants.maxUpdateMessageBytes else {
            log("[HID-HELPER] request rejected reason=malformed")
            let failed = HIDHelperReply.failed(sessionID: 0, failure: .invalidRequest)
            reply(HIDHelperMessageCodec.encode(failed) ?? Data())
            return
        }
        guard let request = HIDHelperMessageCodec.decodeRequest(data) else {
            if let declared = HIDHelperMessageCodec.declaredProtocolVersion(data),
               declared != HIDHelperConstants.protocolVersion {
                log("[HID-HELPER] request rejected reason=unsupportedVersion")
                let failed = HIDHelperReply.failed(sessionID: 0, failure: .unsupportedVersion)
                reply(HIDHelperMessageCodec.encode(failed) ?? Data())
            } else {
                log("[HID-HELPER] request rejected reason=malformed")
                let failed = HIDHelperReply.failed(sessionID: 0, failure: .invalidRequest)
                reply(HIDHelperMessageCodec.encode(failed) ?? Data())
            }
            return
        }
        DispatchQueue.main.async { [service, log] in
            let response = service.handle(request: request)
            guard let encoded = HIDHelperMessageCodec.encode(response) else {
                log("[HID-HELPER] reply encoding failed")
                reply(Data())
                return
            }
            reply(encoded)
        }
    }
}

final class HIDHelperXPCDaemon: NSObject, NSXPCListenerDelegate {
    private let listener: NSXPCListener
    private let authorizer: HIDHelperCodeSignatureAuthorizer
    private let gate = HIDHelperConnectionGate()
    private let service: HIDHelperService
    private let log: (String) -> Void
    private let lock = NSLock()
    private var activeToken: UUID?
    private var activeConnection: NSXPCConnection?

    init(authorizer: HIDHelperCodeSignatureAuthorizer,
         updater: HIDHelperUpdating = HIDHelperDisabledUpdater(),
         log: @escaping (String) -> Void,
         onUpdateCommitted: @escaping () -> Void = {}) {
        self.authorizer = authorizer
        self.log = log
        listener = NSXPCListener(machServiceName: HIDHelperConstants.machServiceName)
        service = HIDHelperService(device: IOKitHIDDeviceController(), updater: updater, log: log)
        super.init()
        listener.delegate = self
        service.onEvent = { [weak self] event in self?.send(event) }
        service.onUpdateCommitted = { [weak self] in
            // Reply to the commit first; then exit so launchd respawns the new
            // installed helper on the next authenticated connection.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                self?.shutdown()
                onUpdateCommitted()
            }
        }
    }

    func start() {
        if let requirement = authorizer.requirementString {
            listener.setConnectionCodeSigningRequirement(requirement)
            log("[HID-HELPER] listener started mode=code-signing")
        } else {
            // Fail closed: without a valid signed identity the delegate rejects
            // every peer.
            log("[HID-HELPER] listener started mode=authorization-unavailable")
        }
        listener.activate()
    }

    func shutdown() {
        listener.invalidate()
        let connection: NSXPCConnection? = lock.withLock {
            let previous = activeConnection
            activeConnection = nil
            activeToken = nil
            return previous
        }
        connection?.invalidate()
        gate.close()
        if Thread.isMainThread {
            service.shutdown()
        } else {
            DispatchQueue.main.sync { service.shutdown() }
        }
        log("[HID-HELPER] daemon stopped")
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        let authorized = authorizer.authorize(newConnection)
        switch gate.admit(authorized: authorized) {
        case .rejected(let reason):
            log("[HID-HELPER] connection rejected reason=\(reason.label)")
            return false
        case .accepted:
            break
        }
        let token = UUID()
        let session = HIDHelperXPCSession(service: service, log: log)
        newConnection.exportedInterface = NSXPCInterface(with: HIDHelperServiceProtocol.self)
        newConnection.exportedObject = session
        newConnection.remoteObjectInterface = NSXPCInterface(with: HIDHelperClientProtocol.self)
        let closed: () -> Void = { [weak self] in self?.connectionClosed(token: token) }
        newConnection.interruptionHandler = closed
        newConnection.invalidationHandler = closed
        lock.withLock {
            activeToken = token
            activeConnection = newConnection
        }
        DispatchQueue.main.async { [weak self] in
            self?.service.clientConnected()
        }
        newConnection.resume()
        log("[HID-HELPER] connection accepted")
        return true
    }

    private func connectionClosed(token: UUID) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let matches: Bool = self.lock.withLock {
                guard self.activeToken == token else { return false }
                self.activeToken = nil
                self.activeConnection = nil
                return true
            }
            guard matches else { return }
            service.clientDisconnected()
            gate.close()
            log("[HID-HELPER] client connection closed")
        }
    }

    private func send(_ event: HIDHelperEvent) {
        guard let encoded = HIDHelperMessageCodec.encode(event) else {
            log("[HID-HELPER] event encoding failed")
            return
        }
        let connection: NSXPCConnection? = lock.withLock { activeConnection }
        guard let connection else { return }
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ [log] _ in
            log("[HID-HELPER] event delivery failed reason=xpc")
        }) as? HIDHelperClientProtocol else {
            log("[HID-HELPER] event delivery failed reason=interface")
            return
        }
        proxy.receive(encoded)
    }
}
