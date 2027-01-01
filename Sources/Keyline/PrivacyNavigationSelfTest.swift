import KeylineHIDHelperInstall
import KeylineHIDProtocol
import SwiftUI

extension View {
    func navigationProbe(_ id: String) -> some View {
        #if DEBUG
        modifier(NavigationProbe(id: id))
        #else
        self
        #endif
    }
}

#if DEBUG
import AppKit

final class NavigationActions {
    var buttons: [String: () -> Void] = [:]
}

struct NavigationKey: EnvironmentKey {
    static let defaultValue: NavigationActions? = nil
}

extension EnvironmentValues {
    var navigationActions: NavigationActions? {
        get { self[NavigationKey.self] }
        set { self[NavigationKey.self] = newValue }
    }
}

// Trigger the rendered SwiftUI button without posting events to the user session.
private struct NavigationProbe: ViewModifier {
    @Environment(\.navigationActions) var actions
    let id: String
    func body(content: Content) -> some View {
        if let actions {
            content.buttonStyle(ProbeStyle(id: id, actions: actions))
        } else { content }
    }

    struct ProbeStyle: PrimitiveButtonStyle {
        let id: String
        let actions: NavigationActions
        func makeBody(configuration: Configuration) -> some View {
            Button(configuration)
                .onAppear { actions.buttons[id] = { configuration.trigger() } }
                .onDisappear { actions.buttons[id] = nil }
        }
    }
}

@MainActor
enum PrivacyNavigationSelfTest {
    @MainActor private final class Selection: ObservableObject {
        @Published var page = KeylineSettingsView.privacyPage
        @Published var error: String?
    }

    private struct Fixture: View {
        @ObservedObject var selection: Selection
        let console: ConsoleViewModel
        let model: KeylineUpdateCheck
        let layoutRecorder: PrivacyLayoutRecorder
        var body: some View {
            KeylineSettingsView(console: console, remote: .chromecast, page: $selection.page,
                                updateCheck: model, showError: { selection.error = $0 }, showDonation: {})
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.privacyLayoutRecorder, layoutRecorder)
        }
    }

    static func run(model: KeylineUpdateCheck, width: CGFloat, language: AppLanguage) async -> Bool {
        let selection = Selection()
        let console = ConsoleViewModel()
        let actions = NavigationActions()
        let layoutRecorder = PrivacyLayoutRecorder()
        let host = NSHostingView(rootView: Fixture(selection: selection, console: console, model: model,
                                                    layoutRecorder: layoutRecorder)
            .environment(\.navigationActions, actions))
        host.appearance = NSAppearance(named: language == .english ? .aqua : .darkAqua)
        let bounds = NSRect(x: 0, y: 0, width: width, height: 660)
        let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.frame = bounds
        defer { window.close() }
        let privacyRowIDs = [
            "privacy.helperAction", "privacy.permission.accessibility",
            "privacy.permission.inputMonitoring", "privacy.permission.bluetooth",
            "privacy.devicesAudio"
        ]
        func privacyRowsAligned(_ label: String) -> Bool {
            host.layoutSubtreeIfNeeded()
            let frames = layoutRecorder.frames(in: host)
            var buttonFrame: CGRect?
            var lightFrame: CGRect?
            var rowHeight: CGFloat?
            var symbolX: CGFloat?
            var titleX: CGFloat?
            var detailX: CGFloat?
            for id in privacyRowIDs {
                guard let row = frames["\(id).row"],
                      let light = frames["\(id).statusLight"],
                      let button = frames["\(id).button"],
                      let text = frames["\(id).label"],
                      let symbol = frames["\(id).symbol"],
                      let title = frames["\(id).title"],
                      let detail = frames["\(id).detail"],
                      let leadingText = frames["\(id).leadingText"] else {
                    print("FAIL missing privacy layout frame", language.rawValue, label, id)
                    return false
                }
                guard abs(button.width - PrivacyStatusActionButton.actionButtonWidth) < 0.5,
                      abs(button.height - PrivacyStatusActionButton.actionButtonHeight) < 0.5,
                      abs(light.width - PrivacyStatusActionButton.statusLightSlotWidth) < 0.5,
                      abs(light.height - PrivacyStatusActionButton.actionButtonHeight) < 0.5,
                      abs(button.minX - light.maxX - PrivacyStatusActionButton.statusToButtonSpacing) < 0.5,
                      text.minX >= button.minX + 4, text.maxX <= button.maxX - 4,
                      abs(text.midX - button.midX) < 0.75, abs(text.midY - button.midY) < 0.75,
                      abs(symbol.width - 24) < 0.5,
                      abs(symbol.midY - leadingText.midY) < 0.75,
                      abs(title.minX - detail.minX) < 0.5,
                      abs(title.minX - (symbol.maxX + 14)) < 0.75,
                      row.height > 0, row.height.isFinite else {
                    print("FAIL privacy row geometry", language.rawValue, label, id)
                    return false
                }
                if let buttonFrame, let lightFrame, let rowHeight, let symbolX, let titleX, let detailX {
                    guard abs(button.width - buttonFrame.width) < 0.5,
                          abs(button.height - buttonFrame.height) < 0.5,
                          abs(button.maxX - buttonFrame.maxX) < 0.5,
                          abs(light.minX - lightFrame.minX) < 0.5,
                          abs(light.width - lightFrame.width) < 0.5,
                          abs(row.height - rowHeight) < 0.75,
                          abs(symbol.minX - symbolX) < 0.5,
                          abs(title.minX - titleX) < 0.5,
                          abs(detail.minX - detailX) < 0.5 else {
                        print("FAIL privacy row alignment", language.rawValue, label, id)
                        return false
                    }
                } else {
                    buttonFrame = button
                    lightFrame = light
                    rowHeight = row.height
                    symbolX = symbol.minX
                    titleX = title.minX
                    detailX = detail.minX
                }
            }
            return true
        }
        var activities = 0
        let observer = NotificationCenter.default.publisher(for: PermissionPresentation.changed)
            .sink { _ in activities += 1 }
        defer { observer.cancel() }
        let initial = console.remoteInputEnabled
        guard KeylineSettingsView.pageTitles == ["通用", "权限与隐私", "设备与音频"],
              KeylineSettingsView.generalPage == 0,
              KeylineSettingsView.privacyPage == 1,
              KeylineSettingsView.devicesPage == 2 else {
            print("FAIL settings menu order", language.rawValue, KeylineSettingsView.pageTitles)
            return false
        }
        for (name, page, id) in [
            ("privacy", KeylineSettingsView.privacyPage, "privacy.devicesAudio"),
            ("devices", KeylineSettingsView.devicesPage, "settings.page.\(KeylineSettingsView.privacyPage)"),
            ("back", KeylineSettingsView.privacyPage, "")
        ] {
            try? await Task.sleep(for: .milliseconds(180))
            host.layoutSubtreeIfNeeded()
            guard selection.page == page, console.remoteInputEnabled == initial, activities == 0 else { return false }
            if name == "privacy" {
                guard privacyRowsAligned("initial") else { return false }
            }
            if let path = ProcessInfo.processInfo.environment["KEYLINE_UPDATE_LAYOUT_CAPTURE_DIR"] {
                guard let bitmap = host.bitmapImageRepForCachingDisplay(in: bounds) else { return false }
                host.cacheDisplay(in: bounds, to: bitmap)
                let file = URL(fileURLWithPath: path).appendingPathComponent("\(language.rawValue)-\(name).png")
                guard let data = bitmap.representation(using: .png, properties: [:]),
                      (try? data.write(to: file)) != nil else { return false }
            }
            if !id.isEmpty {
                guard let press = actions.buttons[id] else {
                    print("FAIL missing navigation action", id)
                    return false
                }
                press()
            }
            print("PASS privacy navigation", language.rawValue, name)
        }
        // Every settings tab routes to its own page index in menu order.
        for index in KeylineSettingsView.pageTitles.indices {
            selection.page = KeylineSettingsView.privacyPage
            try? await Task.sleep(for: .milliseconds(80))
            host.layoutSubtreeIfNeeded()
            guard let press = actions.buttons["settings.page.\(index)"] else {
                print("FAIL missing settings tab", language.rawValue, index)
                return false
            }
            press()
            try? await Task.sleep(for: .milliseconds(120))
            guard selection.page == index else {
                print("FAIL settings tab routing", language.rawValue, index, selection.page)
                return false
            }
        }
        var installedActions: [HIDHelperInstallAction] = []
        var repairCalls = 0
        console.onInstallHIDHelper = { installedActions.append($0) }
        console.onRepairHIDHelper = { repairCalls += 1 }
        selection.page = KeylineSettingsView.privacyPage
        let helperCases: [(HIDHelperInstallationStatus?, HIDCaptureState)] = [
            (.notInstalled, .waiting),
            (.current(version: "12509"), .waiting),
            (.incomplete, .waiting),
            (.outdated(installed: "12509", expected: HIDHelperConstants.helperVersion), .waiting)
        ]
        for (index, (installation, capture)) in helperCases.enumerated() {
            console.helperInstallationStatus = installation
            console.chromecastCapture = capture
            try? await Task.sleep(for: .milliseconds(120))
            host.layoutSubtreeIfNeeded()
            guard privacyRowsAligned("helper-\(index)") else { return false }
            let abnormal = installation == .incomplete ||
                { if case .outdated = installation { return true }; return false }()
            guard (actions.buttons["privacy.helperAction.secondaryAction"] != nil) == abnormal else {
                print("FAIL helper secondary uninstall visibility", language.rawValue, index,
                      abnormal, actions.buttons.keys.sorted(),
                      layoutRecorder.frames(in: host).keys.sorted())
                return false
            }
            if index == 2, let secondary = actions.buttons["privacy.helperAction.secondaryAction"] {
                secondary()
                try? await Task.sleep(for: .milliseconds(80))
            }
            guard let action = actions.buttons["privacy.helperAction"] else {
                print("FAIL helper action button", language.rawValue, index)
                return false
            }
            action()
        }
        try? await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
        guard installedActions == [.install, .uninstall, .uninstall, .update] && repairCalls == 1 else {
            print("FAIL helper action routing", language.rawValue, installedActions, repairCalls)
            return false
        }
        for kind in ["accessibility", "inputMonitoring", "bluetooth"] {
            guard actions.buttons["privacy.permission.\(kind)"] != nil else {
                print("FAIL missing privacy permission action", language.rawValue, kind)
                return false
            }
        }
        console.helperAdminActionInProgress = true
        try? await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
        guard privacyRowsAligned("admin-pending") else { return false }
        let actionsBeforePending = installedActions
        if let action = actions.buttons["privacy.helperAction"] { action() }
        try? await Task.sleep(for: .milliseconds(80))
        guard installedActions == actionsBeforePending && repairCalls == 1 else {
            print("FAIL helper action during admin authorization", language.rawValue, installedActions, repairCalls)
            return false
        }
        console.helperAdminActionInProgress = false
        console.onInstallHIDHelper = nil
        console.onRepairHIDHelper = nil
        selection.page = KeylineSettingsView.devicesPage
        console.bluetoothGranted = true
        console.chromecastConnected = true
        console.accessibilityGranted = true
        console.inputMonitoringGranted = true
        console.chromecastCapture = .openFailed(.helperNotInstalled)
        try? await Task.sleep(for: .milliseconds(180))
        host.layoutSubtreeIfNeeded()
        guard selection.page == KeylineSettingsView.devicesPage,
              let permissionButton = actions.buttons["devices.privacy"] else {
            print("FAIL device page permission button", language.rawValue)
            return false
        }
        permissionButton()
        try? await Task.sleep(for: .milliseconds(180))
        host.layoutSubtreeIfNeeded()
        guard selection.page == KeylineSettingsView.privacyPage else {
            print("FAIL device page permission switch", language.rawValue)
            return false
        }
        selection.page = KeylineSettingsView.devicesPage
        console.helperInstallationStatus = .current(version: "12509")
        console.bluetoothGranted = true
        console.chromecastConnected = false
        console.chromecastCapture = .waiting
        console.bluetoothRadioState = .poweredOff
        try? await Task.sleep(for: .milliseconds(180))
        host.layoutSubtreeIfNeeded()
        guard actions.buttons["devices.bluetooth"] != nil,
              actions.buttons["devices.privacy"] == nil else {
            print("FAIL device page bluetooth button", language.rawValue)
            return false
        }
        console.bluetoothRadioState = .poweredOn
        console.hasSeenRemote = false
        try? await Task.sleep(for: .milliseconds(180))
        host.layoutSubtreeIfNeeded()
        guard actions.buttons["devices.bluetooth"] != nil,
              actions.buttons["devices.privacy"] == nil else {
            print("FAIL device page no remote button", language.rawValue)
            return false
        }
        print("PASS device page action button", language.rawValue)
        return true
    }
}
#endif
