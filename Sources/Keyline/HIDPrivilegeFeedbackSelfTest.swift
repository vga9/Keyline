#if DEBUG
import Foundation
import KeylineHIDHelperInstall
import KeylineHIDProtocol

/// Injected helper seams only: no direct IOKit manager open, no real
/// NSXPCConnection, no authorization prompt, no installed root files, no TCC
/// modification and no physical remote input.
enum HIDPrivilegeFeedbackSelfTest {
    private final class FakeHelperClient: HIDHelperClient {
        var onEvent: ((HIDHelperClientEvent) -> Void)?
        var handshakeResults: [Result<HIDHelperHandshake, HIDHelperClientFailure>] = []
        var startResults: [Result<Void, HIDHelperClientFailure>] = [.success(())]
        var updateResult: Result<Void, HIDHelperClientFailure> = .success(())
        var handshakeCalls = 0
        var startCalls: [UInt64] = []
        var stopCalls: [UInt64] = []
        var updateCandidates: [HIDHelperUpdateCandidate] = []
        var invalidateCalls = 0
        var holdStart = false
        private var pendingStart: ((Result<Void, HIDHelperClientFailure>) -> Void)?

        func handshake(completion: @escaping (Result<HIDHelperHandshake, HIDHelperClientFailure>) -> Void) {
            handshakeCalls += 1
            let result: Result<HIDHelperHandshake, HIDHelperClientFailure>
            if handshakeResults.count > 1 {
                result = handshakeResults.removeFirst()
            } else {
                result = handshakeResults.first ?? .failure(.unavailable)
            }
            completion(result)
        }

        func start(sessionID: UInt64, completion: @escaping (Result<Void, HIDHelperClientFailure>) -> Void) {
            startCalls.append(sessionID)
            if holdStart {
                pendingStart = completion
                return
            }
            let result: Result<Void, HIDHelperClientFailure>
            if startResults.count > 1 {
                result = startResults.removeFirst()
            } else {
                result = startResults.first ?? .success(())
            }
            completion(result)
        }

        func finishPendingStart(_ result: Result<Void, HIDHelperClientFailure>) {
            let completion = pendingStart
            pendingStart = nil
            completion?(result)
        }

        func stop(sessionID: UInt64, completion: @escaping () -> Void) {
            stopCalls.append(sessionID)
            completion()
        }

        func performSelfUpdate(_ candidate: HIDHelperUpdateCandidate,
                               completion: @escaping (Result<Void, HIDHelperClientFailure>) -> Void) {
            updateCandidates.append(candidate)
            completion(updateResult)
        }

        func invalidate() {
            invalidateCalls += 1
        }

        func emit(_ event: HIDHelperEvent) {
            onEvent?(.event(event))
        }

        func emit(_ event: HIDHelperClientEvent) {
            onEvent?(event)
        }
    }

    private final class HelperFixture {
        let client = FakeHelperClient()
        var status: HIDHelperInstallationStatus
        var expectedVersion: String
        var updateCandidate: HIDHelperUpdateCandidate?
        var adminOutcome: HIDHelperAdminOutcome = .success
        var holdAdmin = false
        var onAdminAction: ((HIDHelperInstallAction) -> Void)?
        var adminActions: [HIDHelperInstallAction] = []
        var makeClientCalls = 0
        var statusQueries = 0
        var nowValue: TimeInterval = 1000
        private var scheduledReconnects: [(deadline: TimeInterval, work: () -> Void)] = []
        private var pendingAdminCompletion: ((HIDHelperAdminOutcome) -> Void)?

        init(status: HIDHelperInstallationStatus = .current(version: "12509"),
             expectedVersion: String = "12509",
             handshakeResult: Result<HIDHelperHandshake, HIDHelperClientFailure>? = nil) {
            self.status = status
            self.expectedVersion = expectedVersion
            let defaultHandshake: Result<HIDHelperHandshake, HIDHelperClientFailure> = handshakeResult
                ?? .success(HIDHelperHandshake(
                    helperProtocolVersion: HIDHelperConstants.protocolVersion,
                    helperVersion: expectedVersion
                ))
            client.handshakeResults = [defaultHandshake]
        }

        func finishPendingAdmin(_ outcome: HIDHelperAdminOutcome) {
            let completion = pendingAdminCompletion
            pendingAdminCompletion = nil
            completion?(outcome)
        }

        func scheduleReconnect(delay: TimeInterval, work: @escaping () -> Void) {
            scheduledReconnects.append((deadline: nowValue + delay, work))
        }

        /// Advances the controlled clock and fires reconnect work in deadline
        /// order, so tests exercise real retry/watchdog timing rather than an
        /// immediate-execution seam.
        func advance(by delta: TimeInterval) {
            let target = nowValue + delta
            var iterations = 0
            while iterations < 10_000 {
                var earliest: (index: Int, deadline: TimeInterval)?
                for (index, item) in scheduledReconnects.enumerated() where item.deadline <= target {
                    if earliest == nil || item.deadline < earliest!.deadline {
                        earliest = (index, item.deadline)
                    }
                }
                guard let earliest else { break }
                let item = scheduledReconnects.remove(at: earliest.index)
                if item.deadline > nowValue { nowValue = item.deadline }
                item.work()
                iterations += 1
            }
            if nowValue < target { nowValue = target }
        }

        var integration: HIDHelperIntegration {
            HIDHelperIntegration(
                installationStatus: { [self] in
                    statusQueries += 1
                    return status
                },
                expectedHelperVersion: expectedVersion,
                makeClient: { [self] _ in
                    makeClientCalls += 1
                    return client
                },
                loadUpdateCandidate: { [self] in updateCandidate },
                runAdminAction: { [self] action, completion in
                    adminActions.append(action)
                    onAdminAction?(action)
                    if holdAdmin {
                        pendingAdminCompletion = completion
                    } else {
                        completion(adminOutcome)
                    }
                },
                scheduleReconnect: { [self] delay, work in scheduleReconnect(delay: delay, work: work) },
                now: { [self] in nowValue }
            )
        }
    }

    private static func makeBridgeWithLogs(
        helper: HelperFixture,
        emitted: @escaping (RemoteButtonEdge) -> Void = { _ in }
    ) -> (ChromecastRemoteHIDBridge, () -> [String]) {
        var logs: [String] = []
        let bridge = ChromecastRemoteHIDBridge(
            emitButton: emitted,
            helper: helper.integration,
            log: { logs.append($0) }
        )
        return (bridge, { logs })
    }

    @MainActor static func run() -> Bool {
        var checks = 0, failures = 0
        func check(_ condition: @autoclosure () -> Bool, _ label: String) {
            checks += 1
            if !condition() {
                failures += 1
                FileHandle.standardError.write(Data("[HID-PRIVILEGE] FAIL \(label)\n".utf8))
            }
        }

        let protectedOld = HIDHelperUpdatePolicy.minimumProtectedSelfUpdateVersion
        let futureTarget = "12513"
        check(!HIDHelperUpdatePolicy.supportsProtectedSelfUpdate(helperVersion: "12511") &&
              !HIDHelperUpdatePolicy.supportsProtectedSelfUpdate(helperVersion: "12509") &&
              HIDHelperUpdatePolicy.supportsProtectedSelfUpdate(helperVersion: protectedOld) &&
              HIDHelperUpdatePolicy.supportsProtectedSelfUpdate(helperVersion: futureTarget) &&
              !HIDHelperUpdatePolicy.supportsProtectedSelfUpdate(helperVersion: "invalid"),
              "in-place self-update is allowed only from helpers with detached watchdog support")
        let seize: IOOptionBits = 0x1
        check(seize == 0x00000001, "SeizeDevice option value remains the documented helper boundary option")
        let notPrivileged = Int32(bitPattern: 0xE00002C1)
        let notPermitted = Int32(bitPattern: 0xE00002E2)
        let exclusiveAccess = Int32(bitPattern: 0xE00002C5)
        let unknown = Int32(bitPattern: 0xE00002D7)
        check(HIDOpenFailure.notPrivileged.result == notPrivileged &&
              HIDOpenFailure.notPermitted.result == notPermitted &&
              HIDOpenFailure.exclusiveAccess.result == exclusiveAccess &&
              HIDOpenFailure.other(unknown).hexCode == "0xE00002D7",
              "short failure states keep raw kernel code semantics")

        check(HIDOpenFailure(helperFailure: .managerNotPrivileged) == .notPrivileged &&
              HIDOpenFailure(helperFailure: .managerNotPermitted) == .helperApprovalRequired &&
              HIDOpenFailure(helperFailure: .managerExclusiveAccess) == .exclusiveAccess &&
              HIDOpenFailure(helperFailure: .busy) == .exclusiveAccess &&
              HIDOpenFailure(helperFailure: .managerOther(code: 0xE00002D7)) == .other(unknown) &&
              HIDOpenFailure(helperFailure: .unauthorized) == .helperUnavailable &&
              HIDOpenFailure(helperFailure: .updateSignatureRejected) == .helperUnavailable,
              "all helper wire failures map onto existing short failure states")
        check(HelperFooterIssue.resolve(capture: .openFailed(.helperNotInstalled), installation: .notInstalled) == .notInstalled &&
              HelperFooterIssue.resolve(capture: .openFailed(.helperNeedsReinstall), installation: .current(version: "12509")) == .needsRepair &&
              HelperFooterIssue.resolve(capture: .openFailed(.helperUnavailable), installation: .current(version: "12509")) == .needsRepair &&
              HelperFooterIssue.resolve(capture: .openFailed(.helperNeedsUpdate), installation: .current(version: "12509")) == .needsUpdate &&
              HelperFooterIssue.resolve(capture: .openFailed(.helperApprovalRequired), installation: .current(version: "12509")) == .approvalRequired &&
              HelperFooterIssue.resolve(capture: .waiting, installation: .current(version: "12509")) == nil,
              "helper footer issues map only matching raw helper states, without footer action buttons")
        check(HIDOpenFailure(helperFailure: .updateHashRejected) == .helperUnavailable &&
              HIDOpenFailure(helperFailure: .updateArchitectureRejected) == .helperUnavailable &&
              HIDOpenFailure(helperFailure: .unsupportedVersion) == .helperUnavailable,
              "hash/architecture/protocol update failures map to repairable unavailable state")

        // Pure report decoder fixtures: Consumer behavior and keyboard-class
        // report transport preserve the existing mapping with no 8-usage limit.
        check(HIDRemoteReportDecoder.decode(reportID: 1, data: Data([1, 3])) == .pressed(0x03) &&
              HIDRemoteReportDecoder.decode(reportID: 1, data: Data([1, 0])) == .release &&
              HIDRemoteReportDecoder.decode(reportID: 1, data: Data([4])) == .pressed(0x04) &&
              HIDRemoteReportDecoder.decode(reportID: 1, data: Data([0])) == .release &&
              HIDRemoteReportDecoder.decode(reportID: 1, data: Data([1])) == nil &&
              HIDRemoteReportDecoder.decode(reportID: 2, data: Data([1, 4])) == nil &&
              HIDRemoteReportDecoder.decode(reportID: 1, data: Data([1, 0xFF])) == .pressed(0xFF),
              "consumer prefixed/bare/truncated/report-id fixtures keep exact behavior")
        check(HIDRemoteReportDecoder.decode(reportID: 1, data: Data([1, 0x7F])) == .pressed(0x7F) &&
              HIDRemoteReportDecoder.decode(reportID: 1, data: Data([1, 0xAB])) == .pressed(0xAB),
              "legacy Consumer report fixture forwards opaque usage bytes without an allowlist")

        // Unified helper path: the first start always handshakes and starts the
        // root helper session; there is no ordinary-process IOKit open path.
        do {
            let fixture = HelperFixture()
            var emitted: [RemoteButtonEdge] = []
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture, emitted: { emitted.append($0) })
            var connections: [Bool] = []
            bridge.onConnectionChanged = { connections.append($0) }
            bridge.startForTesting()
            check(bridge.isRunning && !bridge.isCapturing && bridge.captureState == .waiting,
                  "helper handshake/start enters waiting running state")
            check(fixture.statusQueries >= 1 && fixture.makeClientCalls == 1 &&
                  fixture.client.handshakeCalls == 1 && fixture.client.startCalls.count == 1 &&
                  fixture.adminActions.isEmpty,
                  "unified path connects helper directly without admin or direct IOKit")
            check(logs().contains("[CAST-HID] requesting helper mode=root-helper match=VID:0x18D1,PID:0x9450") &&
                  logs().contains("[CAST-HID] helper handshake ok mode=root-helper") &&
                  logs().contains("[CAST-HID] helper waiting for Chromecast Remote"),
                  "helper lifecycle logs are concise and mode-labelled")
            bridge.startForTesting()
            check(fixture.client.handshakeCalls == 1 && fixture.client.startCalls.count == 1,
                  "duplicate start while running is ignored")
            let session = fixture.client.startCalls.first ?? 0
            fixture.client.emit(.state(sessionID: session, state: .captured))
            check(bridge.isCapturing && bridge.captureState == .captured && connections == [true],
                  "helper captured state becomes captured app state")
            check(logs().last == "[CAST-HID] connected VID=0x18d1 PID=0x9450 mode=root-helper",
                  "captured log identifies root-helper mode")
            fixture.client.emit(.state(sessionID: session, state: .captured))
            check(connections == [true], "duplicate captured event is idempotent")

            // All existing usages and media/special button edge semantics.
            let usages = ["01", "03", "04", "08", "0C", "0D", "0E", "0F", "7F", "FF"]
            var directEdges: [RemoteButtonEdge] = []
            let direct = ChromecastRemoteHIDBridge { directEdges.append($0) }
            for id in usages {
                let usage = UInt8(id, radix: 16)!
                for report in [Data([1, usage]), Data([usage]), Data([1, 0]), Data([0])] {
                    fixture.client.emit(.report(sessionID: session, reportID: 1, data: report))
                    direct.handleReport(reportID: 1, data: report)
                }
            }
            let expectedEdges = usages.flatMap {
                [RemoteButtonEdge(remote: .chromecast, button: $0, down: true),
                 RemoteButtonEdge(remote: .chromecast, button: $0, down: false)]
            }
            check(emitted == expectedEdges && directEdges == expectedEdges,
                  "helper reports reuse exact Consumer mapping for all usages including media/special keys")
            check(emitted.contains(RemoteButtonEdge(remote: .chromecast, button: "FF", down: true)),
                  "usage beyond the old 8-usage set is delivered without restriction")

            // Independent Keyboard/Keypad page 0x07 fixtures (usage values, not
            // Consumer report bytes), plus standard Consumer page usages, multi-key
            // concurrency, duplicate merge, release balance and unknown isolation.
            emitted.removeAll()
            let keyboardCases: [(UInt32, String)] = [
                (0x52, "03"), (0x51, "04"), (0x50, "05"), (0x4F, "06"),
                (0x28, "07"), (0x58, "07"), (0x29, "0B"), (0x4A, "0A"),
                (0x7F, "08"), (0x80, "0C"), (0x81, "0D")
            ]
            for (usage, expected) in keyboardCases {
                fixture.client.emit(.input(sessionID: session, usagePage: 0x07, usage: usage, value: 1))
                fixture.client.emit(.input(sessionID: session, usagePage: 0x07, usage: usage, value: 0))
                let expectedPair: [RemoteButtonEdge] = [
                    RemoteButtonEdge(remote: .chromecast, button: expected, down: true),
                    RemoteButtonEdge(remote: .chromecast, button: expected, down: false)
                ]
                check(emitted == expectedPair, "keyboard page 0x07 usage \(usage) maps to \(expected)")
                emitted.removeAll()
            }
            let standardConsumer: [(UInt32, String)] = [
                (0x30, "01"), (0x41, "07"), (0x42, "03"), (0x43, "04"),
                (0x44, "05"), (0x45, "06"), (0x80, "07"), (0xE2, "08"),
                (0xE9, "0C"), (0xEA, "0D"), (0x223, "0A"), (0x224, "0B")
            ]
            for (usage, expected) in standardConsumer {
                fixture.client.emit(.input(sessionID: session, usagePage: 0x0C, usage: usage, value: 1))
                fixture.client.emit(.input(sessionID: session, usagePage: 0x0C, usage: usage, value: 0))
                check(emitted == [
                    RemoteButtonEdge(remote: .chromecast, button: expected, down: true),
                    RemoteButtonEdge(remote: .chromecast, button: expected, down: false)
                ], "standard Consumer usage \(usage) maps to \(expected)")
                emitted.removeAll()
            }
            // Generic Desktop page 0x01: 0x30 is the X axis and must never map
            // to Power; nonzero and zero axis values produce no edge. Correct
            // Power semantics: Consumer 0x30 (above) and System Power Down
            // Generic Desktop 0x81 -> button 01.
            let unknownBefore = bridge.unknownInputCountForTesting
            fixture.client.emit(.input(sessionID: session, usagePage: 0x01, usage: 0x30, value: 1))
            fixture.client.emit(.input(sessionID: session, usagePage: 0x01, usage: 0x30, value: 0))
            fixture.client.emit(.input(sessionID: session, usagePage: 0x01, usage: 0x31, value: -3))
            check(emitted.isEmpty && bridge.unknownInputCountForTesting == unknownBefore + 1,
                  "Generic Desktop X/Y axis 0x01:0x30 produces no Power edge and is counted unsupported")
            fixture.client.emit(.input(sessionID: session, usagePage: 0x01, usage: 0x81, value: 1))
            fixture.client.emit(.input(sessionID: session, usagePage: 0x01, usage: 0x81, value: 0))
            check(emitted == [
                RemoteButtonEdge(remote: .chromecast, button: "01", down: true),
                RemoteButtonEdge(remote: .chromecast, button: "01", down: false)
            ], "Generic Desktop System Power Down 0x01:0x81 maps to Power button 01")
            emitted.removeAll()

            // Multi-key concurrency, duplicate press merge, modifier ignore, unknown page ignore.
            fixture.client.emit(.input(sessionID: session, usagePage: 0x07, usage: 0x52, value: 1))
            fixture.client.emit(.input(sessionID: session, usagePage: 0x07, usage: 0x52, value: 1))
            fixture.client.emit(.input(sessionID: session, usagePage: 0x0C, usage: 0xE9, value: 1))
            fixture.client.emit(.input(sessionID: session, usagePage: 0x07, usage: 0xE1, value: 1))
            fixture.client.emit(.input(sessionID: session, usagePage: 0x99, usage: 0x0042, value: 1))
            check(emitted == [
                RemoteButtonEdge(remote: .chromecast, button: "03", down: true),
                RemoteButtonEdge(remote: .chromecast, button: "0C", down: true)
            ], "concurrent keyboard/consumer keys hold independently; modifier and unknown usages are ignored")
            check(bridge.unknownInputCountForTesting == unknownBefore + 2 &&
                  bridge.modifierInputCountForTesting == 1,
                  "unsupported usage and modifier counters are tracked without logging bytes")
            fixture.client.emit(.input(sessionID: session, usagePage: 0x07, usage: 0x52, value: 0))
            fixture.client.emit(.input(sessionID: session, usagePage: 0x07, usage: 0x52, value: 0))
            fixture.client.emit(.input(sessionID: session, usagePage: 0x0C, usage: 0xE9, value: 0))
            check(emitted == [
                RemoteButtonEdge(remote: .chromecast, button: "03", down: true),
                RemoteButtonEdge(remote: .chromecast, button: "0C", down: true),
                RemoteButtonEdge(remote: .chromecast, button: "03", down: false),
                RemoteButtonEdge(remote: .chromecast, button: "0C", down: false)
            ], "independent releases balance concurrent keys exactly once")
            emitted.removeAll()

            emitted.removeAll()
            fixture.client.emit(.report(sessionID: session, reportID: 1, data: Data([1, 3])))
            fixture.client.emit(.state(sessionID: session, state: .disconnected))
            check(emitted == [
                RemoteButtonEdge(remote: .chromecast, button: "03", down: true),
                RemoteButtonEdge(remote: .chromecast, button: "03", down: false)
            ], "helper disconnect balances held usage")
            check(!bridge.isCapturing && bridge.captureState == .waiting && connections == [true, false],
                  "helper disconnect clears captured state")
            check(logs().last == "[CAST-HID] disconnected mode=root-helper",
                  "disconnect log identifies mode")
            fixture.client.emit(.state(sessionID: session, state: .captured))
            check(bridge.isCapturing && connections == [true, false, true],
                  "helper reconnect resumes captured state")
            check(!logs().joined(separator: "\n").contains("AB") &&
                  !logs().joined(separator: "\n").contains("7F"),
                  "helper logs omit report/usage bytes")
            bridge.stop()
            check(fixture.client.stopCalls == [session] && !bridge.isRunning &&
                  !bridge.isCapturing && bridge.captureState == .waiting &&
                  bridge.openFailureForTesting == nil,
                  "stop sends helper stop for active session and clears state")
        }

        // Connection loss balances held input and surfaces a recoverable state.
        do {
            let fixture = HelperFixture()
            var emitted: [RemoteButtonEdge] = []
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture, emitted: { emitted.append($0) })
            var connections: [Bool] = []
            bridge.onConnectionChanged = { connections.append($0) }
            bridge.startForTesting()
            let session = fixture.client.startCalls.first ?? 0
            fixture.client.emit(.state(sessionID: session, state: .captured))
            fixture.client.emit(.report(sessionID: session, reportID: 1, data: Data([1, 3])))
            fixture.client.emit(.connectionLost)
            check(emitted == [
                RemoteButtonEdge(remote: .chromecast, button: "03", down: true),
                RemoteButtonEdge(remote: .chromecast, button: "03", down: false)
            ], "helper connection loss balances held usage")
            check(!bridge.isRunning && bridge.captureState == .openFailed(.helperUnavailable) &&
                  bridge.openFailureForTesting == .helperUnavailable &&
                  connections == [true, false],
                  "helper connection loss surfaces repairable unavailable state")
            check(logs().last == "[CAST-HID] helper connection lost mode=root-helper",
                  "connection loss log is concise")
            bridge.stop()
        }

        // Missing/reinstallable helper states never prompt automatically; the
        // UI action triggers one admin hook, is single-instance and retries.
        do {
            let fixture = HelperFixture(status: .notInstalled)
            fixture.holdAdmin = true
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            var progress: [Bool] = []
            var feedback: [HIDHelperAdminFeedback] = []
            bridge.onAdminActionInProgressChanged = { progress.append($0) }
            bridge.onAdminFeedback = { feedback.append($0) }
            bridge.startForTesting()
            check(!bridge.isRunning && !bridge.isCapturing &&
                  bridge.captureState == .openFailed(.helperNotInstalled) &&
                  bridge.openFailureForTesting == .helperNotInstalled &&
                  fixture.adminActions.isEmpty,
                  "not-installed helper shows concise install state without auto prompt")
            check(logs().contains("[CAST-HID] helper unavailable reason=notInstalled mode=root-helper"),
                  "not-installed reason is logged")
            bridge.performAdminActionForTesting(.install)
            check(bridge.isRunning && bridge.isAdminActionInProgressForTesting &&
                  fixture.adminActions == [.install] && progress == [true],
                  "install action enters in-progress single-instance state and invokes admin hook")
            bridge.performAdminActionForTesting(.install)
            check(fixture.adminActions == [.install],
                  "duplicate install click while authorization is pending is ignored")
            fixture.status = .current(version: "12509")
            fixture.finishPendingAdmin(.success)
            fixture.advance(by: 0.3)
            check(fixture.makeClientCalls == 1 && fixture.client.handshakeCalls == 1 &&
                  fixture.client.startCalls.count == 1 && bridge.isRunning &&
                  progress == [true, false] && feedback.isEmpty,
                  "successful admin install reconnects helper automatically without failure feedback")
            check(logs().contains("[CAST-HID] helper admin action=install mode=root-helper") &&
                  logs().contains("[CAST-HID] helper admin completed action=install"),
                  "admin install lifecycle logs are concise")
            bridge.stop()

            let cancelled = HelperFixture(status: .notInstalled)
            cancelled.adminOutcome = .cancelled
            let (cancelledBridge, cancelledLogs) = makeBridgeWithLogs(helper: cancelled)
            var cancelledProgress: [Bool] = []
            var cancelledFeedback: [HIDHelperAdminFeedback] = []
            cancelledBridge.onAdminActionInProgressChanged = { cancelledProgress.append($0) }
            cancelledBridge.onAdminFeedback = { cancelledFeedback.append($0) }
            cancelledBridge.startForTesting()
            cancelledBridge.performAdminActionForTesting(.install)
            check(!cancelledBridge.isRunning && !cancelledBridge.isCapturing &&
                  cancelledBridge.captureState == .openFailed(.helperNotInstalled) &&
                  cancelled.client.handshakeCalls == 0 &&
                  cancelledProgress == [true, false] && cancelledFeedback.isEmpty &&
                  cancelledLogs().contains("[CAST-HID] helper admin cancelled action=install") &&
                  !cancelledLogs().joined(separator: "\n").contains("adminFailed"),
                  "cancelled authorization returns to uninstalled without failure or repair feedback")
            cancelled.adminOutcome = .success
            cancelled.onAdminAction = { [weak cancelled] _ in cancelled?.status = .current(version: "12509") }
            cancelledBridge.performAdminActionForTesting(.install)
            cancelled.advance(by: 0.3)
            check(cancelled.adminActions == [.install, .install] && cancelled.client.startCalls.count == 1,
                  "retry after cancel succeeds and remains idempotent")
            cancelledBridge.stop()

            let failed = HelperFixture(status: .notInstalled)
            failed.adminOutcome = .failed(code: 1)
            let (failedBridge, failedLogs) = makeBridgeWithLogs(helper: failed)
            var failedProgress: [Bool] = []
            var failedFeedback: [HIDHelperAdminFeedback] = []
            failedBridge.onAdminActionInProgressChanged = { failedProgress.append($0) }
            failedBridge.onAdminFeedback = { failedFeedback.append($0) }
            failedBridge.startForTesting()
            failedBridge.performAdminActionForTesting(.install)
            check(failedBridge.captureState == .openFailed(.helperNotInstalled) &&
                  failedFeedback == [.failed(.install, code: 1)] &&
                  failedProgress == [true, false] &&
                  failedLogs().contains("[CAST-HID] helper admin failed action=install reason=adminFailed code=1"),
                  "failed authorization keeps uninstalled state and reports genuine failure feedback")
            failedBridge.stop()

            let reinstall = HelperFixture(status: .invalidSignature)
            let (reinstallBridge, _) = makeBridgeWithLogs(helper: reinstall)
            reinstallBridge.startForTesting()
            check(reinstallBridge.captureState == .openFailed(.helperNeedsReinstall) &&
                  reinstall.client.handshakeCalls == 0,
                  "invalid or incomplete helper signature requires repair before connecting")
        }

        // Uninstall cancellation/failure restores the real old helper; success
        // clears it. Pending admin actions ignore duplicate clicks.
        do {
            let fixture = HelperFixture(status: .current(version: "12509"))
            fixture.holdAdmin = true
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            var connections: [Bool] = []
            var progress: [Bool] = []
            var feedback: [HIDHelperAdminFeedback] = []
            let console = ConsoleViewModel()
            console.helperInstallationStatus = .current(version: "12509")
            console.chromecastCapture = .captured
            bridge.onConnectionChanged = { connections.append($0) }
            bridge.onAdminActionInProgressChanged = { inProgress in
                progress.append(inProgress)
                console.helperAdminActionInProgress = inProgress
                if !inProgress {
                    console.applyHelperState(capture: bridge.captureState,
                                             installation: bridge.helperInstallationStatus)
                }
            }
            bridge.onAdminFeedback = { feedback.append($0) }
            bridge.startForTesting()
            let firstSession = fixture.client.startCalls.first ?? 0
            fixture.client.emit(.state(sessionID: firstSession, state: .captured))
            check(bridge.isCapturing && connections == [true], "uninstall fixture starts capturing")
            bridge.performAdminActionForTesting(.uninstall)
            check(bridge.isAdminActionInProgressForTesting && fixture.adminActions == [.uninstall],
                  "uninstall enters pending single-instance admin state")
            bridge.performAdminActionForTesting(.uninstall)
            check(fixture.adminActions == [.uninstall], "duplicate uninstall click while authorization is pending is ignored")
            let clientsBeforeCancel = fixture.makeClientCalls
            let startsBeforeCancel = fixture.client.startCalls.count
            fixture.finishPendingAdmin(.cancelled)
            check(!bridge.isAdminActionInProgressForTesting && bridge.isRunning &&
                  bridge.captureState == .waiting && bridge.openFailureForTesting == nil &&
                  fixture.adminActions == [.uninstall] &&
                  fixture.makeClientCalls == clientsBeforeCancel + 1 &&
                  fixture.client.startCalls.count == startsBeforeCancel + 1 &&
                  feedback.isEmpty && progress == [true, false] &&
                  logs().contains("[CAST-HID] helper admin cancelled action=uninstall") &&
                  !logs().joined(separator: "\n").contains("adminFailed"),
                  "cancelled uninstall restores installed state by reconnecting the real old helper")
            let secondSession = fixture.client.startCalls.last ?? 0
            fixture.client.emit(.state(sessionID: secondSession, state: .captured))
            check(bridge.isCapturing && bridge.captureState == .captured &&
                  console.helperInstallationStatus == .current(version: "12509") &&
                  console.chromecastCapture == .waiting &&
                  HelperControlState.resolve(capture: console.chromecastCapture,
                                             installation: console.helperInstallationStatus) == .installed &&
                  PrivacyRowStatus.helper(HelperControlState.resolve(
                      capture: console.chromecastCapture,
                      installation: console.helperInstallationStatus)).tone == .green,
                  "reconnected helper resumes capture after cancelled uninstall and keeps green installed row")
            bridge.stop()

            let failed = HelperFixture(status: .current(version: "12509"))
            failed.adminOutcome = .failed(code: 7)
            let (failedBridge, failedLogs) = makeBridgeWithLogs(helper: failed)
            var failedFeedback: [HIDHelperAdminFeedback] = []
            failedBridge.onAdminFeedback = { failedFeedback.append($0) }
            failedBridge.startForTesting()
            let failedSession = failed.client.startCalls.first ?? 0
            failed.client.emit(.state(sessionID: failedSession, state: .captured))
            let failedClientsBefore = failed.makeClientCalls
            failedBridge.performAdminActionForTesting(.uninstall)
            check(!failedBridge.isAdminActionInProgressForTesting &&
                  failedBridge.isRunning && failedBridge.captureState == .waiting &&
                  failed.makeClientCalls == failedClientsBefore + 1 &&
                  failedFeedback == [.failed(.uninstall, code: 7)] &&
                  failedLogs().contains("[CAST-HID] helper admin failed action=uninstall reason=adminFailed code=7") &&
                  !failedLogs().joined(separator: "\n").contains("helperUnavailable reason=adminFailed"),
                  "failed uninstall keeps installed state, reconnects old helper and reports failure feedback")
            failedBridge.stop()
        }

        // Repair cancellation restores the pre-action repair-needed state;
        // success reconnects and genuine failure keeps repair-needed feedback.
        do {
            let fixture = HelperFixture(status: .current(version: "12509"))
            fixture.client.handshakeResults = [.failure(.unavailable)]
            fixture.holdAdmin = true
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            var progress: [Bool] = []
            var feedback: [HIDHelperAdminFeedback] = []
            bridge.onAdminActionInProgressChanged = { progress.append($0) }
            bridge.onAdminFeedback = { feedback.append($0) }
            bridge.startForTesting()
            check(!bridge.isRunning && bridge.captureState == .openFailed(.helperUnavailable),
                  "crashed current helper starts in repair-needed state")
            bridge.repairHelperForTesting()
            check(bridge.isAdminActionInProgressForTesting && fixture.adminActions == [.install],
                  "repair uses force reinstall admin action")
            bridge.repairHelperForTesting()
            check(fixture.adminActions == [.install], "duplicate repair click while authorization is pending is ignored")
            let clientsBeforeCancel = fixture.makeClientCalls
            fixture.finishPendingAdmin(.cancelled)
            check(!bridge.isAdminActionInProgressForTesting && !bridge.isRunning &&
                  bridge.captureState == .openFailed(.helperUnavailable) &&
                  fixture.makeClientCalls == clientsBeforeCancel &&
                  feedback.isEmpty && progress == [true, false] &&
                  logs().contains("[CAST-HID] helper admin cancelled action=install") &&
                  !logs().joined(separator: "\n").contains("adminFailed"),
                  "cancelled repair returns to repair-needed state without error feedback")
            fixture.holdAdmin = false
            fixture.adminOutcome = .success
            fixture.status = .current(version: "12509")
            fixture.client.handshakeResults = [.success(HIDHelperHandshake(
                helperProtocolVersion: HIDHelperConstants.protocolVersion, helperVersion: "12509"
            ))]
            bridge.repairHelperForTesting()
            fixture.advance(by: 0.3)
            check(fixture.adminActions == [.install, .install] && bridge.isRunning &&
                  bridge.captureState == .waiting,
                  "explicit repair retry after cancel succeeds and reconnects")
            bridge.stop()

            let failed = HelperFixture(status: .current(version: "12509"))
            failed.client.handshakeResults = [.failure(.unavailable)]
            failed.adminOutcome = .failed(code: 9)
            let (failedBridge, failedLogs) = makeBridgeWithLogs(helper: failed)
            var failedFeedback: [HIDHelperAdminFeedback] = []
            failedBridge.onAdminFeedback = { failedFeedback.append($0) }
            failedBridge.startForTesting()
            failedBridge.repairHelperForTesting()
            check(!failedBridge.isRunning &&
                  failedBridge.captureState == .openFailed(.helperUnavailable) &&
                  failedFeedback == [.failed(.repair, code: 9)] &&
                  failedLogs().contains("[CAST-HID] helper admin failed action=install reason=adminFailed code=9"),
                  "failed repair keeps repair-needed state and reports repair failure feedback")
            failedBridge.stop()
        }

        // Update cancellation restores a running old helper without re-prompting;
        // genuine failure keeps update-needed state and reports feedback.
        do {
            let fixture = HelperFixture(status: .current(version: "12509"))
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            var progress: [Bool] = []
            var feedback: [HIDHelperAdminFeedback] = []
            bridge.onAdminActionInProgressChanged = { progress.append($0) }
            bridge.onAdminFeedback = { feedback.append($0) }
            bridge.startForTesting()
            check(bridge.isRunning, "update fixture starts old helper")
            fixture.status = .outdated(installed: "12508", expected: "12509")
            fixture.client.handshakeResults = [.success(HIDHelperHandshake(
                helperProtocolVersion: HIDHelperConstants.protocolVersion, helperVersion: "12508"
            ))]
            fixture.holdAdmin = true
            let clientsBeforeCancel = fixture.makeClientCalls
            bridge.performAdminActionForTesting(.update)
            check(bridge.isAdminActionInProgressForTesting && fixture.adminActions == [.update],
                  "update while old helper runs enters pending admin state")
            bridge.performAdminActionForTesting(.update)
            check(fixture.adminActions == [.update], "duplicate update click while authorization is pending is ignored")
            fixture.finishPendingAdmin(.cancelled)
            check(!bridge.isAdminActionInProgressForTesting && bridge.isRunning &&
                  bridge.captureState == .waiting && bridge.updateDeferredForTesting &&
                  fixture.makeClientCalls == clientsBeforeCancel + 1 &&
                  feedback.isEmpty && progress == [true, false] &&
                  logs().contains("[CAST-HID] helper admin cancelled action=update") &&
                  !logs().joined(separator: "\n").contains("adminFailed"),
                  "cancelled update reconnects the running old helper without error or update loop")
            bridge.stop()

            let failed = HelperFixture(status: .outdated(installed: "12509", expected: HIDHelperConstants.helperVersion),
                                       expectedVersion: HIDHelperConstants.helperVersion,
                                       handshakeResult: .success(HIDHelperHandshake(
                                           helperProtocolVersion: HIDHelperConstants.protocolVersion,
                                           helperVersion: "12509"
                                       )))
            failed.updateCandidate = HIDHelperUpdateCandidate(version: HIDHelperConstants.helperVersion, data: Data(repeating: 0xAA, count: 512))
            failed.client.updateResult = .failure(.rejected(.updateSignatureRejected))
            failed.adminOutcome = .failed(code: 5)
            let (failedBridge, failedLogs) = makeBridgeWithLogs(helper: failed)
            var failedFeedback: [HIDHelperAdminFeedback] = []
            failedBridge.onAdminFeedback = { failedFeedback.append($0) }
            failedBridge.startForTesting()
            check(failedBridge.captureState == .openFailed(.helperNeedsUpdate) &&
                  failedFeedback == [.failed(.update, code: 5)] &&
                  failedLogs().contains("[CAST-HID] helper admin failed action=update reason=adminFailed code=5"),
                  "failed update keeps update-needed state and reports update failure feedback")
            failedBridge.stop()
        }

        // Idempotent admin action: already-current helper skips authorization.
        do {
            let fixture = HelperFixture(status: .current(version: "12509"))
            let (bridge, _) = makeBridgeWithLogs(helper: fixture)
            bridge.performAdminActionForTesting(.install)
            check(fixture.adminActions.isEmpty && fixture.client.handshakeCalls == 1 &&
                  fixture.client.startCalls.count == 1,
                  "admin install is idempotent when helper is already current")
            bridge.stop()
            fixture.client.handshakeResults = [.success(HIDHelperHandshake(
                helperProtocolVersion: HIDHelperConstants.protocolVersion, helperVersion: "12509"
            ))]
            fixture.client.startCalls.removeAll()
            fixture.client.stopCalls.removeAll()
            fixture.client.invalidateCalls = 0
            bridge.performAdminActionForTesting(.update)
            check(fixture.adminActions.isEmpty && fixture.client.startCalls.count == 1,
                  "admin update is idempotent when helper is already current")
            bridge.stop()
        }

        // Helper start failures and device-match failures keep precise short states.
        do {
            let fixture = HelperFixture()
            fixture.client.startResults = [.failure(.rejected(.managerExclusiveAccess))]
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            var connections: [Bool] = []
            bridge.onConnectionChanged = { connections.append($0) }
            bridge.startForTesting()
            check(!bridge.isRunning && bridge.captureState == .openFailed(.exclusiveAccess) &&
                  bridge.openFailureForTesting == .exclusiveAccess && connections == [false],
                  "helper occupied 0xC5 maps to exclusive-access state")
            check(logs().last == "[CAST-HID] helper capture failed: reason=managerExclusiveAccess mode=root-helper",
                  "helper occupied start logs concise reason")
            bridge.stop()
        }
        do {
            let fixture = HelperFixture()
            fixture.client.startResults = [.failure(.rejected(.managerNotPermitted))]
            let (bridge, _) = makeBridgeWithLogs(helper: fixture)
            bridge.startForTesting()
            check(bridge.captureState == .openFailed(.helperApprovalRequired),
                  "helper 0xE2 surfaces the helper Input Monitoring guidance and settings action")
            bridge.stop()
        }
        do {
            let fixture = HelperFixture()
            fixture.client.startResults = [.failure(.unavailable)]
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            bridge.startForTesting()
            check(!bridge.isRunning && bridge.captureState == .openFailed(.helperUnavailable) &&
                  !logs().joined(separator: "\n").contains("report"),
                  "helper transport failure surfaces unavailable state")
            bridge.stop()
        }
        do {
            let fixture = HelperFixture()
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            var connections: [Bool] = []
            bridge.onConnectionChanged = { connections.append($0) }
            bridge.startForTesting()
            let session = fixture.client.startCalls.first ?? 0
            fixture.client.emit(.failed(sessionID: session, failure: .managerNotPermitted))
            check(bridge.isRunning && !bridge.isCapturing &&
                  bridge.captureState == .openFailed(.helperApprovalRequired) &&
                  connections == [false] && fixture.client.invalidateCalls == 0,
                  "helper device-match permission failure keeps session for retry and shows guidance")
            fixture.client.emit(.state(sessionID: session, state: .captured))
            check(bridge.isCapturing && bridge.captureState == .captured &&
                  bridge.openFailureForTesting == nil && connections == [false, true],
                  "later helper capture clears match failure")
            check(logs().last == "[CAST-HID] connected VID=0x18d1 PID=0x9450 mode=root-helper",
                  "recovered capture uses normal root-helper log")
            bridge.stop()
        }

        // Stopping while helper start reply is pending ignores a late reply.
        do {
            let fixture = HelperFixture()
            fixture.client.holdStart = true
            let (bridge, _) = makeBridgeWithLogs(helper: fixture)
            bridge.startForTesting()
            let session = fixture.client.startCalls.first ?? 0
            check(bridge.isRunning && bridge.captureState == .waiting && session > 0,
                  "pending helper start remains running/waiting")
            bridge.stop()
            check(!bridge.isRunning && fixture.client.stopCalls == [session],
                  "stop releases pending helper start")
            fixture.client.finishPendingStart(.success(()))
            check(!bridge.isRunning && !bridge.isCapturing && bridge.captureState == .waiting,
                  "late helper start reply after stop is ignored")
        }

        // Handshake version mismatch: prefer authenticated self-update, then
        // reconnect and capture with the new version.
        do {
            let fixture = HelperFixture(status: .outdated(installed: protectedOld, expected: futureTarget), expectedVersion: futureTarget,
                                        handshakeResult: .success(HIDHelperHandshake(
                                            helperProtocolVersion: HIDHelperConstants.protocolVersion,
                                            helperVersion: protectedOld
                                        )))
            fixture.client.handshakeResults.append(.success(HIDHelperHandshake(
                helperProtocolVersion: HIDHelperConstants.protocolVersion,
                helperVersion: futureTarget
            )))
            let candidate = HIDHelperUpdateCandidate(version: futureTarget, data: Data(repeating: 0xAA, count: 4096))
            fixture.updateCandidate = candidate
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            bridge.startForTesting()
            fixture.advance(by: 0.3)
            check(fixture.client.updateCandidates == [candidate] &&
                  fixture.adminActions.isEmpty &&
                  fixture.client.handshakeCalls == 2 &&
                  fixture.client.startCalls.count == 1 && bridge.isRunning,
                  "old helper self-updates over authenticated XPC and reconnects without admin prompt")
            check(logs().contains("[CAST-HID] updating helper from=\(protectedOld) to=\(futureTarget) mode=root-helper") &&
                  logs().contains("[CAST-HID] helper updated to=\(futureTarget) mode=root-helper"),
                  "self-update logs identify numeric versions only")
            bridge.stop()
        }

        // First upgrade from a released 1.6.1 (12511) helper must not use the
        // old helper's same-process-group watchdog self-update. It falls back
        // to the administrator-authorized installer path instead.
        do {
            let legacyBuild = "12511"
            let newBuild = HIDHelperConstants.helperVersion
            let fixture = HelperFixture(status: .outdated(installed: legacyBuild, expected: newBuild),
                                        expectedVersion: newBuild,
                                        handshakeResult: .success(HIDHelperHandshake(
                                            helperProtocolVersion: HIDHelperConstants.protocolVersion,
                                            helperVersion: legacyBuild
                                        )))
            fixture.updateCandidate = HIDHelperUpdateCandidate(version: newBuild,
                                                               data: Data(repeating: 0xEE, count: 1024))
            fixture.holdAdmin = true
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            bridge.startForTesting()
            check(fixture.client.updateCandidates.isEmpty &&
                  fixture.adminActions == [.update] &&
                  bridge.isAdminActionInProgressForTesting,
                  "released 1.6.1 helper is routed to protected admin update instead of self-update")
            check(logs().contains("[CAST-HID] helper self-update blocked reason=unprotectedOldHelper mode=root-helper"),
                  "blocked legacy self-update logs a concise reason")
            fixture.status = .current(version: newBuild)
            fixture.client.handshakeResults = [.success(HIDHelperHandshake(
                helperProtocolVersion: HIDHelperConstants.protocolVersion,
                helperVersion: newBuild
            ))]
            fixture.finishPendingAdmin(.success)
            fixture.advance(by: 0.3)
            check(bridge.isRunning && bridge.captureState == .waiting &&
                  fixture.client.startCalls.count == 1,
                  "protected admin update reconnects to the new helper normally")
            bridge.stop()
        }

        // First upgrade where the new helper never starts: the installer's
        // detached watchdog restores the old helper, and the app retries across
        // the confirmation window without re-prompting or looping.
        do {
            let legacyBuild = "12511"
            let newBuild = HIDHelperConstants.helperVersion
            let fixture = HelperFixture(status: .outdated(installed: legacyBuild, expected: newBuild),
                                        expectedVersion: newBuild,
                                        handshakeResult: .success(HIDHelperHandshake(
                                            helperProtocolVersion: HIDHelperConstants.protocolVersion,
                                            helperVersion: legacyBuild
                                        )))
            fixture.holdAdmin = true
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            bridge.startForTesting()
            check(fixture.adminActions == [.update] && fixture.client.updateCandidates.isEmpty,
                  "first upgrade enters protected admin update before any self-update XPC")
            let oldResult = Result<HIDHelperHandshake, HIDHelperClientFailure>.success(HIDHelperHandshake(
                helperProtocolVersion: HIDHelperConstants.protocolVersion,
                helperVersion: legacyBuild
            ))
            fixture.client.handshakeResults = Array(repeating: .failure(.unavailable), count: 16) + [oldResult]
            fixture.status = .current(version: newBuild)
            fixture.finishPendingAdmin(.success)
            fixture.advance(by: 0.3)
            fixture.advance(by: 14.9)
            check(!bridge.manualRepairRequiredForTesting && !bridge.updateDeferredForTesting &&
                  fixture.adminActions == [.update],
                  "first upgrade waits across watchdog window when new helper never starts")
            fixture.status = .outdated(installed: legacyBuild, expected: newBuild)
            fixture.advance(by: 1.1)
            check(bridge.isRunning && bridge.updateDeferredForTesting &&
                  !bridge.manualRepairRequiredForTesting &&
                  fixture.adminActions == [.update] &&
                  logs().contains("[CAST-HID] helper update deferred mode=root-helper"),
                  "first upgrade recovers to watchdog-restored old helper without update loop")
            bridge.stop()
        }

        // First upgrade canceled at administrator authorization restores the
        // old helper and does not repeat the update prompt.
        do {
            let legacyBuild = "12511"
            let newBuild = HIDHelperConstants.helperVersion
            let fixture = HelperFixture(status: .outdated(installed: legacyBuild, expected: newBuild),
                                        expectedVersion: newBuild,
                                        handshakeResult: .success(HIDHelperHandshake(
                                            helperProtocolVersion: HIDHelperConstants.protocolVersion,
                                            helperVersion: legacyBuild
                                        )))
            fixture.holdAdmin = true
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            bridge.startForTesting()
            check(fixture.adminActions == [.update] && fixture.client.updateCandidates.isEmpty,
                  "first upgrade authorization pending without self-update")
            fixture.client.handshakeResults = [.success(HIDHelperHandshake(
                helperProtocolVersion: HIDHelperConstants.protocolVersion,
                helperVersion: legacyBuild
            ))]
            fixture.finishPendingAdmin(.cancelled)
            check(bridge.isRunning && bridge.updateDeferredForTesting &&
                  fixture.adminActions == [.update] && fixture.client.updateCandidates.isEmpty &&
                  logs().contains("[CAST-HID] helper admin cancelled action=update"),
                  "cancelled first upgrade reconnects old helper without reprompting")
            bridge.stop()
        }

        // Self-update rejection falls back once to the admin update hook; a
        // successful admin update reconnects once with the new helper.
        do {
            let fixture = HelperFixture(status: .outdated(installed: protectedOld, expected: futureTarget), expectedVersion: futureTarget,
                                        handshakeResult: .success(HIDHelperHandshake(
                                            helperProtocolVersion: HIDHelperConstants.protocolVersion,
                                            helperVersion: protectedOld
                                        )))
            fixture.updateCandidate = HIDHelperUpdateCandidate(
                version: futureTarget, data: Data(repeating: 0xBB, count: 1024)
            )
            fixture.client.updateResult = .failure(.rejected(.updateSignatureRejected))
            fixture.holdAdmin = true
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            bridge.startForTesting()
            check(fixture.client.updateCandidates.count == 1 &&
                  fixture.adminActions == [.update] && bridge.isRunning,
                  "rejected self-update falls back once to admin update prompt")
            check(logs().contains("[CAST-HID] helper self-update failed reason=updateSignatureRejected mode=root-helper") &&
                  logs().contains("[CAST-HID] helper update required reason=selfUpdateFailed mode=root-helper"),
                  "self-update rejection logs concise reason")
            fixture.client.handshakeResults = [.success(HIDHelperHandshake(
                helperProtocolVersion: HIDHelperConstants.protocolVersion,
                helperVersion: futureTarget
            ))]
            fixture.finishPendingAdmin(.success)
            fixture.advance(by: 0.3)
            check(bridge.isRunning && fixture.client.handshakeCalls == 2 &&
                  fixture.client.startCalls.count == 1 && fixture.adminActions == [.update],
                  "admin update completion reconnects once to the new helper")
            bridge.stop()
        }
        do {
            let fixture = HelperFixture(status: .outdated(installed: protectedOld, expected: futureTarget), expectedVersion: futureTarget,
                                        handshakeResult: .success(HIDHelperHandshake(
                                            helperProtocolVersion: HIDHelperConstants.protocolVersion,
                                            helperVersion: protectedOld
                                        )))
            fixture.updateCandidate = HIDHelperUpdateCandidate(
                version: futureTarget, data: Data(repeating: 0xCC, count: 512)
            )
            fixture.client.updateResult = .failure(.rejected(.updateSignatureRejected))
            fixture.adminOutcome = .cancelled
            let (bridge, _) = makeBridgeWithLogs(helper: fixture)
            bridge.startForTesting()
            check(fixture.adminActions == [.update] &&
                  bridge.captureState == .openFailed(.helperNeedsUpdate),
                  "cancelled admin update restores retryable update state")
            // A later automatic retry must not prompt again; it stays in the
            // concise update-needed state until the user presses the button.
            bridge.startForTesting()
            check(fixture.adminActions == [.update] &&
                  bridge.captureState == .openFailed(.helperNeedsUpdate),
                  "automatic update fallback is not repeated on every retry")
            // Explicit retry triggers one admin prompt again and recovers.
            fixture.status = .outdated(installed: protectedOld, expected: futureTarget)
            fixture.adminOutcome = .success
            fixture.client.handshakeResults = [.success(HIDHelperHandshake(
                helperProtocolVersion: HIDHelperConstants.protocolVersion,
                helperVersion: futureTarget
            ))]
            fixture.onAdminAction = { [weak fixture] action in
                if action == .update { fixture?.status = .current(version: futureTarget) }
            }
            bridge.performAdminActionForTesting(.update)
            fixture.advance(by: 0.3)
            check(fixture.adminActions == [.update, .update] &&
                  fixture.client.startCalls.count == 1 && bridge.isRunning,
                  "explicit retry after cancelled update completes admin update and reconnects")
            bridge.stop()
        }
        // Missing candidate also falls back to admin update exactly once.
        do {
            let fixture = HelperFixture(status: .outdated(installed: protectedOld, expected: futureTarget), expectedVersion: futureTarget,
                                        handshakeResult: .success(HIDHelperHandshake(
                                            helperProtocolVersion: HIDHelperConstants.protocolVersion,
                                            helperVersion: protectedOld
                                        )))
            fixture.updateCandidate = nil
            fixture.adminOutcome = .cancelled
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            bridge.startForTesting()
            check(fixture.adminActions == [.update] &&
                  bridge.captureState == .openFailed(.helperNeedsUpdate),
                  "missing update candidate falls back to admin prompt and cancel keeps update state")
            check(logs().contains("[CAST-HID] helper self-update unavailable reason=candidate mode=root-helper"),
                  "invalid update candidate logs without binary data")
            bridge.stop()
        }

        // Protocol mismatch triggers the same fallback policy.
        do {
            let fixture = HelperFixture(status: .outdated(installed: protectedOld, expected: futureTarget), expectedVersion: futureTarget,
                                        handshakeResult: .success(HIDHelperHandshake(
                                            helperProtocolVersion: HIDHelperConstants.protocolVersion + 1,
                                            helperVersion: futureTarget
                                        )))
            fixture.adminOutcome = .cancelled
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            bridge.startForTesting()
            check(fixture.adminActions == [.update] &&
                  bridge.captureState == .openFailed(.helperNeedsUpdate) &&
                  logs().contains("[CAST-HID] helper update required reason=protocolMismatch mode=root-helper"),
                  "protocol mismatch requires update and preserves retryable short state")
            bridge.stop()
        }

        // Completed update state: newer helper is accepted without update.
        do {
            let fixture = HelperFixture(status: .outdated(installed: protectedOld, expected: futureTarget), expectedVersion: futureTarget,
                                        handshakeResult: .success(HIDHelperHandshake(
                                            helperProtocolVersion: HIDHelperConstants.protocolVersion,
                                            helperVersion: futureTarget
                                        )))
            let (bridge, _) = makeBridgeWithLogs(helper: fixture)
            bridge.startForTesting()
            check(fixture.client.updateCandidates.isEmpty && fixture.adminActions.isEmpty &&
                  fixture.client.startCalls.count == 1 && bridge.isRunning,
                  "same-protocol newer helper is accepted without downgrade or prompt")
            bridge.stop()
        }


        // Repair force-reinstalls even when files look current; uninstall
        // surfaces the installable state without reconnecting.
        do {
            let fixture = HelperFixture(status: .current(version: HIDHelperConstants.helperVersion), expectedVersion: HIDHelperConstants.helperVersion)
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            bridge.startForTesting()
            bridge.repairHelperForTesting()
            fixture.advance(by: 0.3)
            check(fixture.adminActions == [.install] && bridge.isRunning &&
                  fixture.client.handshakeCalls == 2 &&
                  logs().contains("[CAST-HID] helper admin completed action=install"),
                  "repair action forcibly reinstalls a current-looking helper and reconnects")
            bridge.stop()
        }
        do {
            // The settings repair action uses this force repair path via
            // console.reinstallHelper -> provider.repairHIDHelper -> repairHelper:
            // current files with an unloaded/crashed LaunchDaemon still prompt
            // the admin-authorized installer.
            let fixture = HelperFixture(status: .current(version: HIDHelperConstants.helperVersion), expectedVersion: HIDHelperConstants.helperVersion)
            fixture.client.handshakeResults = [.failure(.unavailable)]
            let (bridge, _) = makeBridgeWithLogs(helper: fixture)
            bridge.startForTesting()
            check(bridge.captureState == .openFailed(.helperUnavailable) &&
                  fixture.adminActions.isEmpty,
                  "crashed/unloaded current helper surfaces unavailable without auto prompt")
            fixture.client.handshakeResults = [.success(HIDHelperHandshake(
                helperProtocolVersion: HIDHelperConstants.protocolVersion, helperVersion: HIDHelperConstants.helperVersion
            ))]
            bridge.repairHelperForTesting()
            check(fixture.adminActions == [.install],
                  "force reinstall triggers admin installer even when helper files look current after service crash")
            fixture.advance(by: 0.3)
            check(bridge.isRunning,
                  "force reinstall reconnects after admin installer completes for crashed current helper")
            bridge.stop()
        }
        do {
            let fixture = HelperFixture(status: .current(version: "12509"), expectedVersion: "12509")
            fixture.onAdminAction = { [weak fixture] action in
                if action == .uninstall { fixture?.status = .notInstalled }
            }
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            var feedback: [HIDHelperAdminFeedback] = []
            var connections: [Bool] = []
            let console = ConsoleViewModel()
            console.helperInstallationStatus = .current(version: "12509")
            console.chromecastCapture = .captured
            bridge.onAdminFeedback = { feedback.append($0) }
            bridge.onConnectionChanged = { connections.append($0) }
            bridge.onAdminActionInProgressChanged = { inProgress in
                console.helperAdminActionInProgress = inProgress
                if !inProgress {
                    console.applyHelperState(capture: bridge.captureState,
                                             installation: bridge.helperInstallationStatus)
                }
            }
            bridge.startForTesting()
            let session = fixture.client.startCalls.first ?? 0
            fixture.client.emit(.state(sessionID: session, state: .captured))
            check(bridge.isCapturing && connections == [true], "uninstall fixture starts capturing")
            bridge.performAdminActionForTesting(.uninstall)
            let resolvedControl = HelperControlState.resolve(capture: bridge.captureState,
                                                             installation: bridge.helperInstallationStatus)
            let resolvedRow = PrivacyRowStatus.helper(resolvedControl)
            check(fixture.adminActions == [.uninstall] &&
                  bridge.helperInstallationStatus == .notInstalled &&
                  bridge.captureState == .openFailed(.helperNotInstalled) &&
                  !bridge.isRunning && connections == [true, false, false] &&
                  feedback.isEmpty &&
                  resolvedControl == .notInstalled && resolvedControl.actionTitleKey == "安装" &&
                  resolvedRow.tone == .yellow &&
                  HelperFooterIssue.resolve(capture: bridge.captureState,
                                            installation: bridge.helperInstallationStatus) == .notInstalled &&
                  console.helperInstallationStatus == .notInstalled &&
                  console.chromecastCapture == .openFailed(.helperNotInstalled) &&
                  !console.helperAdminActionInProgress &&
                  HelperControlState.resolve(capture: console.chromecastCapture,
                                             installation: console.helperInstallationStatus) == .notInstalled &&
                  PrivacyRowStatus.helper(HelperControlState.resolve(
                      capture: console.chromecastCapture,
                      installation: console.helperInstallationStatus)).tone == .yellow &&
                  logs().contains("[CAST-HID] helper admin completed action=uninstall"),
                  "uninstall success clears helper state and immediately maps the console row to yellow Install without extra feedback")
            bridge.stop()
        }
        // Uninstall remains available for abnormal non-current helpers and
        // preserves the same admin feedback/state restoration rules.
        do {
            for status in [HIDHelperInstallationStatus.invalidSignature, .incomplete,
                           .outdated(installed: "12509", expected: "12510")] {
                let fixture = HelperFixture(status: status, expectedVersion: "12510")
                fixture.onAdminAction = { [weak fixture] action in
                    if action == .uninstall { fixture?.status = .notInstalled }
                }
                let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
                var feedback: [HIDHelperAdminFeedback] = []
                bridge.onAdminFeedback = { feedback.append($0) }
                bridge.startForTesting()
                let beforeControl = HelperControlState.resolve(capture: bridge.captureState,
                                                               installation: bridge.helperInstallationStatus)
                check(beforeControl.offersSecondaryUninstall &&
                      (status == .outdated(installed: "12509", expected: "12510")
                        ? bridge.captureState == .waiting
                        : bridge.captureState == .openFailed(.helperNeedsReinstall)),
                      "abnormal non-current helper starts outside current state")
                bridge.performAdminActionForTesting(.uninstall)
                let afterControl = HelperControlState.resolve(capture: bridge.captureState,
                                                              installation: bridge.helperInstallationStatus)
                check(fixture.adminActions == [.uninstall] && feedback.isEmpty &&
                      bridge.helperInstallationStatus == .notInstalled &&
                      bridge.captureState == .openFailed(.helperNotInstalled) &&
                      afterControl == .notInstalled &&
                      logs().contains("[CAST-HID] helper admin completed action=uninstall"),
                      "abnormal non-current helper uninstall succeeds with admin action and clears state")
                bridge.stop()
            }
            let failed = HelperFixture(status: .invalidSignature)
            failed.adminOutcome = .failed(code: 5)
            let (failedBridge, failedLogs) = makeBridgeWithLogs(helper: failed)
            var failedFeedback: [HIDHelperAdminFeedback] = []
            failedBridge.onAdminFeedback = { failedFeedback.append($0) }
            failedBridge.startForTesting()
            let beforeFailure = failedBridge.captureState
            failedBridge.performAdminActionForTesting(.uninstall)
            check(failed.adminActions == [.uninstall] &&
                  failedBridge.captureState == beforeFailure &&
                  failedBridge.captureState == .openFailed(.helperNeedsReinstall) &&
                  failedFeedback == [.failed(.uninstall, code: 5)] &&
                  failedLogs().contains("[CAST-HID] helper admin failed action=uninstall reason=adminFailed code=5"),
                  "failed uninstall of abnormal helper preserves repair-needed state and feedback")
            failedBridge.stop()
        }

        // Admin completion pushes settled helper state to the console immediately
        // (no page transition or second click needed), while cancellation/failure
        // restore the prior not-installed row and failure queue behavior.
        do {
            let fixture = HelperFixture(status: .notInstalled)
            fixture.holdAdmin = true
            let (bridge, _) = makeBridgeWithLogs(helper: fixture)
            let console = ConsoleViewModel()
            console.helperInstallationStatus = .notInstalled
            console.chromecastCapture = .openFailed(.helperNotInstalled)
            var progress: [Bool] = []
            var completionState: (HIDHelperInstallationStatus, HIDCaptureState)?
            bridge.onAdminActionInProgressChanged = { inProgress in
                progress.append(inProgress)
                console.helperAdminActionInProgress = inProgress
                if !inProgress {
                    console.applyHelperState(capture: bridge.captureState,
                                             installation: bridge.helperInstallationStatus)
                    completionState = (bridge.helperInstallationStatus, bridge.captureState)
                }
            }
            bridge.startForTesting()
            bridge.performAdminActionForTesting(.install)
            check(console.helperAdminActionInProgress && progress == [true] &&
                  HelperControlState.resolve(capture: console.chromecastCapture,
                                             installation: console.helperInstallationStatus) == .notInstalled,
                  "install authorization keeps the not-installed row disabled until completion")
            fixture.status = .current(version: HIDHelperConstants.helperVersion)
            fixture.finishPendingAdmin(.success)
            let resolved = HelperControlState.resolve(capture: console.chromecastCapture,
                                                      installation: console.helperInstallationStatus)
            let row = PrivacyRowStatus.helper(resolved)
            check(progress == [true, false] && !console.helperAdminActionInProgress &&
                  completionState?.0 == .current(version: HIDHelperConstants.helperVersion) &&
                  completionState?.1 == .waiting &&
                  console.helperInstallationStatus == .current(version: HIDHelperConstants.helperVersion) &&
                  console.chromecastCapture == .waiting &&
                  resolved == .installed && resolved.actionTitleKey == "卸载" &&
                  row.tone == .green &&
                  HelperFooterIssue.resolve(capture: console.chromecastCapture,
                                            installation: console.helperInstallationStatus) == nil,
                  "install success immediately refreshes console to installed/green/uninstall before reconnect")
            bridge.stop()
        }
        do {
            let fixture = HelperFixture(status: .notInstalled)
            fixture.holdAdmin = true
            let (bridge, _) = makeBridgeWithLogs(helper: fixture)
            let console = ConsoleViewModel()
            console.helperInstallationStatus = .notInstalled
            console.chromecastCapture = .openFailed(.helperNotInstalled)
            var progress: [Bool] = []
            bridge.onAdminActionInProgressChanged = { inProgress in
                progress.append(inProgress)
                console.helperAdminActionInProgress = inProgress
                if !inProgress {
                    console.applyHelperState(capture: bridge.captureState,
                                             installation: bridge.helperInstallationStatus)
                }
            }
            bridge.startForTesting()
            bridge.performAdminActionForTesting(.install)
            fixture.finishPendingAdmin(.cancelled)
            let resolved = HelperControlState.resolve(capture: console.chromecastCapture,
                                                      installation: console.helperInstallationStatus)
            check(progress == [true, false] &&
                  console.helperInstallationStatus == .notInstalled &&
                  console.chromecastCapture == .openFailed(.helperNotInstalled) &&
                  resolved == .notInstalled && resolved.actionTitleKey == "安装" &&
                  PrivacyRowStatus.helper(resolved).tone == .yellow &&
                  HelperFooterIssue.resolve(capture: console.chromecastCapture,
                                            installation: console.helperInstallationStatus) == .notInstalled,
                  "cancelled install restores the yellow Install row immediately without false success")
            bridge.stop()
        }
        do {
            let fixture = HelperFixture(status: .notInstalled)
            fixture.holdAdmin = true
            let (bridge, _) = makeBridgeWithLogs(helper: fixture)
            let console = ConsoleViewModel()
            console.helperInstallationStatus = .notInstalled
            console.chromecastCapture = .openFailed(.helperNotInstalled)
            var progress: [Bool] = []
            bridge.onAdminActionInProgressChanged = { inProgress in
                progress.append(inProgress)
                console.helperAdminActionInProgress = inProgress
                if !inProgress {
                    console.applyHelperState(capture: bridge.captureState,
                                             installation: bridge.helperInstallationStatus)
                }
            }
            bridge.onAdminFeedback = { console.reportHelperAdminFailure($0) }
            bridge.startForTesting()
            bridge.performAdminActionForTesting(.install)
            fixture.finishPendingAdmin(.failed(code: 1))
            let resolved = HelperControlState.resolve(capture: console.chromecastCapture,
                                                      installation: console.helperInstallationStatus)
            check(progress == [true, false] &&
                  console.helperInstallationStatus == .notInstalled &&
                  console.chromecastCapture == .openFailed(.helperNotInstalled) &&
                  resolved == .notInstalled && resolved.actionTitleKey == "安装" &&
                  PrivacyRowStatus.helper(resolved).tone == .yellow &&
                  console.helperAdminFailure?.feedback == .failed(.install, code: 1) &&
                  console.takeHelperAdminFailure()?.feedback == .failed(.install, code: 1),
                  "failed install restores the yellow Install row immediately and queues failure feedback")
            bridge.stop()
        }
        do {
            let fixture = HelperFixture(status: .outdated(installed: "12509", expected: HIDHelperConstants.helperVersion),
                                        expectedVersion: HIDHelperConstants.helperVersion)
            fixture.holdAdmin = true
            let (bridge, _) = makeBridgeWithLogs(helper: fixture)
            let console = ConsoleViewModel()
            console.helperInstallationStatus = .outdated(installed: "12509", expected: HIDHelperConstants.helperVersion)
            console.chromecastCapture = .openFailed(.helperNeedsUpdate)
            var progress: [Bool] = []
            bridge.onAdminActionInProgressChanged = { inProgress in
                progress.append(inProgress)
                console.helperAdminActionInProgress = inProgress
                if !inProgress {
                    console.applyHelperState(capture: bridge.captureState,
                                             installation: bridge.helperInstallationStatus)
                }
            }
            bridge.performAdminActionForTesting(.update)
            fixture.status = .current(version: HIDHelperConstants.helperVersion)
            fixture.finishPendingAdmin(.success)
            let resolved = HelperControlState.resolve(capture: console.chromecastCapture,
                                                      installation: console.helperInstallationStatus)
            check(progress == [true, false] &&
                  console.helperInstallationStatus == .current(version: HIDHelperConstants.helperVersion) &&
                  console.chromecastCapture == .waiting &&
                  resolved == .installed && resolved.actionTitleKey == "卸载" &&
                  PrivacyRowStatus.helper(resolved).tone == .green,
                  "update success immediately refreshes console to installed/green/uninstall before reconnect")
            bridge.stop()
        }
        do {
            let fixture = HelperFixture(status: .current(version: "12509"))
            fixture.client.handshakeResults = [.failure(.unavailable)]
            fixture.holdAdmin = true
            let (bridge, _) = makeBridgeWithLogs(helper: fixture)
            let console = ConsoleViewModel()
            console.helperInstallationStatus = .current(version: "12509")
            console.chromecastCapture = .openFailed(.helperUnavailable)
            var progress: [Bool] = []
            bridge.onAdminActionInProgressChanged = { inProgress in
                progress.append(inProgress)
                console.helperAdminActionInProgress = inProgress
                if !inProgress {
                    console.applyHelperState(capture: bridge.captureState,
                                             installation: bridge.helperInstallationStatus)
                }
            }
            bridge.startForTesting()
            check(HelperControlState.resolve(capture: console.chromecastCapture,
                                             installation: console.helperInstallationStatus) == .needsRepair,
                  "repair fixture starts in red repair-needed state")
            bridge.repairHelperForTesting()
            fixture.status = .current(version: HIDHelperConstants.helperVersion)
            fixture.finishPendingAdmin(.success)
            let resolved = HelperControlState.resolve(capture: console.chromecastCapture,
                                                      installation: console.helperInstallationStatus)
            check(progress == [true, false] &&
                  console.helperInstallationStatus == .current(version: HIDHelperConstants.helperVersion) &&
                  console.chromecastCapture == .waiting &&
                  resolved == .installed && resolved.actionTitleKey == "卸载" &&
                  PrivacyRowStatus.helper(resolved).tone == .green,
                  "repair success immediately refreshes console to installed/green/uninstall before reconnect")
            bridge.stop()
        }

        // Permission reconciliation while initial accessibility/input-monitoring
        // permissions are still denied: an in-flight admin helper dialog is not
        // a capture resource and must never be stopped or lose its completion.
        do {
            let denied = RuntimePermissionState(accessibility: false, inputMonitoring: false)
            let granted = RuntimePermissionState(accessibility: true, inputMonitoring: true)
            var policy = PermissionRuntimePolicy()
            let fixture = HelperFixture(status: .notInstalled, expectedVersion: HIDHelperConstants.helperVersion)
            fixture.holdAdmin = true
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            let console = ConsoleViewModel()
            console.helperInstallationStatus = .notInstalled
            console.chromecastCapture = .openFailed(.helperNotInstalled)
            var progress: [Bool] = []
            bridge.onAdminActionInProgressChanged = { inProgress in
                progress.append(inProgress)
                console.helperAdminActionInProgress = inProgress
                if !inProgress {
                    console.applyHelperState(capture: bridge.captureState,
                                             installation: bridge.helperInstallationStatus)
                }
            }
            func tick(_ state: RuntimePermissionState, now: TimeInterval) -> PermissionRuntimePolicy.Action {
                let action = policy.reconcile(state, providerRunning: bridge.isRunning,
                                              helperAdminActionInProgress: bridge.isAdminActionInProgressForTesting,
                                              now: now)
                switch action {
                case .start:
                    if !bridge.isRunning { bridge.startForTesting() }
                case .stop:
                    bridge.stop()
                case .none: break
                }
                return action
            }
            check(tick(denied, now: 0) == .stop && !bridge.isRunning,
                  "denied initial permission tick stops idle resources before install")
            bridge.startForTesting()
            check(bridge.captureState == .openFailed(.helperNotInstalled),
                  "not-installed helper returns to installable state without auto prompt")
            bridge.performAdminActionForTesting(.install)
            check(bridge.isAdminActionInProgressForTesting && progress == [true] &&
                  fixture.adminActions == [.install],
                  "install authorization starts from denied-permission state")
            check(tick(denied, now: 1) == .none && bridge.isAdminActionInProgressForTesting &&
                  progress == [true] && !logs().joined(separator: "\n").contains("admin cancelled"),
                  "permission tick during admin install does not stop or cancel it")
            fixture.status = .current(version: HIDHelperConstants.helperVersion)
            fixture.finishPendingAdmin(.success)
            let installedControl = HelperControlState.resolve(capture: console.chromecastCapture,
                                                               installation: console.helperInstallationStatus)
            let installedRow = PrivacyRowStatus.helper(installedControl)
            check(progress == [true, false] &&
                  logs().contains("[CAST-HID] helper admin completed action=install") &&
                  console.helperInstallationStatus == .current(version: HIDHelperConstants.helperVersion) &&
                  console.chromecastCapture == .waiting &&
                  !console.helperAdminActionInProgress &&
                  installedControl == .installed && installedControl.actionTitleKey == "卸载" &&
                  installedRow.tone == .green &&
                  HelperFooterIssue.resolve(capture: console.chromecastCapture,
                                            installation: console.helperInstallationStatus) == nil,
                  "install success arrives during denied permissions and immediately shows installed/green/uninstall")
            fixture.advance(by: 0.3)
            check(bridge.isRunning, "successful admin install reconnects helper before permissions")
            check(tick(denied, now: 2) == .stop && !bridge.isRunning,
                  "denied permissions still stop settled helper capture after admin action")
            check(console.helperInstallationStatus == .current(version: HIDHelperConstants.helperVersion) &&
                  HelperControlState.resolve(capture: console.chromecastCapture,
                                             installation: console.helperInstallationStatus) == .installed,
                  "settled helper teardown preserves installed console state")
            check(tick(granted, now: 3) == .start && bridge.isRunning,
                  "granting permissions later starts helper capture without a second admin action")
            bridge.stop()
        }
        do {
            let denied = RuntimePermissionState(accessibility: false, inputMonitoring: false)
            let fixture = HelperFixture(status: .notInstalled, expectedVersion: HIDHelperConstants.helperVersion)
            fixture.holdAdmin = true
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            let console = ConsoleViewModel()
            console.helperInstallationStatus = .notInstalled
            console.chromecastCapture = .openFailed(.helperNotInstalled)
            var policy = PermissionRuntimePolicy()
            var progress: [Bool] = []
            bridge.onAdminActionInProgressChanged = { inProgress in
                progress.append(inProgress)
                console.helperAdminActionInProgress = inProgress
                if !inProgress {
                    console.applyHelperState(capture: bridge.captureState,
                                             installation: bridge.helperInstallationStatus)
                }
            }
            func tick(now: TimeInterval) -> PermissionRuntimePolicy.Action {
                let action = policy.reconcile(denied, providerRunning: bridge.isRunning,
                                              helperAdminActionInProgress: bridge.isAdminActionInProgressForTesting,
                                              now: now)
                if action == .stop { bridge.stop() }
                return action
            }
            _ = tick(now: 0)
            bridge.startForTesting()
            bridge.performAdminActionForTesting(.install)
            check(tick(now: 1) == .none && bridge.isAdminActionInProgressForTesting &&
                  progress == [true],
                  "denied-permission tick keeps pending install authorization alive")
            fixture.finishPendingAdmin(.cancelled)
            let cancelledControl = HelperControlState.resolve(capture: console.chromecastCapture,
                                                               installation: console.helperInstallationStatus)
            check(progress == [true, false] &&
                  logs().contains("[CAST-HID] helper admin cancelled action=install") &&
                  !logs().joined(separator: "\n").contains("admin completed") &&
                  console.helperInstallationStatus == .notInstalled &&
                  console.chromecastCapture == .openFailed(.helperNotInstalled) &&
                  cancelledControl == .notInstalled && cancelledControl.actionTitleKey == "安装" &&
                  PrivacyRowStatus.helper(cancelledControl).tone == .yellow &&
                  HelperFooterIssue.resolve(capture: console.chromecastCapture,
                                            installation: console.helperInstallationStatus) == .notInstalled,
                  "cancelled install under denied permissions restores yellow install without false success")
            bridge.stop()
        }
        do {
            let denied = RuntimePermissionState(accessibility: false, inputMonitoring: false)
            let fixture = HelperFixture(status: .notInstalled, expectedVersion: HIDHelperConstants.helperVersion)
            fixture.holdAdmin = true
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            let console = ConsoleViewModel()
            console.helperInstallationStatus = .notInstalled
            console.chromecastCapture = .openFailed(.helperNotInstalled)
            var policy = PermissionRuntimePolicy()
            var progress: [Bool] = []
            bridge.onAdminActionInProgressChanged = { inProgress in
                progress.append(inProgress)
                console.helperAdminActionInProgress = inProgress
                if !inProgress {
                    console.applyHelperState(capture: bridge.captureState,
                                             installation: bridge.helperInstallationStatus)
                }
            }
            bridge.onAdminFeedback = { console.reportHelperAdminFailure($0) }
            func tick(now: TimeInterval) -> PermissionRuntimePolicy.Action {
                let action = policy.reconcile(denied, providerRunning: bridge.isRunning,
                                              helperAdminActionInProgress: bridge.isAdminActionInProgressForTesting,
                                              now: now)
                if action == .stop { bridge.stop() }
                return action
            }
            _ = tick(now: 0)
            bridge.startForTesting()
            bridge.performAdminActionForTesting(.install)
            check(tick(now: 1) == .none && bridge.isAdminActionInProgressForTesting &&
                  progress == [true],
                  "denied-permission tick keeps pending install authorization alive before failure")
            fixture.finishPendingAdmin(.failed(code: 1))
            let failedControl = HelperControlState.resolve(capture: console.chromecastCapture,
                                                            installation: console.helperInstallationStatus)
            check(progress == [true, false] &&
                  logs().contains("[CAST-HID] helper admin failed action=install reason=adminFailed code=1") &&
                  !logs().joined(separator: "\n").contains("admin completed") &&
                  console.helperInstallationStatus == .notInstalled &&
                  console.chromecastCapture == .openFailed(.helperNotInstalled) &&
                  failedControl == .notInstalled && failedControl.actionTitleKey == "安装" &&
                  PrivacyRowStatus.helper(failedControl).tone == .yellow &&
                  console.helperAdminFailure?.feedback == .failed(.install, code: 1),
                  "failed install under denied permissions keeps yellow install and queues failure feedback")
            bridge.stop()
        }
        do {
            let denied = RuntimePermissionState(accessibility: false, inputMonitoring: false)
            let fixture = HelperFixture(status: .current(version: HIDHelperConstants.helperVersion), expectedVersion: HIDHelperConstants.helperVersion)
            fixture.holdAdmin = true
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            let console = ConsoleViewModel()
            console.helperInstallationStatus = .current(version: HIDHelperConstants.helperVersion)
            console.chromecastCapture = .waiting
            var policy = PermissionRuntimePolicy()
            var progress: [Bool] = []
            bridge.onAdminActionInProgressChanged = { inProgress in
                progress.append(inProgress)
                console.helperAdminActionInProgress = inProgress
                if !inProgress {
                    console.applyHelperState(capture: bridge.captureState,
                                             installation: bridge.helperInstallationStatus)
                }
            }
            func tick(now: TimeInterval) -> PermissionRuntimePolicy.Action {
                let action = policy.reconcile(denied, providerRunning: bridge.isRunning,
                                              helperAdminActionInProgress: bridge.isAdminActionInProgressForTesting,
                                              now: now)
                if action == .stop { bridge.stop() }
                return action
            }
            _ = tick(now: 0)
            bridge.startForTesting()
            bridge.performAdminActionForTesting(.uninstall)
            check(tick(now: 1) == .none && bridge.isAdminActionInProgressForTesting &&
                  progress == [true] && fixture.adminActions == [.uninstall],
                  "denied-permission tick keeps pending uninstall authorization alive")
            fixture.status = .notInstalled
            fixture.finishPendingAdmin(.success)
            let uninstallControl = HelperControlState.resolve(capture: console.chromecastCapture,
                                                               installation: console.helperInstallationStatus)
            check(progress == [true, false] &&
                  logs().contains("[CAST-HID] helper admin completed action=uninstall") &&
                  console.helperInstallationStatus == .notInstalled &&
                  console.chromecastCapture == .openFailed(.helperNotInstalled) &&
                  uninstallControl == .notInstalled && uninstallControl.actionTitleKey == "安装" &&
                  PrivacyRowStatus.helper(uninstallControl).tone == .yellow &&
                  HelperFooterIssue.resolve(capture: console.chromecastCapture,
                                            installation: console.helperInstallationStatus) == .notInstalled,
                  "uninstall success under denied permissions immediately shows yellow install and needs-install footer")
            bridge.stop()
        }
        do {
            let denied = RuntimePermissionState(accessibility: false, inputMonitoring: false)
            let fixture = HelperFixture(
                status: .current(version: HIDHelperConstants.helperVersion), expectedVersion: HIDHelperConstants.helperVersion,
                handshakeResult: .failure(.unavailable)
            )
            fixture.holdAdmin = true
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            let console = ConsoleViewModel()
            console.helperInstallationStatus = .current(version: HIDHelperConstants.helperVersion)
            console.chromecastCapture = .openFailed(.helperUnavailable)
            var policy = PermissionRuntimePolicy()
            var progress: [Bool] = []
            bridge.onAdminActionInProgressChanged = { inProgress in
                progress.append(inProgress)
                console.helperAdminActionInProgress = inProgress
                if !inProgress {
                    console.applyHelperState(capture: bridge.captureState,
                                             installation: bridge.helperInstallationStatus)
                }
            }
            func tick(now: TimeInterval) -> PermissionRuntimePolicy.Action {
                let action = policy.reconcile(denied, providerRunning: bridge.isRunning,
                                              helperAdminActionInProgress: bridge.isAdminActionInProgressForTesting,
                                              now: now)
                if action == .stop { bridge.stop() }
                return action
            }
            _ = tick(now: 0)
            bridge.startForTesting()
            bridge.repairHelperForTesting()
            check(tick(now: 1) == .none && bridge.isAdminActionInProgressForTesting &&
                  progress == [true] && fixture.adminActions == [.install],
                  "denied-permission tick keeps pending repair authorization alive")
            fixture.status = .current(version: HIDHelperConstants.helperVersion)
            fixture.finishPendingAdmin(.success)
            let repairControl = HelperControlState.resolve(capture: console.chromecastCapture,
                                                            installation: console.helperInstallationStatus)
            check(progress == [true, false] &&
                  logs().contains("[CAST-HID] helper admin completed action=install") &&
                  console.helperInstallationStatus == .current(version: HIDHelperConstants.helperVersion) &&
                  console.chromecastCapture == .waiting &&
                  repairControl == .installed && repairControl.actionTitleKey == "卸载" &&
                  PrivacyRowStatus.helper(repairControl).tone == .green,
                  "repair success under denied permissions immediately shows installed/green/uninstall")
            bridge.stop()
        }
        do {
            let denied = RuntimePermissionState(accessibility: false, inputMonitoring: false)
            let fixture = HelperFixture(status: .outdated(installed: "12509", expected: HIDHelperConstants.helperVersion),
                                        expectedVersion: HIDHelperConstants.helperVersion)
            fixture.holdAdmin = true
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            let console = ConsoleViewModel()
            console.helperInstallationStatus = .outdated(installed: "12509", expected: HIDHelperConstants.helperVersion)
            console.chromecastCapture = .openFailed(.helperNeedsUpdate)
            var policy = PermissionRuntimePolicy()
            var progress: [Bool] = []
            bridge.onAdminActionInProgressChanged = { inProgress in
                progress.append(inProgress)
                console.helperAdminActionInProgress = inProgress
                if !inProgress {
                    console.applyHelperState(capture: bridge.captureState,
                                             installation: bridge.helperInstallationStatus)
                }
            }
            func tick(now: TimeInterval) -> PermissionRuntimePolicy.Action {
                let action = policy.reconcile(denied, providerRunning: bridge.isRunning,
                                              helperAdminActionInProgress: bridge.isAdminActionInProgressForTesting,
                                              now: now)
                if action == .stop { bridge.stop() }
                return action
            }
            _ = tick(now: 0)
            bridge.performAdminActionForTesting(.update)
            check(tick(now: 1) == .none && bridge.isAdminActionInProgressForTesting &&
                  progress == [true] && fixture.adminActions == [.update],
                  "denied-permission tick keeps pending update authorization alive")
            fixture.status = .current(version: HIDHelperConstants.helperVersion)
            fixture.finishPendingAdmin(.success)
            let updateControl = HelperControlState.resolve(capture: console.chromecastCapture,
                                                            installation: console.helperInstallationStatus)
            check(progress == [true, false] &&
                  logs().contains("[CAST-HID] helper admin completed action=update") &&
                  console.helperInstallationStatus == .current(version: HIDHelperConstants.helperVersion) &&
                  console.chromecastCapture == .waiting &&
                  updateControl == .installed && updateControl.actionTitleKey == "卸载" &&
                  PrivacyRowStatus.helper(updateControl).tone == .green,
                  "update success under denied permissions immediately shows installed/green/uninstall")
            bridge.stop()
        }

        // Controlled-clock post-update health tests. The app retry budget must
        // cover the 15s watchdog timeout (+grace) so a rapidly crashing new
        // helper is never exhausted into permanent manual repair before the
        // watchdog restores the old helper.
        do {
            // Rapid crash: new helper unavailable every attempt for >15s, then
            // watchdog-restored old helper answers at ~16.3s.
            let fixture = HelperFixture(status: .outdated(installed: protectedOld, expected: futureTarget), expectedVersion: futureTarget)
            let old = Result<HIDHelperHandshake, HIDHelperClientFailure>.success(HIDHelperHandshake(
                helperProtocolVersion: HIDHelperConstants.protocolVersion, helperVersion: protectedOld
            ))
            fixture.client.handshakeResults = [old]
                + Array(repeating: .failure(.unavailable), count: 16) + [old]
            fixture.updateCandidate = HIDHelperUpdateCandidate(version: futureTarget, data: Data(repeating: 0xAA, count: 4096))
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            let startTime = fixture.nowValue
            bridge.startForTesting()
            fixture.advance(by: 0.3)
            fixture.advance(by: 14.9)
            check(!bridge.manualRepairRequiredForTesting && !bridge.updateDeferredForTesting,
                  "rapid post-update crash before watchdog timeout does not enter manual repair")
            fixture.advance(by: 1.1)
            check(fixture.client.updateCandidates.count == 1 && fixture.adminActions.isEmpty &&
                  bridge.isRunning && bridge.updateDeferredForTesting &&
                  !bridge.manualRepairRequiredForTesting &&
                  fixture.nowValue - startTime >= HIDHelperUpdateTiming.healthConfirmationTimeout &&
                  logs().contains("[CAST-HID] helper update deferred mode=root-helper"),
                  "rapid post-update crash reconnects watchdog-restored old helper after >15s without update loop")
            bridge.stop()
        }
        do {
            // Slow start/recovery beyond the watchdog timeout but inside the
            // grace window: old helper becomes reachable at ~19.3s.
            let fixture = HelperFixture(status: .outdated(installed: protectedOld, expected: futureTarget), expectedVersion: futureTarget)
            let old = Result<HIDHelperHandshake, HIDHelperClientFailure>.success(HIDHelperHandshake(
                helperProtocolVersion: HIDHelperConstants.protocolVersion, helperVersion: protectedOld
            ))
            fixture.client.handshakeResults = [old]
                + Array(repeating: .failure(.unavailable), count: 19) + [old]
            fixture.updateCandidate = HIDHelperUpdateCandidate(version: futureTarget, data: Data(repeating: 0xAC, count: 2048))
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            let startTime = fixture.nowValue
            bridge.startForTesting()
            fixture.advance(by: 0.3 + 18.9)
            check(!bridge.manualRepairRequiredForTesting && !bridge.updateDeferredForTesting,
                  "slow post-update recovery stays in watchdog-covered retry window")
            fixture.advance(by: 1.1)
            check(bridge.isRunning && bridge.updateDeferredForTesting &&
                  !bridge.manualRepairRequiredForTesting &&
                  fixture.nowValue - startTime > HIDHelperUpdateTiming.healthConfirmationTimeout &&
                  logs().contains("[CAST-HID] helper update deferred mode=root-helper"),
                  "slow-start candidate recovery reconnects old helper inside grace window")
            bridge.stop()
        }
        do {
            // Sustained failure beyond the full watchdog+grace window enters
            // manual repair once, stops retrying/log-spamming, and the repair
            // entry still forces a reinstall and clears manual repair.
            let fixture = HelperFixture(status: .outdated(installed: protectedOld, expected: futureTarget), expectedVersion: futureTarget)
            let old = Result<HIDHelperHandshake, HIDHelperClientFailure>.success(HIDHelperHandshake(
                helperProtocolVersion: HIDHelperConstants.protocolVersion, helperVersion: protectedOld
            ))
            fixture.client.handshakeResults = [old] + Array(repeating: .failure(.unavailable), count: 80)
            fixture.updateCandidate = HIDHelperUpdateCandidate(version: futureTarget, data: Data(repeating: 0xAB, count: 1024))
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            bridge.startForTesting()
            fixture.advance(by: 60)
            let handshakesAfterFailure = fixture.client.handshakeCalls
            let logCountAtTimeout = logs().count
            check(fixture.adminActions.isEmpty &&
                  bridge.captureState == .openFailed(.helperUnavailable) &&
                  bridge.manualRepairRequiredForTesting &&
                  logs().filter { $0.contains("helper update failed reason=healthTimeout") }.count == 1 &&
                  logs().filter { $0.contains("helper update health retry") }.count <= 6,
                  "sustained post-update failure enters repairable state once without log spam")
            fixture.advance(by: 60)
            check(fixture.client.handshakeCalls == handshakesAfterFailure &&
                  logs().count == logCountAtTimeout &&
                  bridge.manualRepairRequiredForTesting,
                  "manual repair state stops automatic retries instead of looping")
            fixture.status = .current(version: futureTarget)
            fixture.client.handshakeResults = [.success(HIDHelperHandshake(
                helperProtocolVersion: HIDHelperConstants.protocolVersion, helperVersion: futureTarget
            ))]
            bridge.repairHelperForTesting()
            fixture.advance(by: 0.3)
            check(fixture.adminActions == [.install] && bridge.isRunning &&
                  !bridge.manualRepairRequiredForTesting &&
                  bridge.captureState == .waiting,
                  "repair entry after health timeout forces reinstall and clears manual repair")
            bridge.stop()
        }

        // Candidate hash mismatches are rejected before any self-update XPC.
        do {
            let fixture = HelperFixture(status: .outdated(installed: protectedOld, expected: futureTarget), expectedVersion: futureTarget,
                                        handshakeResult: .success(HIDHelperHandshake(
                                            helperProtocolVersion: HIDHelperConstants.protocolVersion,
                                            helperVersion: protectedOld
                                        )))
            fixture.updateCandidate = HIDHelperUpdateCandidate(
                version: futureTarget, data: Data(repeating: 0xDD, count: 512),
                sha256: String(repeating: "0", count: 64)
            )
            fixture.adminOutcome = .cancelled
            let (bridge, logs) = makeBridgeWithLogs(helper: fixture)
            bridge.startForTesting()
            check(fixture.client.updateCandidates.isEmpty && fixture.adminActions == [.update] &&
                  bridge.captureState == .openFailed(.helperNeedsUpdate) &&
                  logs().contains("[CAST-HID] helper self-update unavailable reason=candidate mode=root-helper"),
                  "declared candidate hash mismatch is rejected before self-update")
            bridge.stop()
        }

        // Automatic retry backoff gates transport failures instead of retrying
        // on every safety-timer tick.
        do {
            let fixture = HelperFixture(status: .current(version: "12509"), expectedVersion: "12509")
            fixture.client.startResults = [.failure(.rejected(.managerExclusiveAccess)), .success(())]
            let (bridge, _) = makeBridgeWithLogs(helper: fixture)
            bridge.startForTesting()
            let handshakesAfterFailure = fixture.client.handshakeCalls
            bridge.startForTesting()
            check(fixture.client.handshakeCalls == handshakesAfterFailure &&
                  bridge.captureState == .openFailed(.exclusiveAccess),
                  "automatic retry is suppressed during backoff window")
            fixture.nowValue += 6
            bridge.startForTesting()
            check(fixture.client.handshakeCalls == handshakesAfterFailure + 1 && bridge.isRunning,
                  "automatic retry resumes after backoff and recovers")
            bridge.stop()
        }

        FileHandle.standardOutput.write(Data(
            "[HID-PRIVILEGE] \(checks - failures)/\(checks); injected helper seams only, no direct IOKit open, real XPC, admin prompt, installed files or permissions\n".utf8))
        return failures == 0
    }
}
#endif
