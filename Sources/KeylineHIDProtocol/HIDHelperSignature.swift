import CryptoKit
import Foundation
import Security

/// Identity material read from a code signature. Local self-signed builds use
/// the pinned leaf certificate SHA-1; official Developer ID builds may use the
/// Apple trust anchor plus Team ID. Anything else fails closed.
public struct HIDHelperSigningIdentity: Equatable {
    public let identifier: String?
    public let teamIdentifier: String?
    public let leafCertificateSHA1: String?

    public init(identifier: String? = nil,
                teamIdentifier: String? = nil,
                leafCertificateSHA1: String? = nil) {
        self.identifier = identifier
        self.teamIdentifier = teamIdentifier
        self.leafCertificateSHA1 = leafCertificateSHA1
    }
}

/// Code signing requirement strings used by both sides of the privileged XPC
/// link. Production fails closed when no valid identity is available.
public enum HIDHelperCodeSignatureRequirement {
    private static func validIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 128 else { return false }
        return value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
                .contains($0)
        }
    }

    private static func validTeam(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 32 else { return false }
        return value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789").contains($0)
        }
    }

    public static func validLeafSHA1(_ value: String) -> Bool {
        guard value.count == 40 else { return false }
        return value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains($0)
        }
    }

    private static func requirement(identifier: String, team: String) -> String? {
        guard validIdentifier(identifier), validTeam(team) else { return nil }
        return "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
    }

    /// Requirement builder for both local self-signed (pinned leaf certificate)
    /// and official signed (Apple anchor + Team ID) identities. It never
    /// produces a wildcard requirement and never accepts malformed identity
    /// fields.
    public static func trustRequirement(identifier: String,
                                        identity: HIDHelperSigningIdentity) -> String? {
        guard validIdentifier(identifier) else { return nil }
        if let team = identity.teamIdentifier {
            guard let requirement = requirement(identifier: identifier, team: team) else { return nil }
            return requirement
        }
        guard let leaf = identity.leafCertificateSHA1, validLeafSHA1(leaf) else { return nil }
        return "identifier \"\(identifier)\" and certificate leaf = H\"\(leaf.uppercased())\""
    }

    public static func clientRequirement(
        bundleIdentifier: String = HIDHelperConstants.clientBundleIdentifier,
        identity: HIDHelperSigningIdentity
    ) -> String? {
        trustRequirement(identifier: bundleIdentifier, identity: identity)
    }

    public static func helperRequirement(identity: HIDHelperSigningIdentity) -> String? {
        trustRequirement(identifier: HIDHelperConstants.helperBundleIdentifier, identity: identity)
    }

    public static func clientRequirement(
        bundleIdentifier: String = HIDHelperConstants.clientBundleIdentifier,
        teamIdentifier: String
    ) -> String? {
        requirement(identifier: bundleIdentifier, team: teamIdentifier)
    }

    public static func helperRequirement(teamIdentifier: String) -> String? {
        requirement(identifier: HIDHelperConstants.helperBundleIdentifier, team: teamIdentifier)
    }
}

/// Reads the current process code-signing identity. Ad-hoc or unsigned builds
/// return an identity without a Team ID or leaf certificate, which callers
/// treat as fail-closed.
public enum HIDHelperSelfSignature {
    public static func currentIdentity() -> HIDHelperSigningIdentity {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else {
            return HIDHelperSigningIdentity()
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
              let staticCode else {
            return HIDHelperSigningIdentity()
        }
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &information) == errSecSuccess,
              let dictionary = information as? [String: Any] else {
            return HIDHelperSigningIdentity()
        }
        let identifier = dictionary[kSecCodeInfoIdentifier as String] as? String
        let team = dictionary[kSecCodeInfoTeamIdentifier as String] as? String
        let certificates = dictionary[kSecCodeInfoCertificates as String] as? [SecCertificate]
        let leafSHA1 = certificates?.first.flatMap { certificate -> String? in
            let data = SecCertificateCopyData(certificate) as Data
            let digest = Insecure.SHA1.hash(data: data)
            return digest.map { String(format: "%02X", $0) }.joined()
        }
        return HIDHelperSigningIdentity(
            identifier: identifier,
            teamIdentifier: team,
            leafCertificateSHA1: leafSHA1
        )
    }

    public static func teamIdentifier() -> String? {
        currentIdentity().teamIdentifier
    }
}

public enum HIDHelperAuthorization {
    public static func canAuthenticateCurrentProcess(
        expectedBundleIdentifier: String = HIDHelperConstants.clientBundleIdentifier
    ) -> Bool {
        let identity = HIDHelperSelfSignature.currentIdentity()
        return HIDHelperCodeSignatureRequirement.clientRequirement(
            bundleIdentifier: expectedBundleIdentifier, identity: identity
        ) != nil
    }
}
