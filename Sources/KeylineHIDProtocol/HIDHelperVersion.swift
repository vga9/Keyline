import Foundation

/// Shared health-confirmation/rollback timing. The app-side post-update retry
/// window must cover the detached watchdog timeout plus a graceful margin so a
/// quickly crashing candidate cannot exhaust retries before the watchdog
/// restores the previous helper.
public enum HIDHelperUpdateTiming {
    public static let healthConfirmationTimeout: TimeInterval = 15
    public static let rollbackWatchdogPollInterval: TimeInterval = 0.25
    public static let postUpdateReconnectDelay: TimeInterval = 0.3
    public static let postUpdateHealthRetryInterval: TimeInterval = 1.0
    public static let postUpdateHealthGrace: TimeInterval = 5.0
    public static let postUpdateHealthRetryWindow: TimeInterval =
        healthConfirmationTimeout + postUpdateHealthGrace
}

/// Strict numeric build-version helper used for handshake, installation and
/// self-update decisions. Only 1...3 numeric components are accepted, each at
/// most 9 digits with no redundant leading zero. This is the single version
/// grammar shared by the app, helper, updater and privileged installer.
public enum HIDHelperVersion {
    public static func isValid(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.utf8.count <= HIDHelperConstants.maxVersionStringBytes else { return false }
        let components = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(components.count) else { return false }
        for component in components {
            guard !component.isEmpty, component.count <= 9,
                  component.utf8.allSatisfy({ (48...57).contains($0) }) else { return false }
            if component.count > 1 && component.first == "0" { return false }
        }
        return true
    }

    public static func parse(_ raw: String) -> [Int]? {
        guard isValid(raw) else { return nil }
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        let components = parts.compactMap { Int($0) }
        guard components.count == parts.count else { return nil }
        return components + Array(repeating: 0, count: 3 - components.count)
    }

    /// Returns -1, 0 or 1, or nil when either side is not a valid version.
    public static func compare(_ lhs: String, _ rhs: String) -> Int? {
        guard let left = parse(lhs), let right = parse(rhs) else { return nil }
        for index in 0..<3 where left[index] != right[index] {
            return left[index] < right[index] ? -1 : 1
        }
        return 0
    }

    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        compare(candidate, current) == 1
    }

    public static func isAtLeast(_ candidate: String, _ minimum: String) -> Bool {
        guard let result = compare(candidate, minimum) else { return false }
        return result >= 0
    }
}

public enum HIDHelperHandshakeEvaluation: Equatable {
    case compatible
    case needsUpdate
    case unsupportedProtocol
    case invalidVersion
}

public enum HIDHelperHandshakePolicy {
    public static func evaluate(
        handshake: HIDHelperHandshake,
        expectedProtocolVersion: UInt32 = HIDHelperConstants.protocolVersion,
        expectedHelperVersion: String = HIDHelperConstants.helperVersion
    ) -> HIDHelperHandshakeEvaluation {
        guard handshake.helperProtocolVersion == expectedProtocolVersion else { return .unsupportedProtocol }
        guard HIDHelperVersion.isValid(handshake.helperVersion),
              HIDHelperVersion.isValid(expectedHelperVersion) else { return .invalidVersion }
        if HIDHelperVersion.isNewer(expectedHelperVersion, than: handshake.helperVersion) {
            return .needsUpdate
        }
        return .compatible
    }
}

public enum HIDHelperUpdateRejection: String, Equatable {
    case invalidVersion
    case versionNotNewer
    case signatureInvalid
    case identityMismatch
    case identifierMismatch
    case hashMismatch
    case architectureInvalid
    case binaryVersionMismatch
    case plistInvalid
}

public enum HIDHelperUpdatePolicy {
    public enum Validation: Equatable {
        case accepted
        case rejected(HIDHelperUpdateRejection)
    }

    /// Released helpers before this build spawn the rollback watchdog in the
    /// launchd job's process group; launchd kills it when the old helper exits.
    /// In-place self-update from those helpers is therefore not protected.
    public static let minimumProtectedSelfUpdateVersion = "12512"

    public static func supportsProtectedSelfUpdate(helperVersion: String) -> Bool {
        guard HIDHelperVersion.isValid(helperVersion) else { return false }
        return HIDHelperVersion.isAtLeast(helperVersion, minimumProtectedSelfUpdateVersion)
    }

    /// Pure version gate shared by helper commit and app-side pre-checks.
    public static func validateVersion(candidate: String, current: String) -> Validation {
        guard HIDHelperVersion.isValid(candidate), HIDHelperVersion.isValid(current) else {
            return .rejected(.invalidVersion)
        }
        guard HIDHelperVersion.isNewer(candidate, than: current) else {
            return .rejected(.versionNotNewer)
        }
        return .accepted
    }

    /// Full update candidate gate. The signature/identity flags are produced by
    /// Security.framework verification against the current helper's own pinned
    /// certificate identity; binary verification binds the declared version
    /// and SHA-256 to the actual candidate payload before any file replacement.
    public static func validate(
        candidateVersion: String,
        currentVersion: String,
        expectedSHA256: String,
        actualSHA256: String,
        binaryVersion: String?,
        signatureValid: Bool,
        identityMatches: Bool,
        identifierMatches: Bool,
        architectureValid: Bool,
        plistValid: Bool = true
    ) -> Validation {
        guard HIDHelperBinaryIdentity.validSHA256(expectedSHA256),
              HIDHelperBinaryIdentity.validSHA256(actualSHA256) else {
            return .rejected(.hashMismatch)
        }
        guard expectedSHA256.lowercased() == actualSHA256.lowercased() else {
            return .rejected(.hashMismatch)
        }
        guard binaryVersion == candidateVersion else { return .rejected(.binaryVersionMismatch) }
        guard plistValid else { return .rejected(.plistInvalid) }
        guard signatureValid else { return .rejected(.signatureInvalid) }
        guard identifierMatches else { return .rejected(.identifierMismatch) }
        guard identityMatches else { return .rejected(.identityMismatch) }
        guard architectureValid else { return .rejected(.architectureInvalid) }
        return validateVersion(candidate: candidateVersion, current: currentVersion)
    }
}
