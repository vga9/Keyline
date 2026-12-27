#if DEBUG
import Foundation
import IOKit.pwr_mgt

enum RemoteUserActivitySelfTest {
    static func run() -> Bool {
        let original = RemoteSchemeRuntime.userActivity
        defer { RemoteSchemeRuntime.userActivity = original }
        var calls = 0
        RemoteSchemeRuntime.userActivity = RemoteUserActivity { _ in
            calls += 1
            return kIOReturnSuccess
        }
        var checks = 0
        var failures = 0
        func check(_ expected: Int, _ label: String) {
            checks += 1
            if calls != expected { failures += 1; FileHandle.standardError.write(Data("[USER-ACTIVITY-TEST] FAIL \(label)\n".utf8)) }
        }
        RemoteSchemeRuntime.notify(remote: .chromecast, button: "*", down: false)
        RemoteSchemeRuntime.notify(remote: .chromecast, button: "*", down: true)
        check(0, "refresh is not physical input")
        for remote in SupportedRemoteID.allCases {
            let buttons = RemoteProfiles.buttons(for: remote)
            for button in buttons {
                let before = calls
                RemoteSchemeRuntime.notify(remote: remote, button: button.id, down: true)
                check(before + 1, "physical down without profile wakes")
                RemoteSchemeRuntime.notify(remote: remote, button: button.id, down: false)
                check(before + 1, "release does not wake")
            }
        }
        let before = calls
        RemoteSchemeRuntime.notify(remote: .chromecast, button: "not-a-button", down: true)
        check(before, "unknown report does not wake")
        FileHandle.standardError.write(Data("[USER-ACTIVITY-TEST] \(checks - failures)/\(checks); system display/screensaver response not verified\n".utf8))
        return failures == 0
    }
}
#endif
