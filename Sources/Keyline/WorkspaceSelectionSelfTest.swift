#if DEBUG
import AppKit
import KeylineHIDProtocol
import SwiftUI

/// Offline sidebar-selection regression and benchmark: real workbench view,
/// isolated preferences, missing-application schemes to exercise icon caching.
@MainActor
enum WorkspaceSelectionSelfTest {
    static func run() -> Bool {
        _ = NSApplication.shared
        var checks = 0, failures = 0
        func check(_ condition: @autoclosure () -> Bool, _ label: String) {
            checks += 1
            if !condition() {
                failures += 1
                FileHandle.standardError.write(Data("[SELECTION] FAIL \(label)\n".utf8))
            }
        }
        let priorLanguage = AppLanguage.previewLanguage
        AppLanguage.previewLanguage = .simplifiedChinese
        defer { AppLanguage.previewLanguage = priorLanguage }
        let suite = "local.keyline.selection-bench.\(UUID())"
        guard let defaults = UserDefaults(suiteName: suite) else { return false }
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RemoteSchemeStore(defaults: defaults, preferenceDomain: suite)
        guard let global = store.global?.id else {
            check(false, "selection fixture has a default scheme")
            return false
        }
        var ids = [global]
        for index in 0..<4 {
            if let id = store.create(name: "切换方案 \(index)",
                                     scope: .application(bundleIdentifier: "example.selection.missing\(index)",
                                                         name: "缺失应用 \(index)")) {
                ids.append(id)
            }
        }
        check(ids.count == 5, "selection fixture creates the default and 4 application schemes")
        let console = ConsoleViewModel()
        console.accessibilityGranted = true
        console.inputMonitoringGranted = true
        console.bluetoothGranted = true
        console.helperInstallationStatus = .current(version: HIDHelperConstants.helperVersion)
        console.chromecastCapture = .waiting
        console.chromecastConnected = true
        console.chromecastBLEConnected = true
        console.hasSeenRemote = true
        let actions = NavigationActions()
        let recorder = PrivacyLayoutRecorder()
        let host = NSHostingView(rootView: RemoteWorkspaceView(store: store, console: console)
            .environment(\.navigationActions, actions)
            .environment(\.privacyLayoutRecorder, recorder))
        let bounds = NSRect(x: 0, y: 0, width: 1060, height: 790)
        let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.frame = bounds
        defer { window.contentView = nil; window.close() }
        func settle(_ seconds: TimeInterval = 0.25) {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
            host.layoutSubtreeIfNeeded()
        }
        settle(0.5)
        let initialRevision = store.revision
        check(ids.allSatisfy { actions.buttons["sidebar.scheme.\($0.uuidString)"] != nil },
              "every sidebar scheme row exposes its selection action")
        check(recorder.attachedIDs(in: host).contains("workspace.schemeTitle.\(global.uuidString)"),
              "workbench starts on the enabled default scheme")
        let sequence = [ids[1], ids[2], global, ids[3], ids[4], ids[1], global, ids[2], ids[4], global, ids[3], ids[1]]
        var durations: [TimeInterval] = []
        var reachedAll = true
        for (index, target) in sequence.enumerated() {
            guard let open = actions.buttons["sidebar.scheme.\(target.uuidString)"] else {
                check(false, "sidebar selection action available at step \(index)")
                reachedAll = false
                continue
            }
            let start = CFAbsoluteTimeGetCurrent()
            open()
            var elapsed: TimeInterval?
            while CFAbsoluteTimeGetCurrent() - start < 2.0 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.001))
                host.layoutSubtreeIfNeeded()
                let attached = recorder.attachedIDs(in: host)
                if attached.contains("workspace.schemeTitle.\(target.uuidString)") {
                    elapsed = CFAbsoluteTimeGetCurrent() - start
                    break
                }
            }
            if let elapsed {
                durations.append(elapsed)
            } else {
                reachedAll = false
                FileHandle.standardError.write(Data("[SELECTION] FAIL step \(index) did not switch to \(target.uuidString)\n".utf8))
            }
        }
        check(reachedAll && durations.count == sequence.count,
              "every sidebar selection updates the workbench immediately")
        check(store.revision == initialRevision, "selecting schemes never mutates or rewrites the library")
        let sorted = durations.sorted()
        let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        let maximum = sorted.last ?? 0
        let first = durations.first ?? 0
        FileHandle.standardOutput.write(Data(String(
            format: "[SELECTION-BENCH] switches=%d firstMs=%.2f medianMs=%.2f maxMs=%.2f schemes=%d\n",
            sequence.count, first * 1000, median * 1000, maximum * 1000, ids.count
        ).utf8))
        check(median < 0.25 && maximum < 0.75,
              "sidebar selection stays responsive without perceptible stall")
        FileHandle.standardOutput.write(Data(
            "[SELECTION] \(checks - failures)/\(checks); isolated fixture, missing-app icon cache, no hardware\n".utf8))
        return failures == 0
    }
}
#endif
