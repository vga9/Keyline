import Darwin
import Foundation
import ObjectiveC
import Security
import KeylineHIDHelperCore
import KeylineHIDProtocol

/// Reads the connection's kernel audit token. NSXPCConnection exposes the
/// selector returning the 32-byte `audit_token_t`; when unavailable on an
/// older system the delegate falls back to the listener-pinned PID check.
enum HIDHelperConnectionAuditToken {
    static func data(for connection: NSXPCConnection) -> Data? {
        let selector = NSSelectorFromString("auditToken")
        guard let method = class_getInstanceMethod(NSXPCConnection.self, selector) else { return nil }
        let implementation = method_getImplementation(method)
        let invoke = unsafeBitCast(implementation,
                                   to: (@convention(c) (AnyObject, Selector) -> audit_token_t).self)
        var token = invoke(connection, selector)
        let data = withUnsafeBytes(of: &token) { Data($0) }
        return data.count == MemoryLayout<audit_token_t>.size ? data : nil
    }
}

/// Helper-side peer validation. The listener also installs the same
/// requirement before the delegate is consulted; the delegate check keeps the
/// accept/reject seam explicit and testable. For local self-signed builds the
/// requirement pins the exact leaf certificate SHA-1 shared by Keyline.app and
/// the helper; malformed/unsigned identities fail closed.
final class HIDHelperCodeSignatureAuthorizer {
    private let policy: HIDHelperPeerAuthorization
    private let requirement: SecRequirement?

    var requirementString: String? { policy.requirementString }

    init(expectedBundleIdentifier: String = HIDHelperConstants.clientBundleIdentifier) {
        let identity = HIDHelperSelfSignature.currentIdentity()
        policy = HIDHelperPeerAuthorization(identity: identity, expectedIdentifier: expectedBundleIdentifier)
        guard let text = policy.requirementString else {
            requirement = nil
            return
        }
        var parsed: SecRequirement?
        let status = SecRequirementCreateWithString(text as CFString, [], &parsed)
        requirement = status == errSecSuccess ? parsed : nil
    }

    func authorize(pid: Int32) -> Bool {
        guard let requirement else { return false }
        return policy.authorize(pid: pid) { pid, _ in
            var code: SecCode?
            let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
            guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
                  let code else { return false }
            return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
        }
    }

    func authorize(auditToken data: Data) -> Bool {
        guard let requirement else { return false }
        return policy.authorize(auditToken: data) { token, _ in
            var code: SecCode?
            let attributes = [kSecGuestAttributeAudit as String: token as CFData] as CFDictionary
            guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
                  let code else { return false }
            return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
        }
    }

    func authorize(_ connection: NSXPCConnection) -> Bool {
        guard requirementString != nil else { return false }
        if let token = HIDHelperConnectionAuditToken.data(for: connection) {
            return authorize(auditToken: token)
        }
        let pid = connection.processIdentifier
        guard pid > 0 else { return false }
        return authorize(pid: pid)
    }
}
