import Foundation
import Security
import KeylineHIDHelperCore
import KeylineHIDProtocol

/// Verifies a staged helper binary with the same pinned signing identity and
/// helper identifier as the running root helper. The path always comes from
/// HIDHelperFileUpdater's fixed staging constant; no caller-provided path or
/// executable is involved.
final class HIDHelperStaticCodeVerifier: HIDHelperCandidateSignatureVerifying {
    private let requirement: SecRequirement?
    private let requirementString: String?

    init(identity: HIDHelperSigningIdentity = HIDHelperSelfSignature.currentIdentity()) {
        guard let text = HIDHelperCodeSignatureRequirement.helperRequirement(identity: identity) else {
            requirement = nil
            requirementString = nil
            return
        }
        var parsed: SecRequirement?
        let status = SecRequirementCreateWithString(text as CFString, [], &parsed)
        requirement = status == errSecSuccess ? parsed : nil
        requirementString = text
    }

    func verifyCandidate(atPath path: String) -> Bool {
        guard requirementString != nil, let requirement else { return false }
        var staticCode: SecStaticCode?
        let url = URL(fileURLWithPath: path) as CFURL
        guard SecStaticCodeCreateWithPath(url, [], &staticCode) == errSecSuccess,
              let staticCode else { return false }
        return SecStaticCodeCheckValidity(staticCode, [], requirement) == errSecSuccess
    }
}
