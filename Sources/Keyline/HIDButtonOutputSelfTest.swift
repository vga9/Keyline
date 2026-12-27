#if DEBUG
import Foundation
import KeylineHIDProtocol

/// Exercises the actual report/usage-to-edge adapters and bridge lifecycle
/// without opening a HID manager, creating XPC, or prompting for permissions.
enum HIDButtonOutputSelfTest {
    private final class TestHelperClient: HIDHelperClient {
        var onEvent: ((HIDHelperClientEvent) -> Void)?
        var handshakeCalls = 0
        var startCalls: [UInt64] = []
        var stopCalls: [UInt64] = []
        var invalidateCalls = 0

        func handshake(completion: @escaping (Result<HIDHelperHandshake, HIDHelperClientFailure>) -> Void) {
            handshakeCalls += 1
            completion(.success(HIDHelperHandshake(
                helperProtocolVersion: HIDHelperConstants.protocolVersion,
                helperVersion: HIDHelperConstants.helperVersion
            )))
        }
        func start(sessionID: UInt64, completion: @escaping (Result<Void, HIDHelperClientFailure>) -> Void) {
            startCalls.append(sessionID)
            completion(.success(()))
        }
        func stop(sessionID: UInt64, completion: @escaping () -> Void) {
            stopCalls.append(sessionID)
            completion()
        }
        func performSelfUpdate(_ candidate: HIDHelperUpdateCandidate,
                               completion: @escaping (Result<Void, HIDHelperClientFailure>) -> Void) {
            completion(.success(()))
        }
        func invalidate() { invalidateCalls += 1 }
        func emit(_ event: HIDHelperEvent) { onEvent?(.event(event)) }
    }

    static func run() -> Bool {
        var emitted: [RemoteButtonEdge] = []
        var checks = 0, failures = 0
        func expect(_ remote: SupportedRemoteID, _ edges: [(String, Bool)], _ label: String) {
            checks += 1
            if emitted != edges.map({ RemoteButtonEdge(remote: remote, button: $0.0, down: $0.1) }) {
                failures += 1
                FileHandle.standardError.write(Data("[HID-OUTPUT] FAIL \(label)\n".utf8))
            }
            emitted.removeAll()
        }
        let cast = ChromecastRemoteHIDBridge { emitted.append($0) }
        cast.handleReport(reportID: 1, data: Data([1, 3]))
        cast.handleReport(reportID: 1, data: Data([1, 3]))
        expect(.chromecast, [("03", true)], "duplicate report does not synthesize another down")
        cast.handleReport(reportID: 1, data: Data([1, 4]))
        expect(.chromecast, [("03", false), ("04", true)], "old up precedes replacement down")
        cast.handleReport(reportID: 1, data: Data([1]))
        cast.handleReport(reportID: 1, data: Data([1, 0]))
        cast.handleReport(reportID: 1, data: Data([1, 0]))
        expect(.chromecast, [("04", false)], "truncation does not lose the pending up; duplicate release suppressed")
        cast.handleReport(reportID: 1, data: Data([1, 0xFF]))
        cast.handleReport(reportID: 1, data: Data([1, 0]))
        expect(.chromecast, [("FF", true), ("FF", false)], "unrecognized usage still reaches the observation seam")

        cast.handleReport(reportID: 2, data: Data([2, 4]))
        cast.handleReport(reportID: 1, data: Data([4]))
        cast.handleReport(reportID: 1, data: Data([0]))
        expect(.chromecast, [("04", true), ("04", false)], "filter other reports and keep bare report compatibility")

        // Pure legacy Consumer decoder fixtures (separate from keyboard-class).
        checks += 1
        if HIDRemoteReportDecoder.decode(reportID: 1, data: Data([1, 0x0C])) != .pressed(0x0C) ||
            HIDRemoteReportDecoder.decode(reportID: 1, data: Data([0x0D])) != .pressed(0x0D) ||
            HIDRemoteReportDecoder.decode(reportID: 1, data: Data([1, 0])) != .release ||
            HIDRemoteReportDecoder.decode(reportID: 1, data: Data()) != nil ||
            HIDRemoteReportDecoder.decode(reportID: 3, data: Data([1, 0x0C])) != nil {
            failures += 1
            FileHandle.standardError.write(Data("[HID-OUTPUT] FAIL pure Consumer report decoder fixtures\n".utf8))
        }

        // Independent Keyboard/Keypad page 0x07 and Consumer page 0x0C fixtures.
        checks += 1
        let keyboardMappings: [(UInt32, String)] = [
            (0x52, "03"), (0x51, "04"), (0x50, "05"), (0x4F, "06"),
            (0x28, "07"), (0x58, "07"), (0x29, "0B"), (0x4A, "0A"),
            (0x7F, "08"), (0x80, "0C"), (0x81, "0D")
        ]
        let consumerMappings: [(UInt32, String)] = [
            (0x30, "01"), (0x41, "07"), (0x42, "03"), (0x43, "04"), (0x44, "05"), (0x45, "06"),
            (0x80, "07"), (0xE2, "08"), (0xE9, "0C"), (0xEA, "0D"), (0x223, "0A"), (0x224, "0B"),
            (0x01, "01"), (0x0E, "0E"), (0x0F, "0F"), (0x11, "11")
        ]
        if !keyboardMappings.allSatisfy({ HIDRemoteUsageDecoder.buttonID(usagePage: 0x07, usage: $0.0) == $0.1 }) ||
            !consumerMappings.allSatisfy({ HIDRemoteUsageDecoder.buttonID(usagePage: 0x0C, usage: $0.0) == $0.1 }) ||
            HIDRemoteUsageDecoder.buttonID(usagePage: 0x0C, usage: 0xFFFF) != nil ||
            HIDRemoteUsageDecoder.buttonID(usagePage: 0x99, usage: 0x52) != nil ||
            HIDRemoteUsageDecoder.buttonID(usagePage: 0x01, usage: 0x30) != nil ||
            HIDRemoteUsageDecoder.buttonID(usagePage: 0x01, usage: 0x31) != nil ||
            HIDRemoteUsageDecoder.buttonID(usagePage: 0x01, usage: 0x81) != "01" ||
            !HIDRemoteUsageDecoder.isModifier(usagePage: 0x07, usage: 0xE1) ||
            HIDRemoteUsageDecoder.buttonID(usagePage: 0x07, usage: 0xE1) != nil ||
            HIDRemoteUsageDecoder.modifierFlags(usages: [0xE0, 0xE1, 0xE7, 0x52]) != 0x83 {
            failures += 1
            FileHandle.standardError.write(Data("[HID-OUTPUT] FAIL usage page/usage mapping fixtures\n".utf8))
        }

        // Multi-key concurrency and duplicate/release balancing on the adapter.
        cast.handleInput(usagePage: 0x07, usage: 0x52, value: 1)
        cast.handleInput(usagePage: 0x07, usage: 0x52, value: 1)
        cast.handleInput(usagePage: 0x0C, usage: 0x80, value: 1) // standard Selection -> 07
        expect(.chromecast, [("03", true), ("07", true)], "concurrent keyboard and consumer keys stay held independently")
        cast.handleInput(usagePage: 0x07, usage: 0xE1, value: 1) // Shift modifier: no bogus button
        cast.handleInput(usagePage: 0x99, usage: 0x1234, value: 1) // unsupported page: ignored
        cast.handleInput(usagePage: 0x01, usage: 0x30, value: 1) // Generic Desktop X axis: NOT Power
        cast.handleInput(usagePage: 0x01, usage: 0x30, value: 0) // axis zero: no release edge
        expect(.chromecast, [], "modifier, Generic Desktop X axis and unsupported usage do not synthesize bogus edges")
        cast.handleInput(usagePage: 0x01, usage: 0x81, value: 1) // System Power Down
        cast.handleInput(usagePage: 0x01, usage: 0x81, value: 0)
        expect(.chromecast, [("01", true), ("01", false)], "Generic Desktop System Power Down maps to Power button")
        cast.handleInput(usagePage: 0x07, usage: 0x52, value: 0)
        cast.handleInput(usagePage: 0x07, usage: 0x52, value: 0)
        expect(.chromecast, [("03", false)], "release balances only the matching concurrent key")
        cast.handleInput(usagePage: 0x0C, usage: 0x80, value: 0)
        expect(.chromecast, [("07", false)], "remaining held key releases independently")

        var collections = HIDCaptureCollections<Int>()
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if !value { failures += 1; Swift.print("[HID-OUTPUT] FAIL \(label)") }
        }
        check(collections.matched(1) == .captured && collections.isCaptured, "first collection starts capture")
        check(collections.matched(2) == .unchanged && collections.matched(2) == .unchanged, "sibling and duplicate matches do not start capture again")
        check(collections.removed(1) == .removed && collections.removed(99) == .unchanged && collections.isCaptured, "removal of first or unknown collection must not disconnect a surviving sibling")
        check(collections.removed(2) == .disconnected && !collections.isCaptured, "only final removal disconnects")
        _ = collections.matched(3)
        collections.reset()
        check(collections.removed(3) == .unchanged && collections.matched(4) == .captured, "manager replacement clears the old inventory")

        // Bridge-level lifecycle restored from the original suite, driven through
        // helper integration events: sibling topology reset, final removal,
        // duplicates, unknown removal, and reconnect lifecycle.
        let client = TestHelperClient()
        var connections: [Bool] = []
        let helper = HIDHelperIntegration(
            installationStatus: { .current(version: HIDHelperConstants.helperVersion) },
            expectedHelperVersion: HIDHelperConstants.helperVersion,
            makeClient: { _ in client },
            loadUpdateCandidate: { nil },
            runAdminAction: { _, completion in completion(.success) },
            scheduleReconnect: { _, work in work() }
        )
        let bridge = ChromecastRemoteHIDBridge(emitButton: { emitted.append($0) }, helper: helper, log: { _ in })
        bridge.onConnectionChanged = { connections.append($0) }
        bridge.startForTesting()
        check(client.startCalls.count == 1, "helper session starts for bridge lifecycle fixture")
        let session = client.startCalls.first ?? 0
        check(session > 0, "session id is allocated")

        // Capture -> held key -> sibling topology change releases held key while
        // the connection stays captured.
        client.emit(.state(sessionID: session, state: .captured))
        check(connections == [true] && bridge.isCapturing, "captured event starts aggregate connection")
        client.emit(.report(sessionID: session, reportID: 1, data: Data([1, 3])))
        client.emit(.inputReset(sessionID: session))
        expect(.chromecast, [("03", true), ("03", false)], "known collection removal balances held key with sibling present")
        check(connections == [true] && bridge.isCapturing, "sibling removal preserves aggregate connection")

        // Late zero report and duplicate topology reset do not emit another up.
        client.emit(.report(sessionID: session, reportID: 1, data: Data([1, 0])))
        client.emit(.inputReset(sessionID: session))
        expect(.chromecast, [], "late zero report and duplicate removal do not emit another up")

        // Unknown removal is not a topology event; held key survives until final removal.
        client.emit(.report(sessionID: session, reportID: 1, data: Data([1, 4])))
        client.emit(.state(sessionID: session, state: .disconnected))
        expect(.chromecast, [("04", true), ("04", false)], "last collection removal balances the surviving collection's held key")
        check(connections == [true, false] && !bridge.isCapturing, "only last removal disconnects")
        client.emit(.state(sessionID: session, state: .disconnected))
        expect(.chromecast, [], "duplicate final removal emits no edges")
        check(connections == [true, false], "duplicate final removal emits no connection callback")

        // Fresh lifecycle: new collections start capture on the same helper session.
        client.emit(.state(sessionID: session, state: .captured))
        check(connections == [true, false, true] && bridge.isCapturing, "fresh collections recapture after reconnect")
        client.emit(.inputReset(sessionID: session))
        expect(.chromecast, [], "known removal without a held key emits no synthetic up")
        client.emit(.report(sessionID: session, reportID: 1, data: Data([1, 3])))
        client.emit(.report(sessionID: session, reportID: 1, data: Data([1, 3])))
        client.emit(.report(sessionID: session, reportID: 1, data: Data([1, 0])))
        expect(.chromecast, [("03", true), ("03", false)], "surviving collection still supports down hold and up")
        client.emit(.state(sessionID: session, state: .disconnected))
        check(connections == [true, false, true, false], "fresh collections retain normal aggregate lifecycle")

        bridge.stop()

        FileHandle.standardOutput.write(Data("[HID-OUTPUT] \(checks - failures)/\(checks); report/usage fixtures and injected helper lifecycle only, no HID manager\n".utf8))
        return failures == 0
    }
}
#endif
