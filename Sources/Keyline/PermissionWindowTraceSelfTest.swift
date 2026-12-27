#if DEBUG
import AppKit

/// Real transparent NSWindow operations; no app delegate, TCC, hardware or production stores.
@MainActor enum PermissionWindowTraceSelfTest {
    static func run() -> Bool {
        _ = NSApplication.shared
        var count = 0, failures = 0
        func check(_ value: @autoclosure () -> Bool, _ name: String) {
            count += 1
            if !value() { failures += 1; FileHandle.standardError.write(Data("[PW56-TEST] FAIL \(name)\n".utf8)) }
        }
        var now: TimeInterval = 10
        var messages: [String] = []
        let trace = PermissionWindowTrace(clock: { now }, sink: { messages.append($0) }, isEnabled: { true })
        let window = PermissionDiagnosticWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.hidesOnDeactivate = false; window.alphaValue = 0
        defer { window.recordOperation = nil; window.close() }
        window.recordOperation = { event in trace.record(event, window: window, origin: true) }
        trace.record(.inactive, window: window)
        check(messages.isEmpty, "no logging outside a bounded diagnostic session")
        trace.begin(window: window)
        check(messages.last?.contains("kind=window") == true, "manual reopen can diagnose without resetting TCC")
        window.order(.above, relativeTo: 0)
        check(window.isVisible, "ordering in is forwarded")
        check(messages.contains { $0.contains("event=orderBefore") } && messages.contains { $0.contains("event=orderAfter") },
              "actual native ordering is observed before and after")
        window.orderOut(nil)
        check(!window.isVisible, "order out is forwarded")
        check(messages.contains { $0.contains("event=orderOutBefore") } && messages.contains { $0.contains("event=orderOutAfter") },
              "actual native orderOut is observed")
        window.order(.above, relativeTo: 0)
        window.performClose(nil)
        check(!window.isVisible, "native performClose still closes the window")
        check(messages.contains { $0.contains("event=performCloseBefore") } && messages.contains { $0.contains("event=performCloseAfter") },
              "performClose route is distinguishable")
        window.order(.above, relativeTo: 0)
        window.close()
        check(!window.isVisible && messages.contains { $0.contains("event=closeAfter") && $0.contains("visible=false") },
              "direct close is observed with its resulting visibility")
        trace.activity(.request(.bluetooth), window: window)
        trace.activity(.returned(.microphone, true), window: window)
        check(messages.last?.contains("event=permissionReturned kind=microphone") == true,
              "an overlapping microphone result retains its actual permission identity")
        for permission in PermissionKind.allCases {
            trace.activity(.request(permission), window: window)
            check(messages.last?.contains("kind=\(permission.rawValue)") == true, "each permission can open its own trace")
        }
        trace.activity(.settings(.microphone), window: window)
        check(messages.last?.contains("event=settingsRequested") == true, "settings intent does not claim successful opening")
        now += 120
        let expired = messages.count
        trace.record(.hidden, window: window, origin: true)
        check(!trace.collecting && messages.count == expired, "deadline stops collection including stacks")
        let completionID = UUID()
        trace.activity(.request(.microphone, id: completionID), window: window)
        check(trace.pendingNativeRequestID(for: .microphone) == completionID && trace.pendingNativeRequestID(for: .bluetooth) == nil,
              "native identity lookup is diagnostics-only and permission-scoped")
        now += 157
        trace.activity(.returned(.microphone, true, id: UUID()), window: window)
        check(!trace.collecting, "unknown completion ID cannot restart tracing")
        trace.activity(.returned(.bluetooth, true, id: completionID), window: window)
        check(!trace.collecting, "wrong permission cannot consume native trace completion")
        trace.activity(.returned(.microphone, true, id: completionID), window: window)
        check(trace.collecting && messages.last?.contains("event=permissionReturned kind=microphone") == true,
              "correlated native completion resumes bounded evidence after a long consent wait")
        check(trace.pendingNativeRequestID(for: .microphone) == nil, "diagnostic completion identity is consumed once")
        now += 120
        trace.activity(.returned(.microphone, true, id: completionID), window: window)
        check(!trace.collecting, "duplicate completion cannot restart tracing a second time")
        let beforeUncorrelated = messages.count
        trace.activity(.returned(.microphone, true), window: window)
        check(!trace.collecting && messages.count == beforeUncorrelated,
              "uncorrelated results do not restart expired collection")
        let bluetoothID = UUID()
        trace.activity(.request(.bluetooth, id: bluetoothID), window: window)
        now += 157
        trace.resumeForNativeCompletion(kind: .bluetooth, id: bluetoothID, window: window)
        check(trace.collecting && messages.last?.contains("kind=bluetooth") == true,
              "Bluetooth terminal observation can resume its expired evidence")
        let supersedingID = UUID()
        trace.activity(.request(.microphone, id: supersedingID), window: window)
        now += 157
        trace.activity(.returned(.bluetooth, true, id: bluetoothID), window: window)
        check(!trace.collecting, "superseded native result cannot restart collection")
        trace.activity(.returned(.microphone, true, id: supersedingID), window: window)
        check(trace.collecting, "superseded result does not consume current completion eligibility")
        trace.activity(.request(.microphone, id: supersedingID), window: window)
        trace.activity(.settings(.microphone), window: window)
        now += 157
        trace.activity(.returned(.microphone, true, id: supersedingID), window: window)
        check(!trace.collecting, "Settings clears native restart eligibility")
        var forbiddenMessages = 0
        let disabled = PermissionWindowTrace(clock: { now }, sink: { _ in forbiddenMessages += 1 }, isEnabled: { false })
        disabled.activity(.request(.bluetooth, id: bluetoothID), window: window)
        disabled.resumeForNativeCompletion(kind: .bluetooth, id: bluetoothID, window: window)
        disabled.activity(.returned(.microphone, true, id: completionID), window: window)
        check(!disabled.collecting && forbiddenMessages == 0,
              "late native completion never bypasses diagnostic consent")
        trace.begin(window: window)
        let start = messages.count
        for _ in 0..<200 { trace.record(.occlusion, window: window) }
        check(messages.count - start == 95 && !trace.collecting, "session is capped at96 including begin")
        let source = PermissionWindowTrace.source([
            "0 Keyline 0xDEADBEEF /Users/private/SENTINEL unknown_fn",
            "1 AppKit 0x123 -[NSWindow performClose:] + 1",
            "2 PRIVATE_SENTINEL 0x456 /Users/private/access_token + 1",
            "3 SwiftUI 0x789 sendAction: + 1",
        ])
        check(source == "appkit+keyline+swiftui+performClose+sendAction", "call sources are allowlisted categories only")
        check(!source.contains("private") && !source.contains("0x") && !source.contains("SENTINEL"), "never emit raw symbol/path/address")
        check(PermissionWindowTrace.foreground("private.other.app") == .other &&
              PermissionWindowTrace.foreground("com.apple.systempreferences") == .systemSettings,
              "other app identities are collapsed")
        check(messages.allSatisfy { $0.contains("[DEBUG-PW56]") && !$0.contains("/Users/") }, "diagnostic tag and safe payload")
        FileHandle.standardOutput.write(Data("[PW56-TEST] \(count-failures)/\(count) passed; native operations observed, not a real permission-dialog reproduction\n".utf8))
        return failures == 0
    }
}
#endif
