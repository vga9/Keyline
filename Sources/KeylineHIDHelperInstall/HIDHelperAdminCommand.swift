import Foundation
import KeylineHIDProtocol

public enum HIDHelperInstallAction: Equatable {
    case install
    case update
    case uninstall
}

public enum HIDHelperAdminCommandError: Error, Equatable {
    case invalidAppPath
    case invalidPath
    case invalidCertificateFingerprint
    case invalidVersion
    case invalidHelperHash
}

public struct HIDHelperAdminCommand: Equatable {
    public let arguments: [String]
    public let shellCommand: String
    public let appleScriptSource: String
}

/// Builds the single administrator-authorized bootstrap command. The command
/// never executes a mutable script from the app bundle: a fixed inline
/// bootstrap verifies the app and a root-owned copy of the signed
/// KeylineHIDHelperInstall executable before invoking it. The installer itself
/// copies and re-verifies helper/plist/version inputs into a root-owned 0700
/// staging area.
public enum HIDHelperAdminCommandBuilder {
    public static let bootstrapBody = #"set -euo pipefail; umask 022; mode="$1"; app="$2"; cert="$3"; version="$4"; sha="$5"; [[ "$mode" == "install" || "$mode" == "uninstall" ]] || exit 64; [[ "$app" == /* && "$app" == *.app ]] || exit 64; [[ "$cert" =~ ^[0-9A-F]{40}$ ]] || exit 64; if [[ "$mode" == "install" ]]; then [[ "$version" =~ ^(0|[1-9][0-9]{0,8})(\.(0|[1-9][0-9]{0,8})){0,2}$ ]] || exit 64; [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || exit 64; else [[ -z "$version" && -z "$sha" ]] || exit 64; fi; HELPER_DIR="/Library/PrivilegedHelperTools"; DAEMON_DIR="/Library/LaunchDaemons"; [[ -d "$DAEMON_DIR" && ! -L "$DAEMON_DIR" ]] || exit 65; [[ "$(/usr/bin/stat -f '%u:%g' "$DAEMON_DIR")" == "0:0" ]] || exit 65; if [[ -e "$HELPER_DIR" ]]; then [[ -d "$HELPER_DIR" && ! -L "$HELPER_DIR" ]] || exit 65; [[ "$(/usr/bin/stat -f '%u:%g' "$HELPER_DIR")" == "0:0" ]] || exit 65; else /usr/bin/install -d -o root -g wheel -m 0755 "$HELPER_DIR" || exit 65; fi; req_app="identifier \"local.keyline.mac\" and certificate leaf = H\"$cert\""; req_installer="identifier \"local.keyline.mac.hid-helper-install\" and certificate leaf = H\"$cert\""; /usr/bin/codesign --verify --deep --strict -R "=$req_app" "$app" >/dev/null 2>&1 || exit 66; stage="$(/usr/bin/mktemp -d "$HELPER_DIR/.keyline-bootstrap.XXXXXXXX")" || exit 65; cleanup() { /bin/rm -f "$stage/KeylineHIDHelperInstall"; /bin/rmdir "$stage" >/dev/null 2>&1 || true; }; trap cleanup EXIT; /bin/chmod 700 "$stage"; /usr/sbin/chown root:wheel "$stage"; /bin/cp "$app/Contents/MacOS/KeylineHIDHelperInstall" "$stage/KeylineHIDHelperInstall" || exit 65; /bin/chmod 700 "$stage/KeylineHIDHelperInstall"; /usr/sbin/chown root:wheel "$stage/KeylineHIDHelperInstall"; /usr/bin/codesign --verify --strict -R "=$req_installer" "$stage/KeylineHIDHelperInstall" >/dev/null 2>&1 || exit 67; "$stage/KeylineHIDHelperInstall" "$mode" "$app" "$cert" "$version" "$sha""#

    public static func shellQuote(_ argument: String) throws -> String {
        guard !argument.unicodeScalars.contains(where: invalidControl) else {
            throw HIDHelperAdminCommandError.invalidPath
        }
        return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func appleScriptLiteral(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    public static func install(
        appPath: String,
        certificateSHA1: String,
        version: String,
        helperSHA256: String
    ) throws -> HIDHelperAdminCommand {
        try validateApp(appPath)
        guard HIDHelperCodeSignatureRequirement.validLeafSHA1(certificateSHA1) else {
            throw HIDHelperAdminCommandError.invalidCertificateFingerprint
        }
        guard HIDHelperVersion.isValid(version) else {
            throw HIDHelperAdminCommandError.invalidVersion
        }
        guard HIDHelperBinaryIdentity.validSHA256(helperSHA256) else {
            throw HIDHelperAdminCommandError.invalidHelperHash
        }
        return try make(arguments: [
            "install", appPath, certificateSHA1.uppercased(), version, helperSHA256.lowercased()
        ])
    }

    public static func uninstall(appPath: String, certificateSHA1: String) throws -> HIDHelperAdminCommand {
        try validateApp(appPath)
        guard HIDHelperCodeSignatureRequirement.validLeafSHA1(certificateSHA1) else {
            throw HIDHelperAdminCommandError.invalidCertificateFingerprint
        }
        return try make(arguments: [
            "uninstall", appPath, certificateSHA1.uppercased(), "", ""
        ])
    }

    private static func make(arguments: [String]) throws -> HIDHelperAdminCommand {
        let words = ["/bin/zsh", "-c", bootstrapBody, "keyline-hid-helper-bootstrap"] + arguments
        let shell = try words.map(shellQuote).joined(separator: " ")
        let source = "do shell script \(appleScriptLiteral(shell)) with administrator privileges"
        return HIDHelperAdminCommand(
            arguments: arguments,
            shellCommand: shell,
            appleScriptSource: source
        )
    }

    private static func validateApp(_ path: String) throws {
        try validateAbsolute(path)
        guard URL(fileURLWithPath: path).pathExtension == "app" else {
            throw HIDHelperAdminCommandError.invalidAppPath
        }
    }

    private static func validateAbsolute(_ path: String) throws {
        guard path.hasPrefix("/"),
              !path.unicodeScalars.contains(where: invalidControl),
              !path.isEmpty, path.utf8.count <= 1024 else {
            throw HIDHelperAdminCommandError.invalidPath
        }
    }

    private static func invalidControl(_ scalar: UnicodeScalar) -> Bool {
        scalar.value == 0 || scalar.value == 0x0A || scalar.value == 0x0D || scalar.value < 0x20
    }
}
