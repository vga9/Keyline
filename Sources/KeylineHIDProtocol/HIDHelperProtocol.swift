import CryptoKit
import Foundation

/// Wire and lifecycle contract for the minimal root HID helper. The helper can
/// only seize the G9N9N collection, forward bounded reports/usage values and
/// connection/topology state, release the device when requested or when the
/// client goes away, and accept a signed same-identity helper update staged
/// through authenticated XPC.
public enum HIDHelperConstants {
    public static let machServiceName = "local.keyline.mac.hid-helper"
    public static let daemonPlistName = "local.keyline.mac.hid-helper.plist"
    public static let clientBundleIdentifier = "local.keyline.mac"
    public static let helperBundleIdentifier = "local.keyline.mac.hid-helper"
    public static let installerBundleIdentifier = "local.keyline.mac.hid-helper-install"
    public static let vendorID = 0x18D1
    public static let productID = 0x9450
    /// Bumped together with the XPC schema below. Version 1 was the
    /// keyboard-class-only proof of concept; version 2 added handshake and
    /// same-identity updates; version 3 binds updates to the candidate SHA-256
    /// and embedded version marker and adds bounded usage-value/topology events.
    public static let protocolVersion: UInt32 = 3
    /// The helper build identity used for update comparisons. Keep in sync
    /// with `Packaging/Info.plist` CFBundleVersion (checked by Scripts).
    public static let helperVersion = "12511"
    /// Literal byte marker compiled into the helper binary and verified by the
    /// app, updater and privileged installer before any candidate is accepted.
    public static let helperVersionMarker = "KEYLINE_HID_HELPER_VERSION=12511"
    public static let maxMessageBytes = 512
    public static let maxUpdateChunkBytes = 48 * 1024
    public static let maxUpdateMessageBytes = 72 * 1024
    public static let maxHelperBinaryBytes = 8 * 1024 * 1024
    public static let maxReportBytes = 64
    public static let maxReportID: UInt32 = 0xFF
    public static let maxUsagePage: UInt32 = 0xFFFF
    public static let maxUsage: UInt32 = 0xFFFF
    public static let maxVersionStringBytes = 32

    // Fixed privileged deployment locations. The helper never accepts a path
    // from a caller; both admin installation and self-update use only these.
    public static let installedHelperPath = "/Library/PrivilegedHelperTools/local.keyline.mac.hid-helper"
    public static let installedDaemonPlistPath = "/Library/LaunchDaemons/local.keyline.mac.hid-helper.plist"
    public static let installedVersionPath = "/Library/PrivilegedHelperTools/local.keyline.mac.hid-helper.version"
    public static let updateStagingPath = "/Library/PrivilegedHelperTools/.local.keyline.mac.hid-helper.update"
    public static let updateBackupPath = "/Library/PrivilegedHelperTools/.local.keyline.mac.hid-helper.backup"
    public static let updateBackupVersionPath = "/Library/PrivilegedHelperTools/.local.keyline.mac.hid-helper.backup.version"
    public static let updatePendingPath = "/Library/PrivilegedHelperTools/.local.keyline.mac.hid-helper.pending"
    public static let updateVersionTempPath = "/Library/PrivilegedHelperTools/.local.keyline.mac.hid-helper.version.tmp"
    public static let legacyInstallBackupDir = "/Library/PrivilegedHelperTools/.keyline-hid-helper-install-backup"

    /// Fixed daemon plist content used by both the privileged installer and the
    /// helper's pre-update consistency check. No caller-provided plist keys or
    /// extra launchd features (ProgramArguments, EnvironmentVariables, RunAtLoad,
    /// KeepAlive, UserName, Standard*Path) are ever accepted.
    public static let expectedDaemonPlistXML = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
\t<key>Label</key>
\t<string>local.keyline.mac.hid-helper</string>
\t<key>Program</key>
\t<string>/Library/PrivilegedHelperTools/local.keyline.mac.hid-helper</string>
\t<key>MachServices</key>
\t<dict>
\t\t<key>local.keyline.mac.hid-helper</key>
\t\t<true/>
\t</dict>
</dict>
</plist>
""" + "\n"
}

public enum HIDHelperWireFailure: Error, Equatable {
    case invalidRequest
    case unauthorized
    case busy
    case sessionMismatch
    case unsupportedVersion
    case managerNotPrivileged
    case managerNotPermitted
    case managerExclusiveAccess
    case managerOther(code: UInt32)
    case updateTooLarge
    case updateVersionRejected
    case updateSignatureRejected
    case updateHashRejected
    case updateArchitectureRejected
    case updateWriteFailed

    public var label: String {
        switch self {
        case .invalidRequest: return "invalidRequest"
        case .unauthorized: return "unauthorized"
        case .busy: return "busy"
        case .sessionMismatch: return "sessionMismatch"
        case .unsupportedVersion: return "unsupportedVersion"
        case .managerNotPrivileged: return "managerNotPrivileged"
        case .managerNotPermitted: return "managerNotPermitted"
        case .managerExclusiveAccess: return "managerExclusiveAccess"
        case .managerOther: return "managerOther"
        case .updateTooLarge: return "updateTooLarge"
        case .updateVersionRejected: return "updateVersionRejected"
        case .updateSignatureRejected: return "updateSignatureRejected"
        case .updateHashRejected: return "updateHashRejected"
        case .updateArchitectureRejected: return "updateArchitectureRejected"
        case .updateWriteFailed: return "updateWriteFailed"
        }
    }

    public var ioreturnHex: String? {
        guard case .managerOther(let code) = self else { return nil }
        return String(format: "0x%08X", code)
    }
}

public enum HIDHelperDeviceState: String, Equatable {
    case captured
    case disconnected
}

public enum HIDHelperRequest: Equatable {
    case hello(sessionID: UInt64)
    case startCapture(sessionID: UInt64)
    case stopCapture(sessionID: UInt64)
    case updateBegin(sessionID: UInt64, totalBytes: UInt32, version: String, expectedSHA256: String)
    case updateChunk(sessionID: UInt64, offset: UInt32, data: Data)
    case updateCommit(sessionID: UInt64)
    case updateAbort(sessionID: UInt64)

    public var sessionID: UInt64 {
        switch self {
        case .hello(let sessionID),
             .startCapture(let sessionID),
             .stopCapture(let sessionID),
             .updateBegin(let sessionID, _, _, _),
             .updateChunk(let sessionID, _, _),
             .updateCommit(let sessionID),
             .updateAbort(let sessionID):
            return sessionID
        }
    }
}

public enum HIDHelperReply: Equatable {
    case helloAck(sessionID: UInt64, helperProtocolVersion: UInt32, helperVersion: String)
    case started(sessionID: UInt64)
    case stopped(sessionID: UInt64)
    case updateAccepted(sessionID: UInt64)
    case updateCommitted(sessionID: UInt64)
    case updateAborted(sessionID: UInt64)
    case failed(sessionID: UInt64, failure: HIDHelperWireFailure)
}

public enum HIDHelperEvent: Equatable {
    case state(sessionID: UInt64, state: HIDHelperDeviceState)
    case inputReset(sessionID: UInt64)
    case input(sessionID: UInt64, usagePage: UInt32, usage: UInt32, value: Int32)
    case report(sessionID: UInt64, reportID: UInt32, data: Data)
    case failed(sessionID: UInt64, failure: HIDHelperWireFailure)
}

public enum HIDHelperRegistrationState: Equatable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound
    case unavailable
}

public enum HIDHelperClientFailure: Error, Equatable {
    case unavailable
    case rejected(HIDHelperWireFailure)
}

public enum HIDHelperClientEvent: Equatable {
    case event(HIDHelperEvent)
    case connectionLost
}

public struct HIDHelperHandshake: Equatable {
    public let helperProtocolVersion: UInt32
    public let helperVersion: String

    public init(helperProtocolVersion: UInt32, helperVersion: String) {
        self.helperProtocolVersion = helperProtocolVersion
        self.helperVersion = helperVersion
    }
}

public struct HIDHelperUpdateCandidate: Equatable {
    public let version: String
    public let data: Data
    public let sha256: String

    public init(version: String, data: Data, sha256: String? = nil) {
        self.version = version
        self.data = data
        self.sha256 = sha256 ?? HIDHelperBinaryIdentity.sha256Hex(data)
    }
}

/// App-side transport boundary. Calls and callbacks are delivered on the main
/// run loop; tests inject fakes instead of creating an NSXPCConnection.
public protocol HIDHelperClient: AnyObject {
    var onEvent: ((HIDHelperClientEvent) -> Void)? { get set }
    func handshake(completion: @escaping (Result<HIDHelperHandshake, HIDHelperClientFailure>) -> Void)
    func start(sessionID: UInt64, completion: @escaping (Result<Void, HIDHelperClientFailure>) -> Void)
    func stop(sessionID: UInt64, completion: @escaping () -> Void)
    func performSelfUpdate(_ candidate: HIDHelperUpdateCandidate,
                           completion: @escaping (Result<Void, HIDHelperClientFailure>) -> Void)
    func invalidate()
}

/// Objective-C XPC surfaces. Only one bounded Data request and one bounded Data
/// reply/event cross the connection; no object graphs, paths or commands.
@objc public protocol HIDHelperServiceProtocol {
    func send(_ data: Data, withReply reply: @escaping (Data) -> Void)
}

@objc public protocol HIDHelperClientProtocol {
    func receive(_ data: Data)
}

/// Bounded, schema-checked XPC payload. Only Data crosses NSXPC; this codec is
/// the single parser for that Data on both sides.
public enum HIDHelperMessageCodec {
    private static let versionKey = "version"
    private static let typeKey = "type"
    private static let sessionKey = "session"
    private static let stateKey = "state"
    private static let reportIDKey = "reportID"
    private static let reportKey = "report"
    private static let usagePageKey = "usagePage"
    private static let usageKey = "usage"
    private static let valueKey = "value"
    private static let failureKey = "failure"
    private static let ioReturnKey = "ioreturn"
    private static let protocolKey = "protocol"
    private static let helperVersionKey = "helperVersion"
    private static let totalKey = "total"
    private static let targetVersionKey = "targetVersion"
    private static let shaKey = "sha256"
    private static let offsetKey = "offset"
    private static let chunkKey = "chunk"

    public static func encode(_ request: HIDHelperRequest) -> Data? {
        switch request {
        case .hello(let sessionID):
            guard sessionID > 0 else { return nil }
            return encodeObject(["type": "hello", sessionKey: sessionID])
        case .startCapture(let sessionID):
            guard sessionID > 0 else { return nil }
            return encodeObject(["type": "start", sessionKey: sessionID])
        case .stopCapture(let sessionID):
            guard sessionID > 0 else { return nil }
            return encodeObject(["type": "stop", sessionKey: sessionID])
        case .updateBegin(let sessionID, let totalBytes, let version, let expectedSHA256):
            guard sessionID > 0,
                  totalBytes > 0, totalBytes <= UInt32(HIDHelperConstants.maxHelperBinaryBytes),
                  HIDHelperVersion.isValid(version),
                  HIDHelperBinaryIdentity.validSHA256(expectedSHA256) else { return nil }
            return encodeObject([
                "type": "updateBegin", sessionKey: sessionID,
                totalKey: totalBytes, targetVersionKey: version,
                shaKey: expectedSHA256.lowercased()
            ])
        case .updateChunk(let sessionID, let offset, let data):
            guard sessionID > 0,
                  !data.isEmpty, data.count <= HIDHelperConstants.maxUpdateChunkBytes else { return nil }
            return encodeObject([
                "type": "updateChunk", sessionKey: sessionID,
                offsetKey: offset, chunkKey: data.base64EncodedString()
            ], limit: HIDHelperConstants.maxUpdateMessageBytes)
        case .updateCommit(let sessionID):
            guard sessionID > 0 else { return nil }
            return encodeObject(["type": "updateCommit", sessionKey: sessionID])
        case .updateAbort(let sessionID):
            guard sessionID > 0 else { return nil }
            return encodeObject(["type": "updateAbort", sessionKey: sessionID])
        }
    }

    public static func encode(_ reply: HIDHelperReply) -> Data? {
        switch reply {
        case .helloAck(let sessionID, let helperProtocolVersion, let helperVersion):
            guard sessionID > 0, helperProtocolVersion > 0,
                  HIDHelperVersion.isValid(helperVersion) else { return nil }
            return encodeObject([
                "type": "helloAck", sessionKey: sessionID,
                protocolKey: helperProtocolVersion, helperVersionKey: helperVersion
            ])
        case .started(let sessionID):
            guard sessionID > 0 else { return nil }
            return encodeObject(["type": "started", sessionKey: sessionID])
        case .stopped(let sessionID):
            guard sessionID > 0 else { return nil }
            return encodeObject(["type": "stopped", sessionKey: sessionID])
        case .updateAccepted(let sessionID):
            guard sessionID > 0 else { return nil }
            return encodeObject(["type": "updateAccepted", sessionKey: sessionID])
        case .updateCommitted(let sessionID):
            guard sessionID > 0 else { return nil }
            return encodeObject(["type": "updateCommitted", sessionKey: sessionID])
        case .updateAborted(let sessionID):
            guard sessionID > 0 else { return nil }
            return encodeObject(["type": "updateAborted", sessionKey: sessionID])
        case .failed(let sessionID, let failure):
            var object = failureFields(failure)
            object["type"] = "failed"
            object[sessionKey] = sessionID
            return encodeObject(object)
        }
    }

    public static func encode(_ event: HIDHelperEvent) -> Data? {
        switch event {
        case .state(let sessionID, let state):
            guard sessionID > 0 else { return nil }
            return encodeObject(["type": "state", sessionKey: sessionID, stateKey: state.rawValue])
        case .inputReset(let sessionID):
            guard sessionID > 0 else { return nil }
            return encodeObject(["type": "inputReset", sessionKey: sessionID])
        case .input(let sessionID, let usagePage, let usage, let value):
            guard sessionID > 0,
                  usagePage >= 1, usagePage <= HIDHelperConstants.maxUsagePage,
                  usage >= 1, usage <= HIDHelperConstants.maxUsage else { return nil }
            return encodeObject([
                "type": "input", sessionKey: sessionID, usagePageKey: usagePage,
                usageKey: usage, valueKey: Int64(value)
            ])
        case .report(let sessionID, let reportID, let data):
            guard sessionID > 0,
                  reportID >= 1, reportID <= HIDHelperConstants.maxReportID,
                  !data.isEmpty, data.count <= HIDHelperConstants.maxReportBytes else { return nil }
            return encodeObject([
                "type": "report", sessionKey: sessionID, reportIDKey: reportID,
                reportKey: data.base64EncodedString()
            ])
        case .failed(let sessionID, let failure):
            guard sessionID > 0 else { return nil }
            var object = failureFields(failure)
            object["type"] = "eventFailed"
            object[sessionKey] = sessionID
            return encodeObject(object)
        }
    }

    public static func decodeRequest(_ data: Data) -> HIDHelperRequest? {
        let allowsUpdateChunk = data.count > HIDHelperConstants.maxMessageBytes
            && data.count <= HIDHelperConstants.maxUpdateMessageBytes
        guard let object = decodeObject(data, limit: allowsUpdateChunk
                ? HIDHelperConstants.maxUpdateMessageBytes : HIDHelperConstants.maxMessageBytes),
              let type = object[typeKey] as? String else { return nil }
        if type != "updateChunk", data.count > HIDHelperConstants.maxMessageBytes { return nil }
        switch type {
        case "hello":
            guard keys(object, exactly: [typeKey, versionKey, sessionKey]),
                  let session = session(object), session > 0 else { return nil }
            return .hello(sessionID: session)
        case "start":
            guard keys(object, exactly: [typeKey, versionKey, sessionKey]),
                  let session = session(object), session > 0 else { return nil }
            return .startCapture(sessionID: session)
        case "stop":
            guard keys(object, exactly: [typeKey, versionKey, sessionKey]),
                  let session = session(object), session > 0 else { return nil }
            return .stopCapture(sessionID: session)
        case "updateBegin":
            guard keys(object, exactly: [typeKey, versionKey, sessionKey, totalKey, targetVersionKey, shaKey]),
                  let session = session(object), session > 0,
                  let total = unsigned(object[totalKey], max: UInt64(UInt32.max)),
                  total > 0, total <= UInt64(HIDHelperConstants.maxHelperBinaryBytes),
                  let version = object[targetVersionKey] as? String,
                  HIDHelperVersion.isValid(version),
                  let sha = object[shaKey] as? String,
                  HIDHelperBinaryIdentity.validSHA256(sha) else { return nil }
            return .updateBegin(sessionID: session, totalBytes: UInt32(total), version: version,
                                expectedSHA256: sha.lowercased())
        case "updateChunk":
            guard keys(object, exactly: [typeKey, versionKey, sessionKey, offsetKey, chunkKey]),
                  let session = session(object), session > 0,
                  let offset = unsigned(object[offsetKey], max: UInt64(UInt32.max)),
                  let encoded = object[chunkKey] as? String,
                  let chunk = Data(base64Encoded: encoded),
                  !chunk.isEmpty, chunk.count <= HIDHelperConstants.maxUpdateChunkBytes else { return nil }
            return .updateChunk(sessionID: session, offset: UInt32(offset), data: chunk)
        case "updateCommit":
            guard keys(object, exactly: [typeKey, versionKey, sessionKey]),
                  let session = session(object), session > 0 else { return nil }
            return .updateCommit(sessionID: session)
        case "updateAbort":
            guard keys(object, exactly: [typeKey, versionKey, sessionKey]),
                  let session = session(object), session > 0 else { return nil }
            return .updateAbort(sessionID: session)
        default:
            return nil
        }
    }

    public static func decodeReply(_ data: Data) -> HIDHelperReply? {
        guard let object = decodeObject(data), let type = object[typeKey] as? String else { return nil }
        switch type {
        case "helloAck":
            guard keys(object, exactly: [typeKey, versionKey, sessionKey, protocolKey, helperVersionKey]),
                  let session = session(object), session > 0,
                  let helperProtocol = unsigned(object[protocolKey], max: UInt64(UInt32.max)),
                  helperProtocol > 0,
                  let helperVersion = object[helperVersionKey] as? String,
                  HIDHelperVersion.isValid(helperVersion) else { return nil }
            return .helloAck(sessionID: session, helperProtocolVersion: UInt32(helperProtocol),
                             helperVersion: helperVersion)
        case "started":
            guard keys(object, exactly: [typeKey, versionKey, sessionKey]),
                  let session = session(object), session > 0 else { return nil }
            return .started(sessionID: session)
        case "stopped":
            guard keys(object, exactly: [typeKey, versionKey, sessionKey]),
                  let session = session(object), session > 0 else { return nil }
            return .stopped(sessionID: session)
        case "updateAccepted":
            guard keys(object, exactly: [typeKey, versionKey, sessionKey]),
                  let session = session(object), session > 0 else { return nil }
            return .updateAccepted(sessionID: session)
        case "updateCommitted":
            guard keys(object, exactly: [typeKey, versionKey, sessionKey]),
                  let session = session(object), session > 0 else { return nil }
            return .updateCommitted(sessionID: session)
        case "updateAborted":
            guard keys(object, exactly: [typeKey, versionKey, sessionKey]),
                  let session = session(object), session > 0 else { return nil }
            return .updateAborted(sessionID: session)
        case "failed":
            guard let session = session(object), let failure = decodeFailure(object) else { return nil }
            return .failed(sessionID: session, failure: failure)
        default:
            return nil
        }
    }

    public static func decodeEvent(_ data: Data) -> HIDHelperEvent? {
        guard let object = decodeObject(data), let type = object[typeKey] as? String else { return nil }
        switch type {
        case "state":
            guard keys(object, exactly: [typeKey, versionKey, sessionKey, stateKey]),
                  let session = session(object), session > 0,
                  let rawState = object[stateKey] as? String,
                  let state = HIDHelperDeviceState(rawValue: rawState) else { return nil }
            return .state(sessionID: session, state: state)
        case "inputReset":
            guard keys(object, exactly: [typeKey, versionKey, sessionKey]),
                  let session = session(object), session > 0 else { return nil }
            return .inputReset(sessionID: session)
        case "input":
            guard keys(object, exactly: [typeKey, versionKey, sessionKey, usagePageKey, usageKey, valueKey]),
                  let session = session(object), session > 0,
                  let page = unsigned(object[usagePageKey], max: UInt64(HIDHelperConstants.maxUsagePage)),
                  page >= 1,
                  let usage = unsigned(object[usageKey], max: UInt64(HIDHelperConstants.maxUsage)),
                  usage >= 1,
                  let value = signed32(object[valueKey]) else { return nil }
            return .input(sessionID: session, usagePage: UInt32(page), usage: UInt32(usage), value: value)
        case "report":
            guard keys(object, exactly: [typeKey, versionKey, sessionKey, reportIDKey, reportKey]),
                  let session = session(object), session > 0,
                  let reportID = unsigned(object[reportIDKey], max: UInt64(HIDHelperConstants.maxReportID)),
                  reportID >= 1,
                  let encoded = object[reportKey] as? String,
                  let reportData = Data(base64Encoded: encoded),
                  !reportData.isEmpty, reportData.count <= HIDHelperConstants.maxReportBytes else { return nil }
            return .report(sessionID: session, reportID: UInt32(reportID), data: reportData)
        case "eventFailed":
            guard let session = session(object), session > 0,
                  let failure = decodeFailure(object) else { return nil }
            return .failed(sessionID: session, failure: failure)
        default:
            return nil
        }
    }

    /// Best-effort protocol declaration from a bounded JSON object. Used only
    /// to answer a mismatched peer with `unsupportedVersion` instead of a
    /// generic malformed request; it never authorizes anything.
    public static func declaredProtocolVersion(_ data: Data) -> UInt32? {
        guard !data.isEmpty, data.count <= HIDHelperConstants.maxUpdateMessageBytes,
              let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any],
              let version = unsigned(dictionary[versionKey], max: UInt64(UInt32.max)) else { return nil }
        return UInt32(version)
    }

    private static func encodeObject(_ object: [String: Any],
                                     limit: Int = HIDHelperConstants.maxMessageBytes) -> Data? {
        var payload = object
        payload[versionKey] = HIDHelperConstants.protocolVersion
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              data.count <= limit else { return nil }
        return data
    }

    private static func decodeObject(_ data: Data,
                                     limit: Int = HIDHelperConstants.maxMessageBytes) -> [String: Any]? {
        guard !data.isEmpty, data.count <= limit,
              let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any],
              let version = unsigned(dictionary[versionKey], max: UInt64(UInt32.max)),
              version == UInt64(HIDHelperConstants.protocolVersion) else { return nil }
        return dictionary
    }

    private static func keys(_ object: [String: Any], exactly expected: Set<String>) -> Bool {
        Set(object.keys) == expected
    }

    private static func session(_ object: [String: Any]) -> UInt64? {
        unsigned(object[sessionKey], max: UInt64.max)
    }

    private static func unsigned(_ value: Any?, max: UInt64) -> UInt64? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(number) else { return nil }
        let text = number.stringValue
        guard let parsed = UInt64(text), parsed <= max, String(parsed) == text else { return nil }
        return parsed
    }

    private static func signed32(_ value: Any?) -> Int32? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(number) else { return nil }
        let text = number.stringValue
        guard let parsed = Int64(text), parsed >= Int64(Int32.min), parsed <= Int64(Int32.max),
              String(parsed) == text else { return nil }
        return Int32(parsed)
    }

    private static func failureFields(_ failure: HIDHelperWireFailure) -> [String: Any] {
        var fields: [String: Any] = [failureKey: failure.label]
        if case .managerOther(let code) = failure {
            fields[ioReturnKey] = String(format: "0x%08X", code)
        }
        return fields
    }

    private static func decodeFailure(_ object: [String: Any]) -> HIDHelperWireFailure? {
        guard let name = object[failureKey] as? String else { return nil }
        let baseKeys: Set<String> = [typeKey, versionKey, sessionKey, failureKey]
        let codeKeys = baseKeys.union([ioReturnKey])
        let failure: HIDHelperWireFailure
        switch name {
        case "invalidRequest": failure = .invalidRequest
        case "unauthorized": failure = .unauthorized
        case "busy": failure = .busy
        case "sessionMismatch": failure = .sessionMismatch
        case "unsupportedVersion": failure = .unsupportedVersion
        case "managerNotPrivileged": failure = .managerNotPrivileged
        case "managerNotPermitted": failure = .managerNotPermitted
        case "managerExclusiveAccess": failure = .managerExclusiveAccess
        case "updateTooLarge": failure = .updateTooLarge
        case "updateVersionRejected": failure = .updateVersionRejected
        case "updateSignatureRejected": failure = .updateSignatureRejected
        case "updateHashRejected": failure = .updateHashRejected
        case "updateArchitectureRejected": failure = .updateArchitectureRejected
        case "updateWriteFailed": failure = .updateWriteFailed
        case "managerOther":
            guard keys(object, exactly: codeKeys),
                  let hex = object[ioReturnKey] as? String,
                  hex.count == 10, hex.hasPrefix("0x"),
                  let code = UInt32(hex.dropFirst(2), radix: 16) else { return nil }
            return .managerOther(code: code)
        default:
            return nil
        }
        guard keys(object, exactly: baseKeys) else { return nil }
        return failure
    }
}
