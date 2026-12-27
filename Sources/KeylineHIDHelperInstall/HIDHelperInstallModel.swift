import Darwin
import Foundation
import KeylineHIDProtocol

public enum HIDHelperInstallationStatus: Equatable {
    case notInstalled
    case incomplete
    case invalidSignature
    case current(version: String)
    case outdated(installed: String?, expected: String)

    public var isCurrent: Bool {
        if case .current = self { return true }
        return false
    }

    public var installedVersion: String? {
        switch self {
        case .current(let version): return version
        case .outdated(let installed, _): return installed
        default: return nil
        }
    }
}

public enum HIDHelperInstallPolicy {
    /// Pure installation/update status decision from observed filesystem and
    /// code-signing inputs.
    public static func evaluate(
        helperExists: Bool,
        plistExists: Bool,
        plistMatches: Bool,
        signatureValid: Bool,
        installedVersion: String?,
        expectedVersion: String
    ) -> HIDHelperInstallationStatus {
        if !helperExists && !plistExists && installedVersion == nil {
            return .notInstalled
        }
        if !helperExists || !plistExists || !plistMatches {
            return .incomplete
        }
        if !signatureValid {
            return .invalidSignature
        }
        guard HIDHelperVersion.isValid(expectedVersion) else {
            return .outdated(installed: installedVersion, expected: expectedVersion)
        }
        guard let installed = installedVersion, HIDHelperVersion.isValid(installed) else {
            return .outdated(installed: installedVersion, expected: expectedVersion)
        }
        if HIDHelperVersion.isAtLeast(installed, expectedVersion) {
            return .current(version: installed)
        }
        return .outdated(installed: installed, expected: expectedVersion)
    }
}

public struct HIDHelperInstallLocations: Equatable {
    public let helper: String
    public let plist: String
    public let version: String
    public let expectedLabel: String
    public let expectedProgram: String
    public let expectedMachService: String

    public init(helper: String, plist: String, version: String,
                expectedLabel: String, expectedProgram: String, expectedMachService: String) {
        self.helper = helper
        self.plist = plist
        self.version = version
        self.expectedLabel = expectedLabel
        self.expectedProgram = expectedProgram
        self.expectedMachService = expectedMachService
    }

    public static let system = HIDHelperInstallLocations(
        helper: HIDHelperConstants.installedHelperPath,
        plist: HIDHelperConstants.installedDaemonPlistPath,
        version: HIDHelperConstants.installedVersionPath,
        expectedLabel: HIDHelperConstants.machServiceName,
        expectedProgram: HIDHelperConstants.installedHelperPath,
        expectedMachService: HIDHelperConstants.machServiceName
    )
}

/// Reads only the fixed installed helper/plist/version locations. Signature
/// verification is injected by the app so tests never need a signed binary or
/// real privileged files.
public struct HIDHelperInstallProbe {
    public let locations: HIDHelperInstallLocations
    public let verifyHelperSignature: (String) -> Bool

    public init(locations: HIDHelperInstallLocations = .system,
                verifyHelperSignature: @escaping (String) -> Bool) {
        self.locations = locations
        self.verifyHelperSignature = verifyHelperSignature
    }

    public func status(expectedVersion: String) -> HIDHelperInstallationStatus {
        let helperExists = regularFile(locations.helper)
        let plistExists = regularFile(locations.plist)
        let plistMatches = plistExists && validatePlist()
        let installedVersion = regularFile(locations.version) ? readVersion() : nil
        let signatureValid = helperExists && verifyHelperSignature(locations.helper)
        return HIDHelperInstallPolicy.evaluate(
            helperExists: helperExists,
            plistExists: plistExists,
            plistMatches: plistMatches,
            signatureValid: signatureValid,
            installedVersion: installedVersion,
            expectedVersion: expectedVersion
        )
    }

    private func regularFile(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        var info = stat()
        guard path.withCString({ lstat($0, &info) }) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFREG
    }

    private func readVersion() -> String? {
        guard let data = FileManager.default.contents(atPath: locations.version),
              data.count <= HIDHelperConstants.maxVersionStringBytes + 2,
              let text = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return HIDHelperVersion.isValid(trimmed) ? trimmed : nil
    }

    private func validatePlist() -> Bool {
        guard let data = FileManager.default.contents(atPath: locations.plist) else { return false }
        return HIDHelperPlistPolicy.validate(
            data: data,
            expectedLabel: locations.expectedLabel,
            expectedProgram: locations.expectedProgram,
            expectedMachService: locations.expectedMachService
        )
    }
}

public enum HIDHelperInstallResources {
    public static let installerName = "KeylineHIDHelperInstall"
    public static let bundledHelperRelativePath = "Contents/MacOS/KeylineHIDHelper"
    public static let bundledPlistRelativePath = "Contents/Library/LaunchDaemons/local.keyline.mac.hid-helper.plist"
    public static let bundledInstallerRelativePath = "Contents/MacOS/\(installerName)"
}
