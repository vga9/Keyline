#if DEBUG
import AppKit
import KeylineHIDHelperInstall
import SwiftUI

/// Native window contract only; does not reproduce TCC or WindowServer placement.
@MainActor enum WorkspaceWindowSelfTest {
    private static func settle(_ seconds: TimeInterval = 0.2) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    static func run() -> Bool {
        _ = NSApplication.shared
        var checks = 0, failures = 0
        func check(_ passed: Bool, _ label: String) {
            checks += 1
            if !passed {
                failures += 1
                FileHandle.standardError.write(Data("[WORKSPACE-WINDOW] FAIL \(label)\n".utf8))
            }
        }
        let loginEvent = NSAppleEventDescriptor(eventClass: kCoreEventClass, eventID: kAEOpenApplication,
            targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        loginEvent.setParam(NSAppleEventDescriptor(enumCode: keyAELaunchedAsLogInItem), forKeyword: keyAEPropData)
        check(!LaunchPresentation.showsMainWindow(event: loginEvent), "system login event starts silently")
        check(LaunchPresentation.showsMainWindow(event: nil), "manual launch remains visible without login event")
        let normalEvent = NSAppleEventDescriptor(eventClass: kCoreEventClass, eventID: kAEOpenApplication,
            targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        check(LaunchPresentation.showsMainWindow(event: normalEvent), "ordinary open event is not a login")
        let suite = "local.keyline.window-contract.\(UUID())"
        guard let defaults = UserDefaults(suiteName: suite) else { return false }
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RemoteSchemeStore(defaults: defaults, preferenceDomain: suite)
        let previousPolicy = NSApp.activationPolicy()
        defer { NSApp.setActivationPolicy(previousPolicy) }
        defaults.set(true, forKey: "keyline.showMenuBar")
        let controller = DebugWindowController(store: store, presentationDefaults: defaults)
        guard let window = controller.window else { return false }
        controller.prepareForBackgroundLaunch()
        check(!window.isVisible && NSApp.activationPolicy() == .accessory, "login preparation neither shows window nor leaves Dock with menu enabled")
        controller.show()

        window.alphaValue = 0
        defer { window.close() }
        check(window.collectionBehavior == [.primary], "explicit main window, no all-Space or utility behavior")
        check(window.level == .normal, "not always on top")
        check(!window.hidesOnDeactivate && !window.isReleasedWhenClosed, "retained normal lifetime across deactivation")
        check(window.parent == nil && window.attachedSheet == nil, "not attached to a permission window")
        controller.refreshPresentationPolicy()
        check(NSApp.activationPolicy() == .regular, "open workbench uses ordinary application lifecycle")
        window.order(.above, relativeTo: 0)
        // Preference/language refresh and deactivation must not demote an open window.
        for menuVisible in [false, true] {
            defaults.set(menuVisible, forKey: "keyline.showMenuBar")
            controller.observeWindowActivity(.inactive)
            controller.refreshPresentationPolicy()
            check(NSApp.activationPolicy() == .regular, "open workbench keeps Dock regardless of menu preference")
        }
        for kind in PermissionKind.allCases {
            let id = UUID()
            PermissionPresentation.announce(.request(kind, id: id))
            PermissionPresentation.announce(.returned(kind, true, id: id))
            PermissionPresentation.announce(.settings(kind))
            check(window.isVisible && NSApp.activationPolicy() == .regular,
                  "permission notifications neither close nor demote the workbench")
        }
        window.performClose(nil)
        check(!window.isVisible, "user close still works")
        check(NSApp.activationPolicy() == .accessory, "explicit close leaves menu-bar background operation")
        defaults.set(false, forKey: "keyline.showMenuBar")
        controller.refreshPresentationPolicy()
        check(NSApp.activationPolicy() == .regular, "hidden menu keeps Dock available even with window closed")
        defaults.set(true, forKey: "keyline.showMenuBar")
        controller.refreshPresentationPolicy()
        check(NSApp.activationPolicy() == .accessory, "restored menu permits background-only operation")
        for kind in PermissionKind.allCases {
            PermissionPresentation.announce(.returned(kind, true, id: UUID()))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        check(!window.isVisible && NSApp.activationPolicy() == .accessory,
              "late permission completion neither reopens nor activates a closed workbench")

        // Settings pages always show base status, never repeat the current
        // page's destination button, and keep the entry for another page.
        let priorLanguage = AppLanguage.previewLanguage
        defer { AppLanguage.previewLanguage = priorLanguage }
        for language in [AppLanguage.simplifiedChinese, .traditionalChinese, .english] {
            AppLanguage.previewLanguage = language
            let footerSuite = "local.keyline.window-settings-footer.\(UUID())"
            guard let footerDefaults = UserDefaults(suiteName: footerSuite) else {
                check(false, "settings footer fixture defaults")
                continue
            }
            defer { footerDefaults.removePersistentDomain(forName: footerSuite) }
            let footerStore = RemoteSchemeStore(defaults: footerDefaults, preferenceDomain: footerSuite)
            for page in [KeylineSettingsView.generalPage, KeylineSettingsView.privacyPage, KeylineSettingsView.devicesPage] {
                let console = ConsoleViewModel()
                console.accessibilityGranted = false
                console.inputMonitoringGranted = false
                console.bluetoothGranted = false
                console.chromecastCapture = .waiting
                console.helperInstallationStatus = .notInstalled
                let actions = NavigationActions()
                let recorder = PrivacyLayoutRecorder()
                let host = NSHostingView(rootView: RemoteWorkspaceView(
                    store: footerStore, console: console, showSettings: true, initialSettingsPage: page
                ).environment(\.navigationActions, actions)
                 .environment(\.privacyLayoutRecorder, recorder))
                let bounds = NSRect(x: 0, y: 0, width: 1060, height: 790)
                let fixtureWindow = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
                fixtureWindow.isReleasedWhenClosed = false
                fixtureWindow.contentView = host
                host.frame = bounds
                settle()
                host.layoutSubtreeIfNeeded()
                let frames = recorder.frames(in: host)
                check(actions.buttons["settings.page.\(page)"] != nil,
                      "settings page \(page) mounts for \(language.rawValue)")
                check(frames["footer.status"].map { $0.width > 0 && $0.height > 0 } == true &&
                      frames["footer.notice"] == nil,
                      "settings page \(page) shows base footer status without extra notice in \(language.rawValue)")
                if page == KeylineSettingsView.privacyPage {
                    check(actions.buttons["footer.destination.privacy"] == nil &&
                          frames["footer.destination"] == nil &&
                          actions.buttons["footer.destination.devices"] == nil,
                          "Privacy settings page \(page) suppresses duplicate current-page entry in \(language.rawValue)")
                } else {
                    check(actions.buttons["footer.destination.privacy"] != nil &&
                          frames["footer.destination"] != nil &&
                          actions.buttons["footer.destination.devices"] == nil,
                          "settings page \(page) keeps another-page destination entry in \(language.rawValue)")
                }
                fixtureWindow.close()
            }
            // A cross-page footer entry routes to the other settings page and
            // then disappears as that page becomes current.
            do {
                let console = ConsoleViewModel()
                console.accessibilityGranted = true
                console.inputMonitoringGranted = true
                console.bluetoothGranted = true
                console.helperInstallationStatus = .current(version: "12509")
                console.chromecastCapture = .waiting
                console.chromecastConnected = false
                console.bluetoothRadioState = .poweredOff
                let actions = NavigationActions()
                let host = NSHostingView(rootView: RemoteWorkspaceView(
                    store: footerStore, console: console, showSettings: true,
                    initialSettingsPage: KeylineSettingsView.privacyPage
                ).environment(\.navigationActions, actions))
                let bounds = NSRect(x: 0, y: 0, width: 1060, height: 790)
                let fixtureWindow = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
                fixtureWindow.isReleasedWhenClosed = false
                fixtureWindow.contentView = host
                host.frame = bounds
                settle()
                host.layoutSubtreeIfNeeded()
                check(actions.buttons["privacy.helperAction"] != nil &&
                      actions.buttons["footer.destination.devices"] != nil &&
                      actions.buttons["footer.destination.privacy"] == nil,
                      "Privacy page shows cross-page Devices & Audio entry for Bluetooth-off state in \(language.rawValue)")
                actions.buttons["footer.destination.devices"]?()
                settle()
                host.layoutSubtreeIfNeeded()
                check(actions.buttons["devices.bluetooth"] != nil &&
                      actions.buttons["privacy.helperAction"] == nil &&
                      actions.buttons["footer.destination.devices"] == nil,
                      "footer entry switches to Devices & Audio and drops its now-current button in \(language.rawValue)")
                console.helperInstallationStatus = .notInstalled
                console.chromecastCapture = .openFailed(.helperNotInstalled)
                settle()
                host.layoutSubtreeIfNeeded()
                check(actions.buttons["footer.destination.privacy"] != nil &&
                      actions.buttons["footer.destination.devices"] == nil,
                      "Devices page shows cross-page Permissions & Privacy entry for uninstalled helper in \(language.rawValue)")
                actions.buttons["footer.destination.privacy"]?()
                settle()
                host.layoutSubtreeIfNeeded()
                check(actions.buttons["privacy.helperAction"] != nil &&
                      actions.buttons["footer.destination.privacy"] == nil &&
                      actions.buttons["footer.destination.devices"] == nil,
                      "footer entry switches back to Permissions & Privacy and drops its now-current button in \(language.rawValue)")
                fixtureWindow.close()
            }
            // Admin authorization can briefly surface capture == .waiting while
            // permissions, helper and transport are otherwise healthy.
            for showSettings in [false, true] {
                let console = ConsoleViewModel()
                console.accessibilityGranted = true
                console.inputMonitoringGranted = true
                console.bluetoothGranted = true
                console.chromecastConnected = true
                console.chromecastBLEConnected = true
                console.hasSeenRemote = true
                console.helperInstallationStatus = .current(version: "12509")
                console.chromecastCapture = .waiting
                console.helperAdminActionInProgress = true
                let actions = NavigationActions()
                let recorder = PrivacyLayoutRecorder()
                let host = NSHostingView(rootView: RemoteWorkspaceView(
                    store: footerStore, console: console, showSettings: showSettings,
                    initialSettingsPage: KeylineSettingsView.devicesPage
                ).environment(\.navigationActions, actions)
                 .environment(\.privacyLayoutRecorder, recorder))
                let bounds = NSRect(x: 0, y: 0, width: 1060, height: 790)
                let fixtureWindow = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
                fixtureWindow.isReleasedWhenClosed = false
                fixtureWindow.contentView = host
                host.frame = bounds
                settle()
                host.layoutSubtreeIfNeeded()
                let frames = recorder.frames(in: host)
                check(frames["footer.status"] == nil && frames["footer.statusIcon"] == nil &&
                      frames["footer.destination"] == nil &&
                      actions.buttons["footer.destination.privacy"] == nil &&
                      actions.buttons["footer.destination.devices"] == nil &&
                      frames["footer.notice"] == nil,
                      "admin authorization waiting HID transition keeps footer blank silent (settings \(showSettings), \(language.rawValue))")
                fixtureWindow.close()
            }
        }

        // Opening settings without an explicit page defaults to General while
        // footer destinations and sidebar/menu re-entry still route explicitly.
        do {
            AppLanguage.previewLanguage = .simplifiedChinese
            let defaultSuite = "local.keyline.window-default-settings.\(UUID())"
            guard let defaultDefaults = UserDefaults(suiteName: defaultSuite) else {
                check(false, "default settings fixture defaults")
                return failures == 0
            }
            defer { defaultDefaults.removePersistentDomain(forName: defaultSuite) }
            let defaultStore = RemoteSchemeStore(defaults: defaultDefaults, preferenceDomain: defaultSuite)
            let console = ConsoleViewModel()
            console.accessibilityGranted = false
            console.inputMonitoringGranted = false
            console.bluetoothGranted = false
            console.helperInstallationStatus = .notInstalled
            console.chromecastCapture = .waiting
            let actions = NavigationActions()
            let host = NSHostingView(rootView: RemoteWorkspaceView(
                store: defaultStore, console: console, showSettings: true
            ).environment(\.navigationActions, actions))
            let bounds = NSRect(x: 0, y: 0, width: 1060, height: 790)
            let fixtureWindow = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            fixtureWindow.isReleasedWhenClosed = false
            fixtureWindow.contentView = host
            host.frame = bounds
            settle()
            host.layoutSubtreeIfNeeded()
            check(KeylineSettingsView.pageTitles == ["通用", "权限与隐私", "设备与音频"] &&
                  KeylineSettingsView.generalPage == 0 &&
                  KeylineSettingsView.privacyPage == 1 &&
                  KeylineSettingsView.devicesPage == 2,
                  "settings menu order is General, Permissions & Privacy, Devices & Audio")
            check(actions.buttons["settings.general"] != nil &&
                  actions.buttons["devices.privacy"] == nil &&
                  actions.buttons["privacy.helperAction"] == nil,
                  "settings default to the General page without an explicit initial page")
            // Footer destination from General still opens Permissions & Privacy.
            console.helperInstallationStatus = .notInstalled
            console.chromecastCapture = .openFailed(.helperNotInstalled)
            settle()
            host.layoutSubtreeIfNeeded()
            check(actions.buttons["footer.destination.privacy"] != nil &&
                  actions.buttons["footer.destination.devices"] == nil,
                  "General settings keeps the Permissions & Privacy footer destination")
            actions.buttons["footer.destination.privacy"]?()
            settle()
            host.layoutSubtreeIfNeeded()
            check(actions.buttons["privacy.helperAction"] != nil &&
                  actions.buttons["settings.general"] == nil,
                  "footer Permissions & Privacy entry opens the Privacy page")
            // Footer destination from Privacy still opens Devices & Audio.
            console.accessibilityGranted = true
            console.inputMonitoringGranted = true
            console.helperInstallationStatus = .current(version: "12509")
            console.chromecastCapture = .waiting
            console.bluetoothGranted = true
            console.chromecastConnected = false
            console.bluetoothRadioState = .poweredOff
            settle()
            host.layoutSubtreeIfNeeded()
            check(actions.buttons["footer.destination.devices"] != nil &&
                  actions.buttons["footer.destination.privacy"] == nil,
                  "Privacy settings keeps the Devices & Audio footer destination")
            actions.buttons["footer.destination.devices"]?()
            settle()
            host.layoutSubtreeIfNeeded()
            check(actions.buttons["devices.bluetooth"] != nil &&
                  actions.buttons["privacy.helperAction"] == nil,
                  "footer Devices & Audio entry opens the Devices page")
            // Sidebar Settings without an explicit target returns to General.
            actions.buttons["sidebar.settings"]?()
            settle()
            host.layoutSubtreeIfNeeded()
            check(actions.buttons["settings.general"] != nil &&
                  actions.buttons["devices.bluetooth"] == nil,
                  "sidebar Settings reopens the General page without an explicit target")
            // The menu-bar Settings notification also opens General.
            console.helperInstallationStatus = .notInstalled
            console.chromecastCapture = .openFailed(.helperNotInstalled)
            settle()
            host.layoutSubtreeIfNeeded()
            actions.buttons["settings.page.\(KeylineSettingsView.privacyPage)"]?()
            settle()
            host.layoutSubtreeIfNeeded()
            check(actions.buttons["privacy.helperAction"] != nil, "fixture reaches Privacy before menu notification")
            NotificationCenter.default.post(name: .keylineOpenSettings, object: nil)
            settle()
            host.layoutSubtreeIfNeeded()
            check(actions.buttons["settings.general"] != nil &&
                  actions.buttons["privacy.helperAction"] == nil,
                  "menu-bar Settings notification opens the General page")
            fixtureWindow.close()
        }

        // Uninstall state chain: helper state becomes not-installed and the
        // settings footer shows base status without a duplicate page entry or
        // any extra success notice.
        do {
            AppLanguage.previewLanguage = .simplifiedChinese
            let uninstallSuite = "local.keyline.window-uninstall-status.-\(UUID())"
            guard let uninstallDefaults = UserDefaults(suiteName: uninstallSuite) else {
                check(false, "uninstall status fixture defaults")
                return failures == 0
            }
            defer { uninstallDefaults.removePersistentDomain(forName: uninstallSuite) }
            let uninstallStore = RemoteSchemeStore(defaults: uninstallDefaults, preferenceDomain: uninstallSuite)
            let console = ConsoleViewModel()
            console.accessibilityGranted = true
            console.inputMonitoringGranted = true
            console.bluetoothGranted = true
            console.chromecastConnected = true
            console.chromecastBLEConnected = true
            console.hasSeenRemote = true
            console.helperInstallationStatus = .current(version: "12509")
            console.chromecastCapture = .captured
            var installedActions: [HIDHelperInstallAction] = []
            console.onInstallHIDHelper = { installedActions.append($0) }
            let actions = NavigationActions()
            let recorder = PrivacyLayoutRecorder()
            let host = NSHostingView(rootView: RemoteWorkspaceView(
                store: uninstallStore, console: console, showSettings: true,
                initialSettingsPage: KeylineSettingsView.privacyPage
            ).environment(\.navigationActions, actions)
             .environment(\.privacyLayoutRecorder, recorder))
            let bounds = NSRect(x: 0, y: 0, width: 1060, height: 790)
            let fixtureWindow = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            fixtureWindow.isReleasedWhenClosed = false
            fixtureWindow.contentView = host
            host.frame = bounds
            settle()
            host.layoutSubtreeIfNeeded()
            check(actions.buttons["privacy.helperAction"] != nil,
                  "privacy page mounts helper action before uninstall")

            // This is the exact bridge state after admin uninstall success.
            console.helperInstallationStatus = .notInstalled
            console.chromecastCapture = .openFailed(.helperNotInstalled)
            console.helperAdminActionInProgress = false
            settle(0.25)
            host.layoutSubtreeIfNeeded()
            let frames = recorder.frames(in: host)
            let control = HelperControlState.resolve(capture: console.chromecastCapture,
                                                     installation: console.helperInstallationStatus)
            let rowStatus = PrivacyRowStatus.helper(control)
            let footerState = WorkspaceFooterState.resolve(
                capture: console.keyboardCaptureStatus(for: .chromecast),
                helper: console.helperFooterIssue,
                bluetoothGranted: console.bluetoothGranted,
                transportConnected: console.chromecastConnected,
                bleConnected: console.chromecastBLEConnected,
                bluetoothRadio: console.bluetoothRadioState,
                hasSeenRemote: console.hasSeenRemote,
                editingKeyline: false,
                audioIssue: console.audioIssue,
                hasMapping: true
            )
            check(control == .notInstalled && control.actionTitleKey == "安装" &&
                  rowStatus.tone == .yellow && rowStatus.accessibilityKey == "未安装",
                  "uninstall success immediately maps the settings helper row to yellow Install")
            check(footerState == .helperIssue(.notInstalled) &&
                  footerState.title == "需要安装按键助手" &&
                  footerState.destination == .privacy,
                  "uninstall success resolves the workspace footer to install helper with Permissions & Privacy")
            check(frames["footer.status"].map { $0.width > 0 && $0.height > 0 } == true &&
                  frames["footer.notice"] == nil,
                  "uninstall success shows persistent base footer status without an extra notice")
            check(actions.buttons["footer.destination.privacy"] == nil &&
                  actions.buttons["footer.destination.devices"] == nil,
                  "uninstall status on Privacy page suppresses the duplicate current-page entry")
            if let action = actions.buttons["privacy.helperAction"] {
                action()
                settle(0.15)
            }
            check(installedActions == [.install],
                  "helper row after uninstall immediately routes its Install button to install")
            console.reportHelperAdminFailure(.failed(.uninstall, code: 7))
            settle(0.25)
            host.layoutSubtreeIfNeeded()
            check(actions.buttons["workspace.errorModal.dismiss"] != nil,
                  "admin failure modal queue still works after uninstall base-status update")
            actions.buttons["workspace.errorModal.dismiss"]?()
            settle(0.15)
            console.onInstallHIDHelper = nil
            fixtureWindow.close()
        }

        // Genuine helper administrator failures use the always-mounted workspace
        // error channel; identical failures still re-prompt after consumption.
        AppLanguage.previewLanguage = .simplifiedChinese
        do {
            let feedbackSuite = "local.keyline.window-admin-feedback.\(UUID())"
            guard let feedbackDefaults = UserDefaults(suiteName: feedbackSuite) else {
                check(false, "admin feedback fixture defaults")
                return failures == 0
            }
            defer { feedbackDefaults.removePersistentDomain(forName: feedbackSuite) }
            let feedbackStore = RemoteSchemeStore(defaults: feedbackDefaults, preferenceDomain: feedbackSuite)
            let console = ConsoleViewModel()
            let actions = NavigationActions()
            let host = NSHostingView(rootView: RemoteWorkspaceView(
                store: feedbackStore, console: console, showSettings: false
            ).environment(\.navigationActions, actions))
            let bounds = NSRect(x: 0, y: 0, width: 1060, height: 790)
            let fixtureWindow = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            fixtureWindow.isReleasedWhenClosed = false
            fixtureWindow.contentView = host
            host.frame = bounds
            settle()
            console.reportHelperAdminFailure(.failed(.update, code: 7))
            settle(0.25)
            host.layoutSubtreeIfNeeded()
            check(actions.buttons["workspace.errorModal.dismiss"] != nil,
                  "admin failure feedback appears while the settings page is closed")
            actions.buttons["workspace.errorModal.dismiss"]?()
            settle(0.25)
            host.layoutSubtreeIfNeeded()
            check(actions.buttons["workspace.errorModal.dismiss"] == nil && console.helperAdminFailure == nil,
                  "admin failure feedback is consumed once and cleared")
            console.reportHelperAdminFailure(.failed(.update, code: 7))
            settle(0.25)
            host.layoutSubtreeIfNeeded()
            check(actions.buttons["workspace.errorModal.dismiss"] != nil,
                  "identical admin failure prompts again after the previous notice was consumed")
            actions.buttons["workspace.errorModal.dismiss"]?()
            settle(0.15)
            fixtureWindow.close()
        }
        do {
            let pendingSuite = "local.keyline.window-admin-pending.\(UUID())"
            guard let pendingDefaults = UserDefaults(suiteName: pendingSuite) else {
                check(false, "pending feedback fixture defaults")
                return failures == 0
            }
            defer { pendingDefaults.removePersistentDomain(forName: pendingSuite) }
            let pendingStore = RemoteSchemeStore(defaults: pendingDefaults, preferenceDomain: pendingSuite)
            let console = ConsoleViewModel()
            console.reportHelperAdminFailure(.failed(.update, code: 7))
            let actions = NavigationActions()
            let host = NSHostingView(rootView: RemoteWorkspaceView(
                store: pendingStore, console: console, showSettings: true,
                initialSettingsPage: KeylineSettingsView.privacyPage
            ).environment(\.navigationActions, actions))
            let bounds = NSRect(x: 0, y: 0, width: 1060, height: 790)
            let fixtureWindow = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            fixtureWindow.isReleasedWhenClosed = false
            fixtureWindow.contentView = host
            host.frame = bounds
            settle(0.3)
            host.layoutSubtreeIfNeeded()
            check(actions.buttons["settings.page.\(KeylineSettingsView.privacyPage)"] != nil,
                  "Permissions & Privacy page opens after a settings-closed failure")
            check(actions.buttons["workspace.errorModal.dismiss"] != nil,
                  "failure reported with settings closed is shown after opening Permissions & Privacy")
            actions.buttons["workspace.errorModal.dismiss"]?()
            settle(0.15)
            fixtureWindow.close()
        }

        FileHandle.standardOutput.write(Data("[WORKSPACE-WINDOW] \(checks-failures)/\(checks); native contract, not physical permission acceptance\n".utf8))
        return failures == 0
    }
}
#endif
