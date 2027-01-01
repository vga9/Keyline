import Foundation
import XCTest
import KeylineHIDProtocol
import KeylineHIDHelperInstall
@testable import KeylineHIDHelperCore

private func updateSucceeded(_ result: Result<Void, HIDHelperWireFailure>) -> Bool {
    if case .success = result { return true }
    return false
}

private func updateFailure(_ result: Result<Void, HIDHelperWireFailure>) -> HIDHelperWireFailure? {
    if case .failure(let failure) = result { return failure }
    return nil
}

private let sampleHash = HIDHelperBinaryIdentity.sha256Hex(Data("sample".utf8))

/// Minimal fixture recognized by the shared binary inspector: arm64 Mach-O
/// executable header plus embedded version marker bytes.
func makeFixtureHelperHeader() -> Data {
    var data = Data()
    var magic: UInt32 = 0xFEEDFACF
    var cpuType: UInt32 = 0x0100000C
    var fileType: UInt32 = 2
    withUnsafeBytes(of: &magic) { data.append(contentsOf: $0) }
    withUnsafeBytes(of: &cpuType) { data.append(contentsOf: $0) }
    data.append(Data(repeating: 0, count: 4))
    withUnsafeBytes(of: &fileType) { data.append(contentsOf: $0) }
    data.append(Data(repeating: 0, count: 16))
    return data
}

func makeFixtureHelperBinary(version: String, payload: String = "helper-payload") -> Data {
    var data = makeFixtureHelperHeader()
    data.append(Data(("KEYLINE_HID_HELPER_VERSION=\(version)\0" + payload).utf8))
    return data
}

private final class FakeDevice: HIDHelperDeviceControlling {
    var onEvent: ((HIDHelperDeviceEvent) -> Void)?
    var startResult: HIDHelperManagerOpenResult = .success
    var startCount = 0
    var stopCount = 0

    func start() -> HIDHelperManagerOpenResult {
        startCount += 1
        return startResult
    }

    func stop() {
        stopCount += 1
    }

    func emit(_ event: HIDHelperDeviceEvent) {
        onEvent?(event)
    }
}

private final class FakeUpdater: HIDHelperUpdating {
    var beginFailure: HIDHelperWireFailure?
    var appendFailure: HIDHelperWireFailure?
    var commitResult: Result<Void, HIDHelperWireFailure> = .success(())
    var beginCalls: [(UInt64, UInt32, String, String)] = []
    var appendCalls: [(UInt64, UInt32, Int)] = []
    var commitCalls: [UInt64] = []
    var abortCalls: [UInt64] = []

    func begin(sessionID: UInt64, totalBytes: UInt32, version: String, expectedSHA256: String) -> HIDHelperWireFailure? {
        beginCalls.append((sessionID, totalBytes, version, expectedSHA256))
        return beginFailure
    }

    func append(sessionID: UInt64, offset: UInt32, data: Data) -> HIDHelperWireFailure? {
        appendCalls.append((sessionID, offset, data.count))
        return appendFailure
    }

    func commit(sessionID: UInt64) -> Result<Void, HIDHelperWireFailure> {
        commitCalls.append(sessionID)
        return commitResult
    }

    func abort(sessionID: UInt64) {
        abortCalls.append(sessionID)
    }
}

final class HIDHelperProtocolTests: XCTestCase {
    func testAllMessagesRoundTrip() throws {
        let requests: [HIDHelperRequest] = [
            .hello(sessionID: 3),
            .startCapture(sessionID: 7),
            .stopCapture(sessionID: 9),
            .updateBegin(sessionID: 11, totalBytes: 4096, version: HIDHelperConstants.helperVersion, expectedSHA256: sampleHash),
            .updateChunk(sessionID: 11, offset: 0, data: Data(repeating: 0xAB, count: 1024)),
            .updateCommit(sessionID: 11),
            .updateAbort(sessionID: 11)
        ]
        for request in requests {
            let data = try XCTUnwrap(HIDHelperMessageCodec.encode(request))
            XCTAssertLessThanOrEqual(data.count, HIDHelperConstants.maxUpdateMessageBytes)
            XCTAssertEqual(HIDHelperMessageCodec.decodeRequest(data), request)
            XCTAssertNil(HIDHelperMessageCodec.decodeReply(data))
            XCTAssertNil(HIDHelperMessageCodec.decodeEvent(data))
        }

        let replies: [HIDHelperReply] = [
            .helloAck(sessionID: 3, helperProtocolVersion: HIDHelperConstants.protocolVersion,
                      helperVersion: "12509"),
            .started(sessionID: 7), .stopped(sessionID: 7),
            .updateAccepted(sessionID: 11),
            .updateCommitted(sessionID: 11),
            .updateAborted(sessionID: 11),
            .failed(sessionID: 7, failure: .managerExclusiveAccess),
            .failed(sessionID: 0, failure: .invalidRequest),
            .failed(sessionID: 7, failure: .updateSignatureRejected),
            .failed(sessionID: 7, failure: .updateHashRejected),
            .failed(sessionID: 7, failure: .updateArchitectureRejected),
            .failed(sessionID: 7, failure: .managerOther(code: 0xE00002D7))
        ]
        for reply in replies {
            let data = try XCTUnwrap(HIDHelperMessageCodec.encode(reply))
            XCTAssertEqual(HIDHelperMessageCodec.decodeReply(data), reply)
            XCTAssertNil(HIDHelperMessageCodec.decodeRequest(data))
            XCTAssertNil(HIDHelperMessageCodec.decodeEvent(data))
        }

        let events: [HIDHelperEvent] = [
            .state(sessionID: 7, state: .captured),
            .state(sessionID: 7, state: .disconnected),
            .inputReset(sessionID: 7),
            .input(sessionID: 7, usagePage: 0x07, usage: 0x52, value: 1),
            .input(sessionID: 7, usagePage: 0x0C, usage: 0xE9, value: 0),
            .report(sessionID: 7, reportID: 1, data: Data([1, 3])),
            .failed(sessionID: 7, failure: .managerOther(code: 0xE00002C5))
        ]
        for event in events {
            let data = try XCTUnwrap(HIDHelperMessageCodec.encode(event))
            XCTAssertEqual(HIDHelperMessageCodec.decodeEvent(data), event)
            XCTAssertNil(HIDHelperMessageCodec.decodeRequest(data))
            XCTAssertNil(HIDHelperMessageCodec.decodeReply(data))
        }
    }

    func testProtectedSelfUpdateRequiresDetachedWatchdogVersion() {
        XCTAssertFalse(HIDHelperUpdatePolicy.supportsProtectedSelfUpdate(helperVersion: "12509"))
        XCTAssertFalse(HIDHelperUpdatePolicy.supportsProtectedSelfUpdate(helperVersion: "12511"))
        XCTAssertTrue(HIDHelperUpdatePolicy.supportsProtectedSelfUpdate(helperVersion: "12512"))
        XCTAssertTrue(HIDHelperUpdatePolicy.supportsProtectedSelfUpdate(helperVersion: HIDHelperConstants.helperVersion))
        XCTAssertFalse(HIDHelperUpdatePolicy.supportsProtectedSelfUpdate(helperVersion: "invalid"))
    }

    func testInvalidPayloadsAreRejected() throws {
        XCTAssertNil(HIDHelperMessageCodec.encode(.hello(sessionID: 0)))
        XCTAssertNil(HIDHelperMessageCodec.encode(.startCapture(sessionID: 0)))
        XCTAssertNil(HIDHelperMessageCodec.encode(.stopCapture(sessionID: 0)))
        XCTAssertNil(HIDHelperMessageCodec.encode(.started(sessionID: 0)))
        XCTAssertNil(HIDHelperMessageCodec.encode(.stopped(sessionID: 0)))
        XCTAssertNil(HIDHelperMessageCodec.encode(.helloAck(sessionID: 1, helperProtocolVersion: 0, helperVersion: "12509")))
        XCTAssertNil(HIDHelperMessageCodec.encode(.helloAck(sessionID: 1, helperProtocolVersion: 2, helperVersion: "bad version")))
        XCTAssertNil(HIDHelperMessageCodec.encode(.report(sessionID: 1, reportID: 0, data: Data([1]))))
        XCTAssertNil(HIDHelperMessageCodec.encode(.report(sessionID: 1, reportID: 1, data: Data())))
        XCTAssertNil(HIDHelperMessageCodec.encode(.report(
            sessionID: 1, reportID: 1, data: Data(repeating: 1, count: HIDHelperConstants.maxReportBytes + 1)
        )))
        XCTAssertNil(HIDHelperMessageCodec.encode(.input(sessionID: 1, usagePage: 0, usage: 1, value: 1)))
        XCTAssertNil(HIDHelperMessageCodec.encode(.input(sessionID: 1, usagePage: 1, usage: 0, value: 1)))
        XCTAssertNil(HIDHelperMessageCodec.encode(.input(sessionID: 1, usagePage: 0x10000, usage: 1, value: 1)))
        XCTAssertNil(HIDHelperMessageCodec.encode(.updateBegin(sessionID: 1, totalBytes: 0, version: HIDHelperConstants.helperVersion, expectedSHA256: sampleHash)))
        XCTAssertNil(HIDHelperMessageCodec.encode(.updateBegin(sessionID: 1, totalBytes: 4096, version: "old", expectedSHA256: sampleHash)))
        XCTAssertNil(HIDHelperMessageCodec.encode(.updateBegin(sessionID: 1, totalBytes: 4096, version: HIDHelperConstants.helperVersion, expectedSHA256: "short")))
        XCTAssertNil(HIDHelperMessageCodec.encode(.updateBegin(
            sessionID: 1, totalBytes: UInt32(HIDHelperConstants.maxHelperBinaryBytes + 1), version: HIDHelperConstants.helperVersion, expectedSHA256: sampleHash
        )))
        XCTAssertNil(HIDHelperMessageCodec.encode(.updateChunk(sessionID: 1, offset: 0, data: Data())))
        XCTAssertNil(HIDHelperMessageCodec.encode(.updateChunk(
            sessionID: 1, offset: 0, data: Data(repeating: 1, count: HIDHelperConstants.maxUpdateChunkBytes + 1)
        )))

        let v = HIDHelperConstants.protocolVersion
        let invalid: [Data] = [
            Data(), Data([0x00]), Data("not json".utf8),
            Data("[]".utf8), Data("{}".utf8),
            Data(#"{"version":1,"type":"hello","session":3}"#.utf8),
            Data(#"{"version":2,"type":"start","session":1}"#.utf8),
            Data(#"{"version":4,"type":"start","session":1}"#.utf8),
            Data("{\"version\":\(v),\"type\":\"unknown\",\"session\":1}".utf8),
            Data("{\"version\":\(v),\"type\":\"start\",\"session\":0}".utf8),
            Data("{\"version\":\(v),\"type\":\"start\",\"session\":-1}".utf8),
            Data("{\"version\":\(v),\"type\":\"start\",\"session\":1.5}".utf8),
            Data("{\"version\":\(v),\"type\":\"start\",\"session\":\"1\"}".utf8),
            Data("{\"version\":\(v),\"type\":\"start\",\"session\":1,\"extra\":0}".utf8),
            Data("{\"version\":\(v),\"type\":\"hello\"}".utf8),
            Data("{\"version\":\(v),\"type\":\"helloAck\",\"session\":1,\"protocol\":\(v),\"helperVersion\":\"bad\"}".utf8),
            Data("{\"version\":\(v),\"type\":\"state\",\"session\":1,\"state\":\"waiting\"}".utf8),
            Data("{\"version\":\(v),\"type\":\"input\",\"session\":1,\"usagePage\":7,\"usage\":0x52,\"value\":1.5}".utf8),
            Data("{\"version\":\(v),\"type\":\"input\",\"session\":1,\"usagePage\":7,\"usage\":0x52,\"value\":true}".utf8),
            Data("{\"version\":\(v),\"type\":\"input\",\"session\":1,\"usagePage\":0,\"usage\":0x52,\"value\":1}".utf8),
            Data("{\"version\":\(v),\"type\":\"input\",\"session\":1,\"usagePage\":7,\"usage\":0,\"value\":1}".utf8),
            Data("{\"version\":\(v),\"type\":\"input\",\"session\":1,\"usagePage\":7,\"usage\":0x52,\"value\":1,\"extra\":0}".utf8),
            Data(#"{"version":2,"type":"report","session":1,"reportID":1,"report":"%%%"}"#.utf8),
            Data("{\"version\":\(v),\"type\":\"updateBegin\",\"session\":1,\"total\":10,\"targetVersion\":\"1.2.3.4\",\"sha256\":\"\(sampleHash)\"}".utf8),
            Data("{\"version\":\(v),\"type\":\"updateBegin\",\"session\":1,\"total\":10,\"targetVersion\":\"\(HIDHelperConstants.helperVersion)\"}".utf8),
            Data("{\"version\":\(v),\"type\":\"updateBegin\",\"session\":1,\"total\":true,\"targetVersion\":\"\(HIDHelperConstants.helperVersion)\",\"sha256\":\"\(sampleHash)\"}".utf8),
            Data("{\"version\":\(v),\"type\":\"updateBegin\",\"session\":1,\"total\":10,\"targetVersion\":\"\(HIDHelperConstants.helperVersion)\",\"sha256\":\"bad\"}".utf8),
            Data("{\"version\":\(v),\"type\":\"updateBegin\",\"session\":1,\"total\":10,\"targetVersion\":\"\(HIDHelperConstants.helperVersion)\",\"sha256\":\"\(sampleHash)\",\"extra\":1}".utf8),
            Data("{\"version\":\(v),\"type\":\"updateChunk\",\"session\":1,\"offset\":1.5,\"chunk\":\"AQ==\"}".utf8),
            Data("{\"version\":\(v),\"type\":\"updateChunk\",\"session\":1,\"offset\":0,\"chunk\":\"%%%\"}".utf8),
            Data("{\"version\":\(v),\"type\":\"updateChunk\",\"session\":1,\"offset\":0,\"chunk\":\"\"}".utf8),
            Data("{\"version\":\(v),\"type\":\"failed\",\"session\":1,\"failure\":\"invalidRequest\",\"ioreturn\":\"0xE00002C1\"}".utf8),
            Data("{\"version\":\(v),\"type\":\"failed\",\"session\":1,\"failure\":\"managerOther\"}".utf8),
            Data("{\"version\":\(v),\"type\":\"failed\",\"session\":1,\"failure\":\"managerOther\",\"ioreturn\":\"nope\"}".utf8),
            Data("{\"version\":\(v),\"type\":\"failed\",\"session\":1,\"failure\":\"unknown\"}".utf8)
        ]
        for data in invalid {
            let text = String(data: data, encoding: .utf8) ?? "invalid"
            XCTAssertNil(HIDHelperMessageCodec.decodeRequest(data), text)
            XCTAssertNil(HIDHelperMessageCodec.decodeReply(data), text)
            XCTAssertNil(HIDHelperMessageCodec.decodeEvent(data), text)
        }

        let oversized = Data(repeating: 0x20, count: HIDHelperConstants.maxMessageBytes + 1)
        XCTAssertNil(HIDHelperMessageCodec.decodeRequest(oversized))
        XCTAssertNil(HIDHelperMessageCodec.decodeReply(oversized))
        XCTAssertNil(HIDHelperMessageCodec.decodeEvent(oversized))

        let hugeChunk = HIDHelperMessageCodec.encode(.updateChunk(
            sessionID: 1, offset: 0, data: Data(repeating: 0xCD, count: HIDHelperConstants.maxUpdateChunkBytes)
        ))
        XCTAssertNotNil(hugeChunk)
        let withExtraKey = try XCTUnwrap(String(data: hugeChunk!, encoding: .utf8))
            .replacingOccurrences(of: "}", with: ",\"extra\":0}")
        XCTAssertNil(HIDHelperMessageCodec.decodeRequest(Data(withExtraKey.utf8)))
        let tooBig = Data(repeating: 0x20, count: HIDHelperConstants.maxUpdateMessageBytes + 1)
        XCTAssertNil(HIDHelperMessageCodec.decodeRequest(tooBig))
    }

    func testDeclaredProtocolVersionForMismatchReply() throws {
        let old = Data(#"{"version":1,"type":"hello","session":3}"#.utf8)
        XCTAssertEqual(HIDHelperMessageCodec.declaredProtocolVersion(old), 1)
        XCTAssertNil(HIDHelperMessageCodec.declaredProtocolVersion(Data("not json".utf8)))
        XCTAssertNil(HIDHelperMessageCodec.declaredProtocolVersion(Data(#"{"version":true}"#.utf8)))
    }

    func testReportBoundsAndBase64Validation() throws {
        let maxReport = Data(repeating: 0xAB, count: HIDHelperConstants.maxReportBytes)
        let event = HIDHelperEvent.report(sessionID: 1, reportID: 0xFF, data: maxReport)
        let encoded = try XCTUnwrap(HIDHelperMessageCodec.encode(event))
        XCTAssertEqual(HIDHelperMessageCodec.decodeEvent(encoded), event)

        let tooLarge = Data(base64Encoded: Data(repeating: 0xAB, count: HIDHelperConstants.maxReportBytes + 1).base64EncodedString())!
        let object: [String: Any] = [
            "version": HIDHelperConstants.protocolVersion, "type": "report", "session": 1, "reportID": 1,
            "report": tooLarge.base64EncodedString()
        ]
        let data = try JSONSerialization.data(withJSONObject: object)
        XCTAssertNil(HIDHelperMessageCodec.decodeEvent(data))
    }

    func testUpdateChunkMaxBoundaryRoundTrip() throws {
        let chunk = Data(repeating: 0xCD, count: HIDHelperConstants.maxUpdateChunkBytes)
        let request = HIDHelperRequest.updateChunk(sessionID: 11, offset: 0, data: chunk)
        let encoded = try XCTUnwrap(HIDHelperMessageCodec.encode(request))
        XCTAssertGreaterThan(encoded.count, HIDHelperConstants.maxMessageBytes)
        XCTAssertLessThanOrEqual(encoded.count, HIDHelperConstants.maxUpdateMessageBytes)
        XCTAssertEqual(HIDHelperMessageCodec.decodeRequest(encoded), request)
    }

    func testOpenResultClassification() {
        XCTAssertEqual(HIDHelperManagerOpenResult.classify(0), .success)
        XCTAssertEqual(HIDHelperManagerOpenResult.classify(Int32(bitPattern: 0xE00002C1)), .failure(.managerNotPrivileged))
        XCTAssertEqual(HIDHelperManagerOpenResult.classify(Int32(bitPattern: 0xE00002E2)), .failure(.managerNotPermitted))
        XCTAssertEqual(HIDHelperManagerOpenResult.classify(Int32(bitPattern: 0xE00002C5)), .failure(.managerExclusiveAccess))
        XCTAssertEqual(HIDHelperManagerOpenResult.classify(Int32(bitPattern: 0xE00002D7)), .failure(.managerOther(code: 0xE00002D7)))
    }

    func testCodeSignatureRequirementIsStrictAndPinsLeafCertificate() {
        let leaf = String(repeating: "A", count: 40)
        let selfSigned = HIDHelperSigningIdentity(identifier: "local.keyline.mac", teamIdentifier: nil, leafCertificateSHA1: leaf)
        XCTAssertEqual(
            HIDHelperCodeSignatureRequirement.clientRequirement(identity: selfSigned),
            "identifier \"local.keyline.mac\" and certificate leaf = H\"\(leaf)\""
        )
        XCTAssertEqual(
            HIDHelperCodeSignatureRequirement.helperRequirement(identity: selfSigned),
            "identifier \"local.keyline.mac.hid-helper\" and certificate leaf = H\"\(leaf)\""
        )
        XCTAssertNil(HIDHelperCodeSignatureRequirement.trustRequirement(
            identifier: "bad id", identity: selfSigned
        ))
        XCTAssertNil(HIDHelperCodeSignatureRequirement.trustRequirement(
            identifier: "local.keyline.mac",
            identity: HIDHelperSigningIdentity(leafCertificateSHA1: "short")
        ))
        XCTAssertNil(HIDHelperCodeSignatureRequirement.trustRequirement(
            identifier: "local.keyline.mac",
            identity: HIDHelperSigningIdentity(leafCertificateSHA1: String(repeating: "G", count: 40))
        ))
        XCTAssertNil(HIDHelperCodeSignatureRequirement.trustRequirement(
            identifier: "local.keyline.mac", identity: HIDHelperSigningIdentity()
        ))
        XCTAssertNil(HIDHelperCodeSignatureRequirement.trustRequirement(
            identifier: "local.keyline.mac",
            identity: HIDHelperSigningIdentity(teamIdentifier: "bad team", leafCertificateSHA1: leaf)
        ))
        XCTAssertEqual(
            HIDHelperCodeSignatureRequirement.clientRequirement(teamIdentifier: "TEAMID1234"),
            "anchor apple generic and identifier \"local.keyline.mac\" and certificate leaf[subject.OU] = \"TEAMID1234\""
        )
        XCTAssertEqual(
            HIDHelperCodeSignatureRequirement.helperRequirement(teamIdentifier: "TEAMID1234"),
            "anchor apple generic and identifier \"local.keyline.mac.hid-helper\" and certificate leaf[subject.OU] = \"TEAMID1234\""
        )
        XCTAssertNil(HIDHelperCodeSignatureRequirement.clientRequirement(teamIdentifier: ""))
        XCTAssertNil(HIDHelperCodeSignatureRequirement.clientRequirement(teamIdentifier: "TEAM\" or true or \""))
        XCTAssertNil(HIDHelperCodeSignatureRequirement.clientRequirement(teamIdentifier: "TEAM ID"))
        XCTAssertNil(HIDHelperCodeSignatureRequirement.clientRequirement(bundleIdentifier: "bad id", teamIdentifier: "TEAMID1234"))
        XCTAssertNil(HIDHelperCodeSignatureRequirement.helperRequirement(teamIdentifier: "bad team"))
    }

    func testPeerAuthorizationRejectsForeignAndInvalidClients() {
        let leaf = String(repeating: "B", count: 40)
        let policy = HIDHelperPeerAuthorization(
            identity: HIDHelperSigningIdentity(leafCertificateSHA1: leaf)
        )
        let expected = "identifier \"local.keyline.mac\" and certificate leaf = H\"\(leaf)\""
        XCTAssertEqual(policy.requirementString, expected)
        var seen: [(Int32, String)] = []
        XCTAssertTrue(policy.authorize(pid: 42) { pid, requirement in
            seen.append((pid, requirement))
            return requirement == expected
        })
        XCTAssertEqual(seen.first?.0, 42)
        XCTAssertFalse(policy.authorize(pid: 42) { _, _ in false })
        XCTAssertFalse(policy.authorize(pid: 0) { _, _ in true })
        // Audit-token seam rejects empty tokens/foreign identities without PID data.
        XCTAssertTrue(policy.authorize(auditToken: Data(repeating: 0x11, count: 32)) { token, requirement in
            token.count == 32 && requirement == expected
        })
        XCTAssertFalse(policy.authorize(auditToken: Data()) { _, _ in true })
        XCTAssertFalse(policy.authorize(auditToken: Data(repeating: 0x11, count: 32)) { _, _ in false })
        let unavailable = HIDHelperPeerAuthorization(
            identity: HIDHelperSigningIdentity(teamIdentifier: "bad team", leafCertificateSHA1: leaf)
        )
        XCTAssertNil(unavailable.requirementString)
        XCTAssertFalse(unavailable.authorize(pid: 42) { _, _ in true })
        XCTAssertFalse(unavailable.authorize(auditToken: Data(repeating: 0x11, count: 32)) { _, _ in true })
    }

    func testVersionAndUpdatePolicy() {
        XCTAssertTrue(HIDHelperVersion.isValid("12509"))
        XCTAssertTrue(HIDHelperVersion.isValid("1.5.3"))
        XCTAssertTrue(HIDHelperVersion.isValid("12509.1"))
        XCTAssertTrue(HIDHelperVersion.isValid("12509.2"))
        XCTAssertFalse(HIDHelperVersion.isValid(""))
        XCTAssertFalse(HIDHelperVersion.isValid("1.2.3.4"))
        XCTAssertFalse(HIDHelperVersion.isValid("01"))
        XCTAssertFalse(HIDHelperVersion.isValid("1.05"))
        XCTAssertFalse(HIDHelperVersion.isValid("1..2"))
        XCTAssertFalse(HIDHelperVersion.isValid("v1.2"))
        XCTAssertFalse(HIDHelperVersion.isValid("1.2 beta"))
        XCTAssertFalse(HIDHelperVersion.isValid("1234567890"))
        XCTAssertFalse(HIDHelperVersion.isValid(String(repeating: "1", count: 33)))
        XCTAssertEqual(HIDHelperVersion.compare("12509", HIDHelperConstants.helperVersion), -1)
        XCTAssertEqual(HIDHelperVersion.compare("12510", HIDHelperConstants.helperVersion), -1)
        XCTAssertEqual(HIDHelperVersion.compare(HIDHelperConstants.helperVersion, "12509.2"), 1)
        XCTAssertTrue(HIDHelperVersion.isNewer(HIDHelperConstants.helperVersion, than: "12509.2"))
        XCTAssertTrue(HIDHelperVersion.isNewer(HIDHelperConstants.helperVersion, than: "12510"))
        XCTAssertFalse(HIDHelperVersion.isNewer("12510", than: HIDHelperConstants.helperVersion))
        XCTAssertEqual(HIDHelperVersion.compare("1.5.3", "1.5.3"), 0)
        XCTAssertEqual(HIDHelperVersion.compare("1.6", "1.5.9"), 1)
        XCTAssertNil(HIDHelperVersion.compare("bad", "1"))

        XCTAssertEqual(HIDHelperUpdatePolicy.validate(
            candidateVersion: HIDHelperConstants.helperVersion, currentVersion: "12510",
            expectedSHA256: sampleHash, actualSHA256: sampleHash, binaryVersion: HIDHelperConstants.helperVersion,
            signatureValid: true, identityMatches: true, identifierMatches: true,
            architectureValid: true
        ), .accepted)
        XCTAssertEqual(HIDHelperUpdatePolicy.validateVersion(candidate: HIDHelperConstants.helperVersion, current: "12510"), .accepted)
        XCTAssertEqual(HIDHelperUpdatePolicy.validate(
            candidateVersion: HIDHelperConstants.helperVersion, currentVersion: "12509",
            expectedSHA256: sampleHash, actualSHA256: sampleHash, binaryVersion: HIDHelperConstants.helperVersion,
            signatureValid: true, identityMatches: true, identifierMatches: true,
            architectureValid: true
        ), .accepted)
        XCTAssertEqual(HIDHelperUpdatePolicy.validate(
            candidateVersion: HIDHelperConstants.helperVersion, currentVersion: "12509.2",
            expectedSHA256: sampleHash, actualSHA256: sampleHash, binaryVersion: HIDHelperConstants.helperVersion,
            signatureValid: true, identityMatches: true, identifierMatches: true,
            architectureValid: true
        ), .accepted)
        XCTAssertEqual(HIDHelperUpdatePolicy.validate(
            candidateVersion: "12509", currentVersion: "12509",
            expectedSHA256: sampleHash, actualSHA256: sampleHash, binaryVersion: "12509",
            signatureValid: true, identityMatches: true, identifierMatches: true,
            architectureValid: true
        ), .rejected(.versionNotNewer))
        XCTAssertEqual(HIDHelperUpdatePolicy.validate(
            candidateVersion: "12509", currentVersion: HIDHelperConstants.helperVersion,
            expectedSHA256: sampleHash, actualSHA256: sampleHash, binaryVersion: "12509",
            signatureValid: true, identityMatches: true, identifierMatches: true,
            architectureValid: true
        ), .rejected(.versionNotNewer))
        XCTAssertEqual(HIDHelperUpdatePolicy.validate(
            candidateVersion: HIDHelperConstants.helperVersion, currentVersion: "12509",
            expectedSHA256: sampleHash,
            actualSHA256: HIDHelperBinaryIdentity.sha256Hex(Data("other".utf8)),
            binaryVersion: HIDHelperConstants.helperVersion,
            signatureValid: true, identityMatches: true, identifierMatches: true,
            architectureValid: true
        ), .rejected(.hashMismatch))
        XCTAssertEqual(HIDHelperUpdatePolicy.validate(
            candidateVersion: HIDHelperConstants.helperVersion, currentVersion: "12509",
            expectedSHA256: sampleHash, actualSHA256: sampleHash, binaryVersion: "12509",
            signatureValid: true, identityMatches: true, identifierMatches: true,
            architectureValid: true
        ), .rejected(.binaryVersionMismatch))
        XCTAssertEqual(HIDHelperUpdatePolicy.validate(
            candidateVersion: HIDHelperConstants.helperVersion, currentVersion: "12509",
            expectedSHA256: sampleHash, actualSHA256: sampleHash, binaryVersion: HIDHelperConstants.helperVersion,
            signatureValid: false, identityMatches: true, identifierMatches: true,
            architectureValid: true
        ), .rejected(.signatureInvalid))
        XCTAssertEqual(HIDHelperUpdatePolicy.validate(
            candidateVersion: HIDHelperConstants.helperVersion, currentVersion: "12509",
            expectedSHA256: sampleHash, actualSHA256: sampleHash, binaryVersion: HIDHelperConstants.helperVersion,
            signatureValid: true, identityMatches: false, identifierMatches: true,
            architectureValid: true
        ), .rejected(.identityMismatch))
        XCTAssertEqual(HIDHelperUpdatePolicy.validate(
            candidateVersion: HIDHelperConstants.helperVersion, currentVersion: "12509",
            expectedSHA256: sampleHash, actualSHA256: sampleHash, binaryVersion: HIDHelperConstants.helperVersion,
            signatureValid: true, identityMatches: true, identifierMatches: false,
            architectureValid: true
        ), .rejected(.identifierMismatch))
        XCTAssertEqual(HIDHelperUpdatePolicy.validate(
            candidateVersion: HIDHelperConstants.helperVersion, currentVersion: "12509",
            expectedSHA256: sampleHash, actualSHA256: sampleHash, binaryVersion: HIDHelperConstants.helperVersion,
            signatureValid: true, identityMatches: true, identifierMatches: true,
            architectureValid: false
        ), .rejected(.architectureInvalid))
        XCTAssertEqual(HIDHelperUpdatePolicy.validate(
            candidateVersion: "bad", currentVersion: "12509",
            expectedSHA256: sampleHash, actualSHA256: sampleHash, binaryVersion: "bad",
            signatureValid: true, identityMatches: true, identifierMatches: true,
            architectureValid: true
        ), .rejected(.invalidVersion))

        let handshake = HIDHelperHandshake(helperProtocolVersion: HIDHelperConstants.protocolVersion,
                                           helperVersion: "12509")
        XCTAssertEqual(HIDHelperHandshakePolicy.evaluate(handshake: handshake, expectedHelperVersion: "12509"), .compatible)
        XCTAssertEqual(HIDHelperHandshakePolicy.evaluate(handshake: handshake, expectedHelperVersion: HIDHelperConstants.helperVersion), .needsUpdate)
        let previousBuildHandshake = HIDHelperHandshake(helperProtocolVersion: HIDHelperConstants.protocolVersion,
                                                        helperVersion: "12510")
        XCTAssertEqual(HIDHelperHandshakePolicy.evaluate(handshake: previousBuildHandshake,
                                                         expectedHelperVersion: HIDHelperConstants.helperVersion), .needsUpdate)
        XCTAssertEqual(HIDHelperHandshakePolicy.evaluate(handshake: handshake, expectedHelperVersion: "12508"), .compatible)
        XCTAssertEqual(HIDHelperHandshakePolicy.evaluate(
            handshake: HIDHelperHandshake(helperProtocolVersion: 2, helperVersion: "12509"),
            expectedHelperVersion: "12509"
        ), .unsupportedProtocol)
        XCTAssertEqual(HIDHelperHandshakePolicy.evaluate(
            handshake: HIDHelperHandshake(helperProtocolVersion: HIDHelperConstants.protocolVersion, helperVersion: "bad"),
            expectedHelperVersion: "12509"
        ), .invalidVersion)
    }

    func testBinaryIdentityAndPlistPolicyAreStrict() throws {
        let candidate = makeFixtureHelperBinary(version: "12509.2")
        let inspection = try XCTUnwrap(HIDHelperBinaryIdentity.inspect(data: candidate))
        XCTAssertEqual(inspection.markerVersion, "12509.2")
        XCTAssertTrue(inspection.isARM64Executable)
        XCTAssertEqual(inspection.sha256, HIDHelperBinaryIdentity.sha256Hex(candidate))
        XCTAssertTrue(HIDHelperBinaryIdentity.validSHA256(inspection.sha256))
        XCTAssertFalse(HIDHelperBinaryIdentity.validSHA256("short"))
        let plain = try XCTUnwrap(HIDHelperBinaryIdentity.inspect(data: Data("plain".utf8)))
        XCTAssertNil(plain.markerVersion)
        XCTAssertFalse(plain.isARM64Executable)
        XCTAssertNil(HIDHelperBinaryIdentity.embeddedVersion(in: Data("no marker".utf8)))
        XCTAssertFalse(HIDHelperBinaryIdentity.isARM64MachOExecutable(Data(repeating: 0, count: 64)))

        let expected = Data(HIDHelperConstants.expectedDaemonPlistXML.utf8)
        XCTAssertTrue(HIDHelperPlistPolicy.validateExpectedBytes(expected))
        let dict: [String: Any] = [
            "Label": HIDHelperConstants.machServiceName,
            "Program": HIDHelperConstants.installedHelperPath,
            "MachServices": [HIDHelperConstants.machServiceName: true]
        ]
        let canonical = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        XCTAssertTrue(HIDHelperPlistPolicy.validate(data: canonical))
        XCTAssertFalse(HIDHelperPlistPolicy.validateExpectedBytes(canonical))
        var extra = dict
        extra["ProgramArguments"] = ["/tmp/evil"]
        let extraData = try PropertyListSerialization.data(fromPropertyList: extra, format: .xml, options: 0)
        XCTAssertFalse(HIDHelperPlistPolicy.validate(data: extraData))
        for key in ["EnvironmentVariables", "UserName", "KeepAlive", "RunAtLoad", "StandardOutPath", "StandardErrorPath"] {
            var mutated = dict
            mutated[key] = key == "UserName" ? "root" : true
            let data = try PropertyListSerialization.data(fromPropertyList: mutated, format: .xml, options: 0)
            XCTAssertFalse(HIDHelperPlistPolicy.validate(data: data), key)
        }
        var wrongService: [String: Any] = dict
        wrongService["MachServices"] = [HIDHelperConstants.machServiceName: "true"]
        XCTAssertFalse(HIDHelperPlistPolicy.validate(data: try PropertyListSerialization.data(
            fromPropertyList: wrongService, format: .xml, options: 0
        )))
        var extraService: [String: Any] = dict
        extraService["MachServices"] = [HIDHelperConstants.machServiceName: true, "evil": true]
        XCTAssertFalse(HIDHelperPlistPolicy.validate(data: try PropertyListSerialization.data(
            fromPropertyList: extraService, format: .xml, options: 0
        )))
    }

    func testEmbeddedVersionSkipsBarePrefixConstantAndMalformedMarkers() throws {
        // Real built helper layout: the bare `KEYLINE_HID_HELPER_VERSION=`
        // prefix constant (followed by NUL) appears before the versioned
        // build marker. The first occurrence must not hide the valid marker.
        var data = makeFixtureHelperHeader()
        data.append(Data("KEYLINE_HID_HELPER_VERSION=\0".utf8))
        data.append(Data("local.keyline.mac.hid-helper\0".utf8))
        data.append(Data("KEYLINE_HID_HELPER_VERSION=12509.2\0".utf8))
        let inspection = try XCTUnwrap(HIDHelperBinaryIdentity.inspect(data: data))
        XCTAssertEqual(inspection.markerVersion, "12509.2")
        XCTAssertTrue(inspection.isARM64Executable)
        XCTAssertTrue(inspection.isValidVersionedCandidate)
        XCTAssertEqual(inspection.sha256, HIDHelperBinaryIdentity.sha256Hex(data))
        XCTAssertEqual(inspection.byteCount, data.count)

        // Invalid, oversized and truncated-looking values are skipped; the
        // first valid version in file order wins.
        var mixed = makeFixtureHelperHeader()
        mixed.append(Data("KEYLINE_HID_HELPER_VERSION=\0".utf8))
        mixed.append(Data("KEYLINE_HID_HELPER_VERSION=1234567890\0".utf8))
        mixed.append(Data("KEYLINE_HID_HELPER_VERSION=1..2\0".utf8))
        mixed.append(Data("KEYLINE_HID_HELPER_VERSION=12509.\0".utf8))
        mixed.append(Data("KEYLINE_HID_HELPER_VERSION=12509.2\0".utf8))
        mixed.append(Data("KEYLINE_HID_HELPER_VERSION=\(HIDHelperConstants.helperVersion)\0".utf8))
        XCTAssertEqual(HIDHelperBinaryIdentity.embeddedVersion(in: mixed), "12509.2")

        // Nested/overlapping prefix text still finds the later valid marker.
        let nested = Data("KEYLINE_HID_HELPER_VERSION=KEYLINE_HID_HELPER_VERSION=12509.2\0".utf8)
        XCTAssertEqual(HIDHelperBinaryIdentity.embeddedVersion(in: nested), "12509.2")

        // Marker at EOF without a terminator still parses when valid.
        XCTAssertEqual(
            HIDHelperBinaryIdentity.embeddedVersion(in: Data("KEYLINE_HID_HELPER_VERSION=12509.2".utf8)),
            "12509.2"
        )
        let oversizedDigits = "KEYLINE_HID_HELPER_VERSION=" + String(repeating: "1", count: 40)
            + "KEYLINE_HID_HELPER_VERSION=12509.2"
        XCTAssertEqual(HIDHelperBinaryIdentity.embeddedVersion(in: Data(oversizedDigits.utf8)), "12509.2")

        // No valid marker: nil, and the rest of inspect stays bounded/stable.
        XCTAssertNil(HIDHelperBinaryIdentity.embeddedVersion(in: Data()))
        XCTAssertNil(HIDHelperBinaryIdentity.embeddedVersion(
            in: Data("KEYLINE_HID_HELPER_VERSION=\0payload".utf8)
        ))
        XCTAssertNil(HIDHelperBinaryIdentity.embeddedVersion(
            in: Data("KEYLINE_HID_HELPER_VERSION=".utf8)
        ))
        XCTAssertNil(HIDHelperBinaryIdentity.embeddedVersion(
            in: Data("KEYLINE_HID_HELPER_VERSION=12509.".utf8)
        ))
        XCTAssertNil(HIDHelperBinaryIdentity.embeddedVersion(
            in: Data("KEYLINE_HID_HELPER_VERSION=9999999999\0".utf8)
        ))
        let bareOnly = makeFixtureHelperBinary(version: "")
        let bareInspection = try XCTUnwrap(HIDHelperBinaryIdentity.inspect(data: bareOnly))
        XCTAssertNil(bareInspection.markerVersion)
        XCTAssertFalse(bareInspection.isValidVersionedCandidate)
        XCTAssertTrue(bareInspection.isARM64Executable)
        XCTAssertEqual(bareInspection.sha256, HIDHelperBinaryIdentity.sha256Hex(bareOnly))

        var oversized = Data("KEYLINE_HID_HELPER_VERSION=12509.2\0".utf8)
        oversized.append(Data(count: HIDHelperConstants.maxHelperBinaryBytes))
        XCTAssertNil(HIDHelperBinaryIdentity.embeddedVersion(in: oversized))
        XCTAssertNil(HIDHelperBinaryIdentity.inspect(data: oversized))
    }

    func testConnectionGateSingleAuthorizedClientSeam() {
        let gate = HIDHelperConnectionGate()
        XCTAssertEqual(gate.admit(authorized: false), .rejected(.unauthorized))
        XCTAssertFalse(gate.hasActiveClient)
        XCTAssertEqual(gate.admit(authorized: true), .accepted)
        XCTAssertTrue(gate.hasActiveClient)
        XCTAssertEqual(gate.admit(authorized: true), .rejected(.busy))
        XCTAssertEqual(gate.admit(authorized: false), .rejected(.unauthorized))
        XCTAssertTrue(gate.hasActiveClient)
        gate.close()
        XCTAssertFalse(gate.hasActiveClient)
        XCTAssertEqual(gate.admit(authorized: true), .accepted)
    }

    func testCollectionTrackerEmitsTopologyChangeForSiblingRemoval() {
        var tracker = HIDHelperCollectionTracker<Int>()
        XCTAssertEqual(tracker.matched(1), .captured)
        XCTAssertEqual(tracker.matched(2), .none)
        XCTAssertEqual(tracker.matched(2), .none)
        XCTAssertEqual(tracker.removed(1), .topologyChanged)
        XCTAssertEqual(tracker.removed(99), .none)
        XCTAssertTrue(tracker.isCaptured)
        XCTAssertEqual(tracker.removed(2), .disconnected)
        XCTAssertFalse(tracker.isCaptured)
        XCTAssertEqual(tracker.removed(2), .none)
        XCTAssertEqual(tracker.matched(3), .captured)
        XCTAssertEqual(tracker.matched(4), .none)
        XCTAssertEqual(tracker.removed(3), .topologyChanged)
        XCTAssertEqual(tracker.removed(4), .disconnected)
        tracker.reset()
        XCTAssertEqual(tracker.matched(5), .captured)
    }

    func testInputSurfaceClassifierSelectsRawOrStructured() {
        let keyboard = HIDHelperInputSurface.Element(usagePage: 0x07, usage: 0x52)
        let legacy = HIDHelperInputSurface.Element(usagePage: 0x0C, usage: 0x03)
        let volume = HIDHelperInputSurface.Element(usagePage: 0x0C, usage: 0xE9)
        let xAxis = HIDHelperInputSurface.Element(usagePage: 0x01, usage: 0x30)
        let mouseButton = HIDHelperInputSurface.Element(usagePage: 0x09, usage: 0x01)
        let powerDown = HIDHelperInputSurface.Element(usagePage: 0x01, usage: 0x81)
        XCTAssertFalse(HIDHelperInputSurface.prefersRawReports(primaryUsagePage: 0x01, elements: []))
        XCTAssertFalse(HIDHelperInputSurface.prefersRawReports(primaryUsagePage: 0x0C, elements: [keyboard]))
        XCTAssertFalse(HIDHelperInputSurface.prefersRawReports(primaryUsagePage: 0x0C, elements: [volume]))
        XCTAssertTrue(HIDHelperInputSurface.prefersRawReports(primaryUsagePage: 0x0C, elements: [legacy]))
        XCTAssertTrue(HIDHelperInputSurface.prefersRawReports(primaryUsagePage: nil, elements: []))
        // Generic Desktop pointer/axis-only collections are explicitly ignored
        // (never raw Consumer bytes, never Power/button edges); keyboard and
        // system-control collections use structured usage values.
        XCTAssertEqual(HIDHelperInputSurface.inputPath(primaryUsagePage: 0x01, elements: [xAxis, mouseButton]), .ignored)
        XCTAssertEqual(HIDHelperInputSurface.inputPath(primaryUsagePage: 0x01, elements: []), .ignored)
        XCTAssertEqual(HIDHelperInputSurface.inputPath(primaryUsagePage: 0x01, elements: [xAxis, keyboard]), .structured)
        XCTAssertEqual(HIDHelperInputSurface.inputPath(primaryUsagePage: 0x01, elements: [powerDown]), .structured)
        XCTAssertEqual(HIDHelperInputSurface.inputPath(primaryUsagePage: 0x0C, elements: [legacy]), .raw)
        XCTAssertEqual(HIDHelperInputSurface.inputPath(primaryUsagePage: 0x0C, elements: [volume]), .structured)
        XCTAssertEqual(HIDHelperInputSurface.inputPath(primaryUsagePage: nil, elements: []), .raw)

        // Nil/unclassified/removed collection modes suppress both forwarding
        // paths (no double forward during match/removal races).
        var state = HIDHelperInputForwardingState()
        XCTAssertEqual(state.routeReport(forKey: 1), .drop)
        XCTAssertEqual(state.routeInputValue(forKey: 1), .drop)
        XCTAssertEqual(state.droppedUnclassifiedReportCount, 1)
        XCTAssertEqual(state.droppedUnclassifiedValueCount, 1)
        state.set(.raw, forKey: 1)
        XCTAssertEqual(state.routeReport(forKey: 1), .forwardRawReport)
        XCTAssertEqual(state.routeInputValue(forKey: 1), .drop)
        state.set(.structured, forKey: 2)
        XCTAssertEqual(state.routeReport(forKey: 2), .drop)
        XCTAssertEqual(state.routeInputValue(forKey: 2), .forwardInputValue)
        state.set(.ignored, forKey: 3)
        XCTAssertEqual(state.routeReport(forKey: 3), .drop)
        XCTAssertEqual(state.routeInputValue(forKey: 3), .drop)
        XCTAssertEqual(state.droppedIgnoredReportCount, 1)
        XCTAssertEqual(state.droppedIgnoredValueCount, 1)
        state.remove(key: 2)
        XCTAssertEqual(state.routeReport(forKey: 2), .drop)
        XCTAssertEqual(state.routeInputValue(forKey: 2), .drop)
        XCTAssertEqual(state.droppedUnclassifiedReportCount, 2)
        XCTAssertEqual(state.droppedUnclassifiedValueCount, 2)
        state.reset()
        XCTAssertNil(state.path(forKey: 1))
        XCTAssertEqual(state.routeReport(forKey: 1), .drop)
        XCTAssertEqual(state.droppedUnclassifiedReportCount, 3)

        // Shared update timing: app retry window must cover watchdog + grace.
        XCTAssertEqual(HIDHelperUpdateTiming.healthConfirmationTimeout, 15)
        XCTAssertGreaterThanOrEqual(
            HIDHelperUpdateTiming.postUpdateHealthRetryWindow,
            HIDHelperUpdateTiming.healthConfirmationTimeout + HIDHelperUpdateTiming.postUpdateHealthGrace
        )
        XCTAssertEqual(HIDHelperFileUpdater.healthConfirmationTimeout, HIDHelperUpdateTiming.healthConfirmationTimeout)
    }
}

final class HIDHelperServiceTests: XCTestCase {
    private func makeService(result: HIDHelperManagerOpenResult = .success)
        -> (HIDHelperService, FakeDevice, () -> [String], () -> [HIDHelperEvent]) {
        let device = FakeDevice()
        device.startResult = result
        var logs: [String] = []
        let service = HIDHelperService(device: device, log: { logs.append($0) })
        var events: [HIDHelperEvent] = []
        service.onEvent = { events.append($0) }
        return (service, device, { logs }, { events })
    }

    func testHelloHandshakeReportsProtocolAndVersion() {
        let (service, device, logs, _) = makeService()
        XCTAssertEqual(service.handle(request: .hello(sessionID: 3)), .failed(sessionID: 0, failure: .unauthorized))
        service.clientConnected()
        XCTAssertEqual(
            service.handle(request: .hello(sessionID: 3)),
            .helloAck(sessionID: 3, helperProtocolVersion: HIDHelperConstants.protocolVersion,
                       helperVersion: HIDHelperConstants.helperVersion)
        )
        XCTAssertEqual(device.startCount, 0)
        XCTAssertTrue(logs().contains {
            $0.contains("handshake protocol=\(HIDHelperConstants.protocolVersion) version=\(HIDHelperConstants.helperVersion)")
        })
    }

    func testClientDoesNotSeizeUntilRequestAndStopsOnDisconnect() {
        let (service, device, logs, events) = makeService()
        service.clientConnected()
        XCTAssertEqual(device.startCount, 0)
        XCTAssertNil(service.sessionForTesting)

        let started = service.handle(request: .startCapture(sessionID: 42))
        XCTAssertEqual(started, .started(sessionID: 42))
        XCTAssertEqual(device.startCount, 1)
        XCTAssertEqual(service.sessionForTesting, 42)
        XCTAssertEqual(events(), [])

        XCTAssertEqual(service.handle(request: .startCapture(sessionID: 42)), .started(sessionID: 42))
        XCTAssertEqual(device.startCount, 1)
        XCTAssertEqual(service.handle(request: .startCapture(sessionID: 43)), .failed(sessionID: 43, failure: .busy))
        XCTAssertEqual(device.startCount, 1)
        XCTAssertEqual(service.handle(request: .stopCapture(sessionID: 43)), .failed(sessionID: 43, failure: .sessionMismatch))
        XCTAssertEqual(device.stopCount, 0)

        device.emit(.deviceConnected)
        device.emit(.deviceConnected)
        device.emit(.report(reportID: 1, data: Data([1, 3])))
        XCTAssertEqual(events(), [
            .state(sessionID: 42, state: .captured),
            .report(sessionID: 42, reportID: 1, data: Data([1, 3]))
        ])
        device.emit(.deviceDisconnected)
        device.emit(.deviceDisconnected)
        device.emit(.report(reportID: 1, data: Data([1, 0])))
        XCTAssertEqual(events().last, .state(sessionID: 42, state: .disconnected))

        service.clientDisconnected()
        XCTAssertEqual(device.stopCount, 1)
        XCTAssertNil(service.sessionForTesting)
        device.emit(.deviceConnected)
        XCTAssertEqual(events().count, 3)
        service.clientDisconnected()
        XCTAssertEqual(device.stopCount, 1)
        XCTAssertTrue(logs().contains("[HID-HELPER] session stopped reason=clientDisconnected reports=1 dropped=1"))
    }

    func testTopologyChangeEmitsInputResetWhileSiblingRemainsCaptured() {
        let (service, device, logs, events) = makeService()
        service.clientConnected()
        XCTAssertEqual(service.handle(request: .startCapture(sessionID: 44)), .started(sessionID: 44))
        device.emit(.deviceConnected)
        XCTAssertEqual(events(), [.state(sessionID: 44, state: .captured)])
        device.emit(.topologyChanged)
        XCTAssertEqual(events().last, .inputReset(sessionID: 44))
        XCTAssertTrue(service.isCapturedForTesting)
        device.emit(.deviceDisconnected)
        XCTAssertEqual(events().last, .state(sessionID: 44, state: .disconnected))
        XCTAssertTrue(logs().contains("[HID-HELPER] input reset reason=topologyChanged mode=seize"))
        // Not captured: topology change is ignored.
        device.emit(.topologyChanged)
        XCTAssertEqual(events().filter { $0 == .inputReset(sessionID: 44) }.count, 1)
    }

    func testInputValuesForwardOnlyWhileCapturedAndAreBounded() {
        let (service, device, _, events) = makeService()
        service.clientConnected()
        XCTAssertEqual(service.handle(request: .startCapture(sessionID: 45)), .started(sessionID: 45))
        device.emit(.input(usagePage: 0x07, usage: 0x52, value: 1))
        XCTAssertEqual(events(), [])
        device.emit(.deviceConnected)
        device.emit(.input(usagePage: 0x07, usage: 0x52, value: 1))
        device.emit(.input(usagePage: 0x0C, usage: 0xE9, value: 0))
        device.emit(.input(usagePage: 0, usage: 1, value: 1))
        XCTAssertEqual(events().suffix(2), [
            .input(sessionID: 45, usagePage: 0x07, usage: 0x52, value: 1),
            .input(sessionID: 45, usagePage: 0x0C, usage: 0xE9, value: 0)
        ])
        XCTAssertEqual(service.droppedReportCountForTesting, 2)
    }

    func testStopRequestReleasesAndReconnectStartsFreshSession() {
        let (service, device, _, _) = makeService()
        service.clientConnected()
        XCTAssertEqual(service.handle(request: .startCapture(sessionID: 5)), .started(sessionID: 5))
        XCTAssertEqual(service.handle(request: .stopCapture(sessionID: 5)), .stopped(sessionID: 5))
        XCTAssertEqual(device.stopCount, 1)
        XCTAssertNil(service.sessionForTesting)
        XCTAssertEqual(service.handle(request: .stopCapture(sessionID: 5)), .stopped(sessionID: 5))
        XCTAssertEqual(device.stopCount, 1)
        service.clientDisconnected()
        service.clientConnected()
        XCTAssertEqual(service.handle(request: .startCapture(sessionID: 6)), .started(sessionID: 6))
        XCTAssertEqual(device.startCount, 2)
        XCTAssertEqual(service.sessionForTesting, 6)
    }

    func testStartFailuresDoNotCreateSessionOrSeizeTwice() {
        for failure in [
            HIDHelperWireFailure.managerNotPrivileged,
            .managerNotPermitted,
            .managerExclusiveAccess,
            .managerOther(code: 0xE00002D7)
        ] {
            let (service, device, logs, events) = makeService(result: .failure(failure))
            service.clientConnected()
            XCTAssertEqual(service.handle(request: .startCapture(sessionID: 8)), .failed(sessionID: 8, failure: failure))
            XCTAssertEqual(device.startCount, 1)
            XCTAssertEqual(device.stopCount, 0)
            XCTAssertNil(service.sessionForTesting)
            XCTAssertEqual(events(), [])
            XCTAssertTrue(logs().contains { $0.contains("manager open failed reason=\(failure.label)") })
            XCTAssertTrue(logs().allSatisfy { $0.range(of: "0x", options: .regularExpression) == nil || failure.ioreturnHex != nil })
            service.clientDisconnected()
            XCTAssertEqual(device.stopCount, 0)
        }
    }

    func testNoDeviceStaysWaitingAndReconnectEventsAreAggregated() {
        let (service, device, _, events) = makeService()
        service.clientConnected()
        XCTAssertEqual(service.handle(request: .startCapture(sessionID: 11)), .started(sessionID: 11))
        XCTAssertEqual(events(), [])
        device.emit(.deviceConnected)
        XCTAssertEqual(events(), [.state(sessionID: 11, state: .captured)])
        device.emit(.deviceDisconnected)
        device.emit(.deviceConnected)
        XCTAssertEqual(events(), [
            .state(sessionID: 11, state: .captured),
            .state(sessionID: 11, state: .disconnected),
            .state(sessionID: 11, state: .captured)
        ])
    }

    func testMatchFailureEventAndInvalidReportAreDroppedSafely() {
        let (service, device, logs, events) = makeService()
        service.clientConnected()
        XCTAssertEqual(service.handle(request: .startCapture(sessionID: 12)), .started(sessionID: 12))
        device.emit(.matchFailed(.managerExclusiveAccess))
        XCTAssertEqual(events(), [.failed(sessionID: 12, failure: .managerExclusiveAccess)])
        XCTAssertEqual(service.handle(request: .startCapture(sessionID: 13)), .failed(sessionID: 13, failure: .busy))

        device.emit(.report(reportID: 0, data: Data([1, 2, 3, 4, 5])))
        device.emit(.report(reportID: 1, data: Data()))
        device.emit(.report(reportID: 1, data: Data(repeating: 0xAB, count: HIDHelperConstants.maxReportBytes + 1)))
        XCTAssertEqual(events().count, 1)
        XCTAssertEqual(service.reportCountForTesting, 0)
        XCTAssertEqual(service.droppedReportCountForTesting, 3)
        XCTAssertTrue(logs().contains("[HID-HELPER] report dropped reason=bounds mode=seize"))
        XCTAssertFalse(logs().joined(separator: "\n").contains("AB"))
        XCTAssertFalse(logs().joined(separator: "\n").contains("0102030405"))
    }

    func testUnauthorizedWithoutConnectionAndShutdownCleanup() {
        let (service, device, _, _) = makeService()
        XCTAssertEqual(service.handle(request: .startCapture(sessionID: 1)), .failed(sessionID: 0, failure: .unauthorized))
        service.clientConnected()
        service.clientConnected()
        XCTAssertEqual(service.handle(request: .startCapture(sessionID: 1)), .started(sessionID: 1))
        service.shutdown()
        XCTAssertEqual(device.stopCount, 1)
        XCTAssertNil(service.sessionForTesting)
        service.shutdown()
        XCTAssertEqual(device.stopCount, 1)
        XCTAssertEqual(service.handle(request: .startCapture(sessionID: 2)), .failed(sessionID: 0, failure: .unauthorized))
    }

    func testLogsNeverIncludeReportData() {
        let (service, device, logs, _) = makeService()
        service.clientConnected()
        _ = service.handle(request: .startCapture(sessionID: 21))
        device.emit(.deviceConnected)
        device.emit(.report(reportID: 1, data: Data([0xDE, 0xAD, 0xBE, 0xEF])))
        _ = service.handle(request: .stopCapture(sessionID: 21))
        let joined = logs().joined(separator: "\n")
        XCTAssertFalse(joined.contains("DEADBEEF"))
        XCTAssertFalse(joined.contains("deadbeef"))
        XCTAssertFalse(joined.contains("DE AD"))
        XCTAssertTrue(joined.contains("reports=1"))
    }

    func testUpdateRequiresAuthorizedIdleClientAndCleansUpOnDisconnect() {
        let device = FakeDevice()
        let updater = FakeUpdater()
        var logs: [String] = []
        let service = HIDHelperService(device: device, updater: updater, log: { logs.append($0) })
        XCTAssertEqual(service.handle(request: .updateBegin(sessionID: 9, totalBytes: 100, version: HIDHelperConstants.helperVersion, expectedSHA256: sampleHash)),
                       .failed(sessionID: 0, failure: .unauthorized))
        service.clientConnected()
        XCTAssertEqual(service.handle(request: .startCapture(sessionID: 1)), .started(sessionID: 1))
        XCTAssertEqual(service.handle(request: .updateBegin(sessionID: 9, totalBytes: 100, version: HIDHelperConstants.helperVersion, expectedSHA256: sampleHash)),
                       .failed(sessionID: 9, failure: .busy))
        _ = service.handle(request: .stopCapture(sessionID: 1))
        XCTAssertEqual(service.handle(request: .updateBegin(sessionID: 9, totalBytes: 100, version: HIDHelperConstants.helperVersion, expectedSHA256: sampleHash)),
                       .updateAccepted(sessionID: 9))
        XCTAssertEqual(service.updateSessionForTesting, 9)
        XCTAssertEqual(updater.beginCalls.last?.3, sampleHash)
        XCTAssertEqual(service.handle(request: .startCapture(sessionID: 2)), .failed(sessionID: 2, failure: .busy))
        XCTAssertEqual(service.handle(request: .updateChunk(sessionID: 9, offset: 0, data: Data([1, 2, 3]))),
                       .updateAccepted(sessionID: 9))
        XCTAssertEqual(service.handle(request: .updateChunk(sessionID: 10, offset: 3, data: Data([4]))),
                       .failed(sessionID: 10, failure: .sessionMismatch))
        service.clientDisconnected()
        XCTAssertEqual(updater.abortCalls, [9])
        XCTAssertNil(service.updateSessionForTesting)
        XCTAssertTrue(logs.contains("[HID-HELPER] update aborted reason=clientDisconnected"))
        XCTAssertFalse(logs.joined(separator: "\n").contains("010203"))
    }

    func testUpdateCommitRequestsRestartAndRejectionsClearSession() {
        let device = FakeDevice()
        let updater = FakeUpdater()
        let service = HIDHelperService(device: device, updater: updater)
        var restarted = 0
        let expectation = expectation(description: "restart")
        service.onUpdateCommitted = {
            restarted += 1
            expectation.fulfill()
        }
        service.clientConnected()
        XCTAssertEqual(service.handle(request: .updateBegin(sessionID: 4, totalBytes: 10, version: HIDHelperConstants.helperVersion, expectedSHA256: sampleHash)),
                       .updateAccepted(sessionID: 4))
        XCTAssertEqual(service.handle(request: .updateCommit(sessionID: 4)), .updateCommitted(sessionID: 4))
        wait(for: [expectation], timeout: 1)
        XCTAssertEqual(restarted, 1)
        XCTAssertEqual(updater.commitCalls, [4])
        XCTAssertNil(service.updateSessionForTesting)

        updater.beginFailure = .updateVersionRejected
        XCTAssertEqual(service.handle(request: .updateBegin(sessionID: 5, totalBytes: 10, version: "12509", expectedSHA256: sampleHash)),
                       .failed(sessionID: 5, failure: .updateVersionRejected))
        XCTAssertNil(service.updateSessionForTesting)

        updater.beginFailure = nil
        updater.commitResult = .failure(.updateSignatureRejected)
        XCTAssertEqual(service.handle(request: .updateBegin(sessionID: 6, totalBytes: 10, version: HIDHelperConstants.helperVersion, expectedSHA256: sampleHash)),
                       .updateAccepted(sessionID: 6))
        XCTAssertEqual(service.handle(request: .updateCommit(sessionID: 6)),
                       .failed(sessionID: 6, failure: .updateSignatureRejected))
        XCTAssertNil(service.updateSessionForTesting)
        XCTAssertEqual(service.handle(request: .updateAbort(sessionID: 6)), .updateAborted(sessionID: 6))
    }
}

final class HIDHelperFileUpdaterTests: XCTestCase {
    private final class FakeVerifier: HIDHelperCandidateSignatureVerifying {
        var result: Bool
        var paths: [String] = []
        init(_ result: Bool = true) { self.result = result }
        func verifyCandidate(atPath path: String) -> Bool {
            paths.append(path)
            return result
        }
    }

    private func makePaths() throws -> (HIDHelperUpdatePaths, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("keyline-update-test-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let paths = HIDHelperUpdatePaths(
            installedHelper: root.appendingPathComponent("KeylineHIDHelper").path,
            versionMarker: root.appendingPathComponent("version").path,
            stagingHelper: root.appendingPathComponent(".update").path,
            backupHelper: root.appendingPathComponent(".backup").path,
            versionTemp: root.appendingPathComponent(".version.tmp").path,
            daemonPlist: root.appendingPathComponent("local.keyline.mac.hid-helper.plist").path,
            backupVersion: root.appendingPathComponent(".backup.version").path,
            pendingMarker: root.appendingPathComponent(".pending").path
        )
        try Data(HIDHelperConstants.expectedDaemonPlistXML.utf8).write(to: URL(fileURLWithPath: paths.daemonPlist))
        return (paths, root)
    }

    private func writeOldInstall(_ paths: HIDHelperUpdatePaths) throws {
        try makeFixtureHelperBinary(version: "12509").write(to: URL(fileURLWithPath: paths.installedHelper))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: paths.installedHelper)
        try Data("12509\n".utf8).write(to: URL(fileURLWithPath: paths.versionMarker))
    }

    private func feed(_ updater: HIDHelperFileUpdater, session: UInt64, version: String, payload: Data) -> (Int32, Data) {
        var offset = 0
        while offset < payload.count {
            let end = min(offset + HIDHelperConstants.maxUpdateChunkBytes, payload.count)
            let chunk = payload.subdata(in: offset..<end)
            if let failure = updater.append(sessionID: session, offset: UInt32(offset), data: chunk) {
                XCTAssertNil(failure)
                break
            }
            offset = end
        }
        return (Int32(payload.count), payload)
    }

    func testWatchdogLauncherDetachesIntoOwnSessionAndProcessGroup() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("keyline-watchdog-spawn-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("output.txt")
        let script = root.appendingPathComponent("watchdog.sh")
        let source = """
        #!/bin/zsh
        print -r -- "$1 $$ $(/bin/ps -o pgid= -p $$ | /usr/bin/tr -d ' ')" > "\(output.path)"
        exec /bin/sleep 5
        """
        try Data(source.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        XCTAssertTrue(HIDHelperWatchdogProcess.spawn(executablePath: script.path))
        let deadline = Date().addingTimeInterval(3)
        while !FileManager.default.fileExists(atPath: output.path), Date() < deadline {
            usleep(20_000)
        }
        let parts = try String(contentsOf: output, encoding: .utf8)
            .split(whereSeparator: { $0.isWhitespace }).map(String.init)
        XCTAssertEqual(parts.first, HIDHelperWatchdogProcess.argument)
        let childPID = try XCTUnwrap(parts.count > 1 ? pid_t(parts[1]) : nil)
        let childGroup = try XCTUnwrap(parts.count > 2 ? pid_t(parts[2]) : nil)
        defer {
            kill(childPID, SIGKILL)
            var status: Int32 = 0
            _ = waitpid(childPID, &status, 0)
        }
        XCTAssertEqual(childGroup, childPID, "watchdog must become its own process group leader")
        XCTAssertNotEqual(childGroup, getpgrp(), "watchdog must not share the helper launchd job process group")
    }

    func testSuccessfulUpdateStagesPendingAndConfirmsHealth() throws {
        let (paths, root) = try makePaths()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeOldInstall(paths)
        let verifier = FakeVerifier(true)
        var watchdogSpawned = 0
        var watchdogTimeout: TimeInterval = 0
        var backupExistedAtSpawn = false
        var pendingExistedAtSpawn = false
        var installedWasStillOldAtSpawn = false
        let updater = HIDHelperFileUpdater(paths: paths, currentVersion: "12509", verifier: verifier,
                                           watchdogTimeout: 15, spawnWatchdog: { _, timeout in
            watchdogSpawned += 1
            watchdogTimeout = timeout
            backupExistedAtSpawn = FileManager.default.fileExists(atPath: paths.backupHelper)
            pendingExistedAtSpawn = HIDHelperPendingUpdateStore.hasPending(paths)
            installedWasStillOldAtSpawn =
                (try? Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)))
                    == makeFixtureHelperBinary(version: "12509")
            return true
        })
        let payload = makeFixtureHelperBinary(version: HIDHelperConstants.helperVersion)
        let hash = HIDHelperBinaryIdentity.sha256Hex(payload)
        XCTAssertNil(updater.begin(sessionID: 7, totalBytes: UInt32(payload.count),
                                   version: HIDHelperConstants.helperVersion, expectedSHA256: hash))
        _ = feed(updater, session: 7, version: HIDHelperConstants.helperVersion, payload: payload)
        XCTAssertTrue(updateSucceeded(updater.commit(sessionID: 7)))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)), payload)
        // Pending commit leaves old marker until the new helper confirms health.
        XCTAssertEqual(try String(contentsOfFile: paths.versionMarker, encoding: .utf8), "12509\n")
        XCTAssertTrue(HIDHelperPendingUpdateStore.hasPending(paths))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.backupHelper)),
                       makeFixtureHelperBinary(version: "12509"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.stagingHelper))
        XCTAssertEqual(watchdogSpawned, 1)
        XCTAssertEqual(watchdogTimeout, 15)
        XCTAssertTrue(backupExistedAtSpawn, "old helper backup must be durable before watchdog spawn")
        XCTAssertTrue(pendingExistedAtSpawn, "pending journal must be durable before watchdog spawn")
        XCTAssertTrue(installedWasStillOldAtSpawn, "watchdog spawns before installed helper replacement")

        // New helper startup confirms its own version/hash/signature/plist.
        let newUpdater = HIDHelperFileUpdater(paths: paths, currentVersion: HIDHelperConstants.helperVersion, verifier: verifier)
        XCTAssertEqual(newUpdater.confirmPendingUpdateIfHealthy(), .confirmed)
        XCTAssertEqual(try String(contentsOfFile: paths.versionMarker, encoding: .utf8), HIDHelperConstants.helperVersion + "\n")
        XCTAssertFalse(HIDHelperPendingUpdateStore.hasPending(paths))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.backupHelper))
        XCTAssertEqual(newUpdater.confirmPendingUpdateIfHealthy(), .noPendingUpdate)
    }

    func testRejectedHashVersionArchitectureSignatureAndPlistKeepOldHelper() throws {
        let (paths, root) = try makePaths()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeOldInstall(paths)
        let payload = makeFixtureHelperBinary(version: HIDHelperConstants.helperVersion)
        let hash = HIDHelperBinaryIdentity.sha256Hex(payload)

        func attempt(version: String, expectedHash: String, data: Data,
                     verifier: FakeVerifier = FakeVerifier(true)) -> HIDHelperWireFailure? {
            let updater = HIDHelperFileUpdater(paths: paths, currentVersion: "12509", verifier: verifier)
            guard updater.begin(sessionID: 1, totalBytes: UInt32(data.count),
                                version: version, expectedSHA256: expectedHash) == nil else {
                return .updateVersionRejected
            }
            _ = feed(updater, session: 1, version: version, payload: data)
            return updateFailure(updater.commit(sessionID: 1))
        }

        XCTAssertEqual(attempt(version: "12509", expectedHash: hash, data: payload), .updateVersionRejected)
        XCTAssertEqual(attempt(version: "12508", expectedHash: hash, data: payload), .updateVersionRejected)
        XCTAssertEqual(attempt(version: HIDHelperConstants.helperVersion, expectedHash: HIDHelperBinaryIdentity.sha256Hex(Data("x".utf8)),
                               data: payload), .updateHashRejected)
        let olderPayload = makeFixtureHelperBinary(version: "12509")
        XCTAssertEqual(attempt(version: HIDHelperConstants.helperVersion, expectedHash: HIDHelperBinaryIdentity.sha256Hex(olderPayload),
                               data: olderPayload), .updateVersionRejected)
        var notExecutable = payload
        notExecutable.replaceSubrange(0..<4, with: [0, 0, 0, 0])
        XCTAssertEqual(attempt(version: HIDHelperConstants.helperVersion, expectedHash: HIDHelperBinaryIdentity.sha256Hex(notExecutable),
                               data: notExecutable), .updateArchitectureRejected)
        XCTAssertEqual(attempt(version: HIDHelperConstants.helperVersion, expectedHash: hash, data: payload,
                               verifier: FakeVerifier(false)), .updateSignatureRejected)
        // Installed plist mismatch blocks update before staging is accepted.
        try Data("<plist><dict><key>Label</key><string>x</string></dict></plist>".utf8)
            .write(to: URL(fileURLWithPath: paths.daemonPlist))
        let updater = HIDHelperFileUpdater(paths: paths, currentVersion: "12509", verifier: FakeVerifier(true))
        XCTAssertEqual(updater.begin(sessionID: 2, totalBytes: UInt32(payload.count),
                                     version: HIDHelperConstants.helperVersion, expectedSHA256: hash), .updateWriteFailed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)),
                       makeFixtureHelperBinary(version: "12509"))
        XCTAssertEqual(try String(contentsOfFile: paths.versionMarker, encoding: .utf8), "12509\n")
        XCTAssertFalse(HIDHelperPendingUpdateStore.hasPending(paths))
    }

    func testUnconfirmedUpdateRollsBackToBackupAndVersion() throws {
        let (paths, root) = try makePaths()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeOldInstall(paths)
        let updater = HIDHelperFileUpdater(paths: paths, currentVersion: "12509", verifier: FakeVerifier(true))
        let payload = makeFixtureHelperBinary(version: HIDHelperConstants.helperVersion)
        let hash = HIDHelperBinaryIdentity.sha256Hex(payload)
        XCTAssertNil(updater.begin(sessionID: 3, totalBytes: UInt32(payload.count),
                                   version: HIDHelperConstants.helperVersion, expectedSHA256: hash))
        _ = feed(updater, session: 3, version: HIDHelperConstants.helperVersion, payload: payload)
        XCTAssertTrue(updateSucceeded(updater.commit(sessionID: 3)))
        XCTAssertTrue(updater.hasPendingUpdate())
        // Simulate new helper failing to start/confirm: watchdog rolls back.
        XCTAssertTrue(updater.rollbackUnconfirmedUpdate())
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)),
                       makeFixtureHelperBinary(version: "12509"))
        XCTAssertEqual(try String(contentsOfFile: paths.versionMarker, encoding: .utf8), "12509\n")
        XCTAssertFalse(HIDHelperPendingUpdateStore.hasPending(paths))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.backupHelper))
        XCTAssertFalse(updater.rollbackUnconfirmedUpdate())
    }

    func testWatchdogRollsBackOnlyAfterTimeoutAndExitsWhenConfirmed() throws {
        let (paths, root) = try makePaths()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeOldInstall(paths)
        let payload = makeFixtureHelperBinary(version: HIDHelperConstants.helperVersion)
        let hash = HIDHelperBinaryIdentity.sha256Hex(payload)
        XCTAssertTrue(HIDHelperPendingUpdateStore.writeJournal(paths, version: HIDHelperConstants.helperVersion, sha256: hash))
        try payload.write(to: URL(fileURLWithPath: paths.installedHelper))
        try makeFixtureHelperBinary(version: "12509").write(to: URL(fileURLWithPath: paths.backupHelper))
        try Data("12509\n".utf8).write(to: URL(fileURLWithPath: paths.backupVersion))
        var nowValue: TimeInterval = 0
        var logs: [String] = []
        HIDHelperRollbackWatchdog.run(paths: paths, timeout: 15, pollInterval: 1,
                                      now: { nowValue }, sleep: { nowValue += $0 },
                                      log: { logs.append($0) })
        XCTAssertEqual(try String(contentsOfFile: paths.versionMarker, encoding: .utf8), "12509\n")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)),
                       makeFixtureHelperBinary(version: "12509"))
        XCTAssertFalse(HIDHelperPendingUpdateStore.hasPending(paths))
        XCTAssertTrue(logs.contains("[HID-HELPER] update rolled back reason=healthTimeout"))

        // Confirmation removes the marker before the deadline; watchdog exits cleanly.
        try payload.write(to: URL(fileURLWithPath: paths.installedHelper))
        XCTAssertTrue(HIDHelperPendingUpdateStore.writeJournal(paths, version: HIDHelperConstants.helperVersion, sha256: hash))
        let updater = HIDHelperFileUpdater(paths: paths, currentVersion: HIDHelperConstants.helperVersion, verifier: FakeVerifier(true))
        XCTAssertEqual(updater.confirmPendingUpdateIfHealthy(), .confirmed)
        logs.removeAll()
        nowValue = 0
        HIDHelperRollbackWatchdog.run(paths: paths, timeout: 15, pollInterval: 1,
                                      now: { nowValue }, sleep: { nowValue += $0 },
                                      log: { logs.append($0) })
        XCTAssertEqual(nowValue, 0)
        XCTAssertTrue(logs.contains("[HID-HELPER] update watchdog confirmed"))
    }

    func testHealthConfirmationRejectsMismatchedInstalledBinary() throws {
        let (paths, root) = try makePaths()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeOldInstall(paths)
        let oldPayload = makeFixtureHelperBinary(version: "12509")
        let payload = makeFixtureHelperBinary(version: HIDHelperConstants.helperVersion)
        let hash = HIDHelperBinaryIdentity.sha256Hex(payload)
        // Candidate hash mismatch with a verified old backup: rejected, old
        // helper restored, pending journal cleaned, no stuck loop.
        try oldPayload.write(to: URL(fileURLWithPath: paths.backupHelper))
        try Data("12509\n".utf8).write(to: URL(fileURLWithPath: paths.backupVersion))
        XCTAssertTrue(HIDHelperPendingUpdateStore.writeJournal(paths, version: HIDHelperConstants.helperVersion, sha256: hash))
        try payload.write(to: URL(fileURLWithPath: paths.installedHelper))
        try Data("tampered".utf8).write(to: URL(fileURLWithPath: paths.installedHelper))
        let wrongHashUpdater = HIDHelperFileUpdater(paths: paths, currentVersion: HIDHelperConstants.helperVersion, verifier: FakeVerifier(true))
        XCTAssertEqual(wrongHashUpdater.confirmPendingUpdateIfHealthy(), .rejected)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)), oldPayload)
        XCTAssertEqual(try String(contentsOfFile: paths.versionMarker, encoding: .utf8), "12509\n")
        XCTAssertFalse(HIDHelperPendingUpdateStore.hasPending(paths))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.backupHelper))

        // Candidate mismatch without a backup: rejected without deleting the
        // unique installed executable; rollback/recovery can still clean pending.
        try oldPayload.write(to: URL(fileURLWithPath: paths.installedHelper))
        XCTAssertTrue(HIDHelperPendingUpdateStore.writeJournal(paths, version: HIDHelperConstants.helperVersion, sha256: hash))
        try payload.write(to: URL(fileURLWithPath: paths.installedHelper))
        let noBackupUpdater = HIDHelperFileUpdater(paths: paths, currentVersion: HIDHelperConstants.helperVersion, verifier: FakeVerifier(false))
        XCTAssertEqual(noBackupUpdater.confirmPendingUpdateIfHealthy(), .rejected)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)), payload)
        XCTAssertTrue(HIDHelperPendingUpdateStore.hasPending(paths))
        XCTAssertTrue(HIDHelperPendingUpdateStore.rollback(paths))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)), payload)
        XCTAssertFalse(HIDHelperPendingUpdateStore.hasPending(paths))
    }

    func testPendingBeforeReplaceCrashRecoversOldInstalledHelper() throws {
        let (paths, root) = try makePaths()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeOldInstall(paths)
        let oldPayload = makeFixtureHelperBinary(version: "12509")
        let payload = makeFixtureHelperBinary(version: HIDHelperConstants.helperVersion)
        try oldPayload.write(to: URL(fileURLWithPath: paths.backupHelper))
        try Data("12509\n".utf8).write(to: URL(fileURLWithPath: paths.backupVersion))
        XCTAssertTrue(HIDHelperPendingUpdateStore.writeJournal(
            paths, version: HIDHelperConstants.helperVersion, sha256: HIDHelperBinaryIdentity.sha256Hex(payload)
        ))
        // Crash window: pending journal written, installed helper still old,
        // no watchdog was spawned.
        let oldUpdater = HIDHelperFileUpdater(paths: paths, currentVersion: "12509", verifier: FakeVerifier(true))
        XCTAssertEqual(oldUpdater.confirmPendingUpdateIfHealthy(), .recovered)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)), oldPayload)
        XCTAssertEqual(try String(contentsOfFile: paths.versionMarker, encoding: .utf8), "12509\n")
        XCTAssertFalse(HIDHelperPendingUpdateStore.hasPending(paths))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.backupHelper))

        // Same crash window with the backup missing must not delete the sole
        // installed old helper either.
        XCTAssertTrue(HIDHelperPendingUpdateStore.writeJournal(
            paths, version: HIDHelperConstants.helperVersion, sha256: HIDHelperBinaryIdentity.sha256Hex(payload)
        ))
        XCTAssertEqual(oldUpdater.confirmPendingUpdateIfHealthy(), .recovered)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)), oldPayload)
        XCTAssertFalse(HIDHelperPendingUpdateStore.hasPending(paths))

        // Old process running while disk holds the pending target (inconsistent
        // synthetic window): verified backup restored, or unique installed kept.
        try payload.write(to: URL(fileURLWithPath: paths.installedHelper))
        try oldPayload.write(to: URL(fileURLWithPath: paths.backupHelper))
        try Data("12509\n".utf8).write(to: URL(fileURLWithPath: paths.backupVersion))
        XCTAssertTrue(HIDHelperPendingUpdateStore.writeJournal(
            paths, version: HIDHelperConstants.helperVersion, sha256: HIDHelperBinaryIdentity.sha256Hex(payload)
        ))
        XCTAssertEqual(oldUpdater.confirmPendingUpdateIfHealthy(), .recovered)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)), oldPayload)
        XCTAssertFalse(HIDHelperPendingUpdateStore.hasPending(paths))

        try payload.write(to: URL(fileURLWithPath: paths.installedHelper))
        XCTAssertTrue(HIDHelperPendingUpdateStore.writeJournal(
            paths, version: HIDHelperConstants.helperVersion, sha256: HIDHelperBinaryIdentity.sha256Hex(payload)
        ))
        XCTAssertEqual(oldUpdater.confirmPendingUpdateIfHealthy(), .recovered)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)), payload)
        XCTAssertFalse(HIDHelperPendingUpdateStore.hasPending(paths))
    }

    func testNoPendingStartupCleansStaleBackupArtifactsWithoutTouchingInstalled() throws {
        let (paths, root) = try makePaths()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeOldInstall(paths)
        let oldPayload = makeFixtureHelperBinary(version: "12509")
        // Crash after backup copy but before the pending journal was written:
        // no pending exists, stale backup/staging/temp files must be harmless
        // and cleaned on startup while the installed helper keeps serving.
        try oldPayload.write(to: URL(fileURLWithPath: paths.backupHelper))
        try Data("12509\n".utf8).write(to: URL(fileURLWithPath: paths.backupVersion))
        try makeFixtureHelperBinary(version: HIDHelperConstants.helperVersion).write(to: URL(fileURLWithPath: paths.stagingHelper))
        try Data("tmp".utf8).write(to: URL(fileURLWithPath: paths.versionTemp))
        let updater = HIDHelperFileUpdater(paths: paths, currentVersion: "12509", verifier: FakeVerifier(true))
        XCTAssertEqual(updater.confirmPendingUpdateIfHealthy(), .noPendingUpdate)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)), oldPayload)
        XCTAssertEqual(try String(contentsOfFile: paths.versionMarker, encoding: .utf8), "12509\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.backupHelper))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.backupVersion))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.stagingHelper))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.versionTemp))
    }

    func testCorruptPendingJournalRecoversWithoutDeletingInstalledHelper() throws {
        let (paths, root) = try makePaths()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeOldInstall(paths)
        let oldPayload = makeFixtureHelperBinary(version: "12509")
        try Data("not-a-valid-journal".utf8).write(to: URL(fileURLWithPath: paths.pendingMarker))
        let updater = HIDHelperFileUpdater(paths: paths, currentVersion: "12509", verifier: FakeVerifier(true))
        XCTAssertEqual(updater.confirmPendingUpdateIfHealthy(), .recovered)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)), oldPayload)
        XCTAssertEqual(try String(contentsOfFile: paths.versionMarker, encoding: .utf8), "12509\n")
        XCTAssertFalse(HIDHelperPendingUpdateStore.hasPending(paths))
    }

    func testRollbackWithMissingBackupPreservesSoleInstalledHelper() throws {
        let (paths, root) = try makePaths()
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = makeFixtureHelperBinary(version: HIDHelperConstants.helperVersion)
        // Installed target exists, backup was lost: rollback must not unlink the
        // only executable and should derive a consistent version marker.
        try payload.write(to: URL(fileURLWithPath: paths.installedHelper))
        XCTAssertTrue(HIDHelperPendingUpdateStore.writeJournal(
            paths, version: HIDHelperConstants.helperVersion, sha256: HIDHelperBinaryIdentity.sha256Hex(payload)
        ))
        XCTAssertTrue(HIDHelperPendingUpdateStore.rollback(paths))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)), payload)
        XCTAssertEqual(try String(contentsOfFile: paths.versionMarker, encoding: .utf8), HIDHelperConstants.helperVersion + "\n")
        XCTAssertFalse(HIDHelperPendingUpdateStore.hasPending(paths))

        // Installed old helper with backup missing + old backup version marker:
        // preserve installed helper and restore old marker.
        try writeOldInstall(paths)
        try Data("12509\n".utf8).write(to: URL(fileURLWithPath: paths.backupVersion))
        XCTAssertTrue(HIDHelperPendingUpdateStore.writeJournal(
            paths, version: HIDHelperConstants.helperVersion, sha256: HIDHelperBinaryIdentity.sha256Hex(payload)
        ))
        XCTAssertTrue(HIDHelperPendingUpdateStore.rollback(paths))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)),
                       makeFixtureHelperBinary(version: "12509"))
        XCTAssertEqual(try String(contentsOfFile: paths.versionMarker, encoding: .utf8), "12509\n")
        XCTAssertFalse(HIDHelperPendingUpdateStore.hasPending(paths))
    }

    func testConcurrentConfirmAndRollbackStayConsistent() throws {
        for _ in 0..<30 {
            let (paths, root) = try makePaths()
            defer { try? FileManager.default.removeItem(at: root) }
            try writeOldInstall(paths)
            let oldPayload = makeFixtureHelperBinary(version: "12509")
            let payload = makeFixtureHelperBinary(version: HIDHelperConstants.helperVersion)
            try oldPayload.write(to: URL(fileURLWithPath: paths.backupHelper))
            try Data("12509\n".utf8).write(to: URL(fileURLWithPath: paths.backupVersion))
            XCTAssertTrue(HIDHelperPendingUpdateStore.writeJournal(
                paths, version: HIDHelperConstants.helperVersion, sha256: HIDHelperBinaryIdentity.sha256Hex(payload)
            ))
            try payload.write(to: URL(fileURLWithPath: paths.installedHelper))
            let updater = HIDHelperFileUpdater(paths: paths, currentVersion: HIDHelperConstants.helperVersion,
                                               verifier: FakeVerifier(true))
            let group = DispatchGroup()
            let queue = DispatchQueue(label: "keyline.update.race", attributes: .concurrent)
            queue.async(group: group) { _ = updater.confirmPendingUpdateIfHealthy() }
            queue.async(group: group) { _ = HIDHelperPendingUpdateStore.rollback(paths) }
            group.wait()
            let installed = try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper))
            let marker = try String(contentsOfFile: paths.versionMarker, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertTrue(marker == "12509" || marker == HIDHelperConstants.helperVersion)
            XCTAssertEqual(installed, marker == HIDHelperConstants.helperVersion ? payload : oldPayload)
            XCTAssertFalse(HIDHelperPendingUpdateStore.hasPending(paths))
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.backupHelper))
        }
    }

    func testInvalidChunkSequenceAbortAndIncompleteCommit() throws {
        let (paths, root) = try makePaths()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeOldInstall(paths)
        let payload = makeFixtureHelperBinary(version: HIDHelperConstants.helperVersion)
        let hash = HIDHelperBinaryIdentity.sha256Hex(payload)
        let updater = HIDHelperFileUpdater(paths: paths, currentVersion: "12509", verifier: FakeVerifier(true))
        XCTAssertNil(updater.begin(sessionID: 3, totalBytes: 4, version: HIDHelperConstants.helperVersion, expectedSHA256: hash))
        XCTAssertEqual(updater.append(sessionID: 3, offset: 1, data: Data([1])), .invalidRequest)
        XCTAssertNil(updater.begin(sessionID: 4, totalBytes: 4, version: HIDHelperConstants.helperVersion, expectedSHA256: hash))
        XCTAssertEqual(updater.append(sessionID: 4, offset: 0, data: Data([1, 2, 3, 4, 5])), .updateTooLarge)
        XCTAssertNil(updater.begin(sessionID: 5, totalBytes: 4, version: HIDHelperConstants.helperVersion, expectedSHA256: hash))
        updater.abort(sessionID: 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.stagingHelper))
        XCTAssertNil(updater.begin(sessionID: 6, totalBytes: UInt32(payload.count), version: HIDHelperConstants.helperVersion, expectedSHA256: hash))
        XCTAssertNil(updater.append(sessionID: 6, offset: 0, data: Data(payload.prefix(2))))
        XCTAssertEqual(updateFailure(updater.commit(sessionID: 6)), .updateWriteFailed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)),
                       makeFixtureHelperBinary(version: "12509"))
    }

    func testRollbackRestoresOldHelperWhenVersionTempFails() throws {
        let (paths, root) = try makePaths()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeOldInstall(paths)
        let payload = makeFixtureHelperBinary(version: HIDHelperConstants.helperVersion)
        let hash = HIDHelperBinaryIdentity.sha256Hex(payload)
        // Watchdog spawn failure exercises rollback after the installed file swap.
        let updater = HIDHelperFileUpdater(paths: paths, currentVersion: "12509", verifier: FakeVerifier(true),
                                           spawnWatchdog: { _, _ in false })
        XCTAssertNil(updater.begin(sessionID: 8, totalBytes: UInt32(payload.count),
                                   version: HIDHelperConstants.helperVersion, expectedSHA256: hash))
        _ = feed(updater, session: 8, version: HIDHelperConstants.helperVersion, payload: payload)
        XCTAssertEqual(updateFailure(updater.commit(sessionID: 8)), .updateWriteFailed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.installedHelper)),
                       makeFixtureHelperBinary(version: "12509"))
        XCTAssertEqual(try String(contentsOfFile: paths.versionMarker, encoding: .utf8), "12509\n")
        XCTAssertFalse(HIDHelperPendingUpdateStore.hasPending(paths))
    }
}
