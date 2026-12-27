#if DEBUG
import AppKit
import SwiftUI

/// Offline native rendering only. No AppController, HID/BLE, audio, TCC prompts,
/// installed application changes, or writes to the production preferences domain.
@MainActor
enum RemoteWorkspacePreview {
    static func showInteractive() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        KeyboardCaptureNSView.permitsSystemTap = false
        let delegate = WorkspaceFixtureDelegate()
        app.delegate = delegate
        let root = NSMenu()
        let item = NSMenuItem(); root.addItem(item)
        let menu = NSMenu(); item.submenu = menu
        menu.addItem(withTitle: "Quit Fixture", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        app.mainMenu = root
        delegate.show()
        app.run()
        withExtendedLifetime(delegate) {}
    }
    static func render(to directory: URL) throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "local.keyline.native-render.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let priorLanguage = AppLanguage.previewLanguage
        let priorProvider = RemoteSchemeRuntime.foregroundBundleProvider
        AppLanguage.previewLanguage = .simplifiedChinese
        RemoteSchemeRuntime.foregroundBundleProvider = { "com.openai.codex" }
        defer { AppLanguage.previewLanguage = priorLanguage; RemoteSchemeRuntime.foregroundBundleProvider = priorProvider }
        let store = RemoteSchemeStore(defaults: defaults)
        _ = store.reset(store.global!.id)
        _ = store.update(store.global!.id) { $0.enabled = true }
        _ = store.reset(store.schemes.first { $0.preset == .codex }!.id)
        let model = ConsoleViewModel()
        model.status = "未连接"
        for (remote, settings, name) in [(SupportedRemoteID.chromecast, false, "native-google"),
                                         (.chromecast, true, "native-settings")] {
            let view = RemoteWorkspaceView(store: store, console: model, initialRemote: remote, showSettings: settings)
            try renderView(view, to: directory.appendingPathComponent("\(name).png"))
        }
        try renderView(RemoteWorkspaceView(store: store, console: model, showSettings: true),
                       to: directory.appendingPathComponent("native-settings-dark.png"), appearance: .dark)
        // Visual fixtures only: these states are not hardware acceptance evidence.
        for remote in SupportedRemoteID.allCases {
            let held: Set<String> = ["chromecast.03", "chromecast.voice", "chromecast.0C"]
            let view = HStack(spacing: 70) {
                RemoteArtworkView(remote: remote)
                RemoteArtworkView(remote: remote, pressedButtons: held)
            }.padding(80)
            try renderView(view, to: directory.appendingPathComponent("vector-\(remote.rawValue)-feedback.png"))
            try renderView(view, to: directory.appendingPathComponent("vector-\(remote.rawValue)-dark.png"), appearance: .dark)
        }
        try renderView(ShortcutChoicePicker(groups: ShortcutChoiceGroup.groups(), selected: .media(SystemMediaShortcut(key: .volumeUp)), onSelect: { _ in }, onClose: {}).frame(width: 230, height: 312),
                       to: directory.appendingPathComponent("native-bounded-key-choices.png"))
        var managementSizes: [[String: Any]] = []
        let installed = InstalledApplicationCatalog()
        for (index, page) in SchemeManagementPage.allCases.enumerated() {
            let view = SchemeManagementDialog(store: store, installed: installed, onClose: {}, page: .constant(page), renameSession: .constant(nil), onCreate: { _ in }, onImport: { _, _ in }, onSelect: { _ in }, onDelete: { _ in })
            let host = NSHostingView(rootView: view)
            let size = host.fittingSize
            guard abs(size.width - SchemeManagementPage.panelWidth) < 0.5,
                  abs(size.height - SchemeManagementPage.panelHeight) < 0.5 else {
                throw NSError(domain: "Keyline.ManagementLayout", code: 1, userInfo: [NSLocalizedDescriptionKey: "Management page resized: \(page.rawValue), \(size)"])
            }
            managementSizes.append(["page": page.rawValue, "width": size.width, "height": size.height])
            try renderView(view, to: directory.appendingPathComponent("native-scheme-management-\(index).png"))
        }
        try JSONSerialization.data(withJSONObject: managementSizes, options: [.prettyPrinted, .sortedKeys]).write(to: directory.appendingPathComponent("management-sizes.json"))
        try renderView(InstantDisclosure(title: "如何获取应用标识？", expanded: .constant(true)) {
            TerminalCommandBlock(command: NewRemoteSchemeView.identifierCommand).padding(.top, 8)
        }.padding(18).frame(width: 500),
                       to: directory.appendingPathComponent("native-identifier-command.png"))
        try renderView(DonationDialog(onClose: {}), to: directory.appendingPathComponent("native-donation.png"))
        try renderView(DonationDialog(onClose: {}), to: directory.appendingPathComponent("native-donation-dark.png"), appearance: .dark)
        try renderView(KeylineAboutDialog(onClose: {}), to: directory.appendingPathComponent("native-about.png"))
        for page in [KeylineSettingsView.generalPage, KeylineSettingsView.privacyPage, KeylineSettingsView.devicesPage] {
            try renderView(RemoteWorkspaceView(store: store, console: model, showSettings: true, initialSettingsPage: page), to: directory.appendingPathComponent("native-settings-\(page).png"))
        }
        model.remoteInputEnabled = true
        try renderView(RemoteWorkspaceView(store: store, console: model, showSettings: true), to: directory.appendingPathComponent("native-settings-audio-enabled.png"))
        model.remoteInputEnabled = false
        try renderView(RemoteWorkspaceView(store: store, console: model, initialEditingButton: "voice"),
                       to: directory.appendingPathComponent("native-binding-dialog.png"))
        try renderView(RemoteWorkspaceView(store: store, console: model, showCreation: true),
                       to: directory.appendingPathComponent("native-create-dialog.png"))
        try renderView(RemoteWorkspaceView(store: store, console: model, showDeviceChooser: true),
                       to: directory.appendingPathComponent("native-device-dialog.png"))
        try renderView(RemoteWorkspaceView(store: store, console: model, showImport: true),
                       to: directory.appendingPathComponent("native-import-dialog.png"))
        let codex = store.schemes.first { $0.preset == .codex }!.id
        var dimensions: [String: [Double]] = [:]
        for buttonID in ["03", "voice"] {
            let button = RemoteProfiles.buttons(for: .chromecast).first { $0.id == buttonID }!
            let original = store.scheme(codex)!.binding(buttonID, remote: .chromecast)
            let key = ShortcutRecordingSupport.make(keyCode: button.voiceControlled ? KeyboardModifier.leftOption.keyCode : 125, flags: [])
            let custom: SchemeBinding = .shortcut(key)
            var heights: [Double] = []
            for (state, binding) in [("custom", custom), ("inherit", SchemeBinding.inherit), ("disabled", .disabled)] {
                guard store.setBinding(binding, button: buttonID, remote: .chromecast, scheme: codex) else { throw CocoaError(.validationMissingMandatoryProperty) }
                let editor = NSHostingView(rootView: SchemeBindingEditor(store: store, schemeID: codex, remote: .chromecast, button: button, onClose: {}))
                heights.append(Double(editor.fittingSize.height))
                try renderView(RemoteWorkspaceView(store: store, console: model, initialEditingButton: buttonID),
                    to: directory.appendingPathComponent("native-\(buttonID)-\(state).png"))
            }
            guard heights.allSatisfy({ abs($0 - heights[0]) < 0.5 }) else {
                throw NSError(domain: "Keyline.BindingLayout", code: 1, userInfo: [NSLocalizedDescriptionKey: "Binding states changed height: \(heights)"])
            }
            dimensions[buttonID] = heights
            _ = store.setBinding(original, button: buttonID, remote: .chromecast, scheme: codex)
        }
        let dimensionsData = try JSONSerialization.data(withJSONObject: dimensions, options: [.prettyPrinted, .sortedKeys])
        try dimensionsData.write(to: directory.appendingPathComponent("binding-heights.json"))
        let originalScheme = store.scheme(codex)!
        _ = store.update(codex) {
            $0.name = String(repeating: "长方案名称", count: 16)
            $0.enabled = true
        }
        let minimumWindow = NSSize(width: 1060, height: 790)
        try renderView(RemoteWorkspaceView(store: store, console: model),
                       to: directory.appendingPathComponent("native-long-scheme-name.png"), size: minimumWindow)
        try renderView(RemoteWorkspaceView(store: store, console: model, showSchemeActions: true),
                       to: directory.appendingPathComponent("native-scheme-actions.png"), size: minimumWindow)
        _ = store.update(codex) {
            $0.name = originalScheme.name
            $0.enabled = originalScheme.enabled
        }
        let codexEnabled = store.scheme(codex)!.enabled
        _ = store.update(codex) { $0.enabled = false }
        try renderView(RemoteWorkspaceView(store: store, console: model), to: directory.appendingPathComponent("native-global.png"))
        try renderView(RemoteWorkspaceView(store: store, console: model, showSchemeActions: true),
                       to: directory.appendingPathComponent("native-default-actions-chinese-minimum.png"), size: minimumWindow)
        AppLanguage.previewLanguage = .english
        try renderView(RemoteWorkspaceView(store: store, console: model),
                       to: directory.appendingPathComponent("native-default-english-minimum.png"), size: minimumWindow)
        try renderView(RemoteWorkspaceView(store: store, console: model, showSchemeActions: true),
                       to: directory.appendingPathComponent("native-default-actions-english-minimum.png"), size: minimumWindow)
        AppLanguage.previewLanguage = .simplifiedChinese
        _ = store.update(codex) { $0.enabled = codexEnabled }
        model.chromecastConnected = true
        model.chromecastBLEConnected = true
        try renderView(RemoteWorkspaceView(store: store, console: model),
                       to: directory.appendingPathComponent("native-connected-awaiting-permissions.png"))
        model.chromecastCapture = .captured; model.accessibilityGranted = true; model.inputMonitoringGranted = true
        model.bluetoothGranted = true
        try renderView(RemoteWorkspaceView(store: store, console: model),
                       to: directory.appendingPathComponent("native-connected-ready.png"))
        for i in 1...50 {
            _ = store.create(name: "工作方案 \(i)", scope: .application(bundleIdentifier: "example.application\(i)", name: "应用 \(i)"))
        }
        try renderView(RemoteWorkspaceView(store: store, console: model), to: directory.appendingPathComponent("native-50-schemes.png"))
        FileHandle.standardOutput.write(Data("[WORKSPACE-RENDER] native snapshots; management bounds fixed across all pages; initial editor heights stable for all three stored binding kinds; isolated preferences; no hardware started\n".utf8))
    }
    private static func renderView<V: View>(_ view: V, to url: URL, appearance: ColorScheme = .light,
                                            size: NSSize = NSSize(width: 1200, height: 860)) throws {
        let host = NSHostingView(rootView: view.preferredColorScheme(appearance))
        let bounds = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.frame = bounds
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CocoaError(.fileWriteUnknown) }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        try data.write(to: url, options: .atomic)
        window.close()
    }
}

@MainActor
private final class WorkspaceFixtureDelegate: NSObject, NSApplicationDelegate {
    private let suite = "local.keyline.fixture.schemes.\(UUID())"
    private var window: NSWindow?
    func show() {
        AppLanguage.previewLanguage = .simplifiedChinese
        RemoteSchemeRuntime.foregroundBundleProvider = { "com.openai.codex" }
        let store = RemoteSchemeStore(defaults: UserDefaults(suiteName: suite)!)
        _ = store.reset(store.global!.id)
        _ = store.update(store.global!.id) { $0.enabled = true }
        _ = store.reset(store.schemes.first { $0.preset == .codex }!.id)
        let model = ConsoleViewModel()
        model.status = "隔离交互预览 · 未初始化设备"
        let window = NSWindow(contentRect: NSRect(x: 120, y: 100, width: 1160, height: 840), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Keyline — 隔离交互预览"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: RemoteWorkspaceView(store: store, console: model))
        window.center(); window.makeKeyAndOrderFront(nil)
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationWillTerminate(_ notification: Notification) {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        if let id = Bundle.main.bundleIdentifier, id.hasPrefix("local.keyline.fixture.") {
            UserDefaults.standard.removePersistentDomain(forName: id)
        }
    }
}
#endif
