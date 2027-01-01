import AVFoundation
import AppKit
import KeylineHIDHelperInstall
import SwiftUI


enum HelperControlAction: Equatable {
    case install, uninstall, repair, update
}

enum HelperControlState: Equatable {
    case notInstalled, installed, needsRepair, needsUpdate

    static func resolve(capture: HIDCaptureState,
                        installation: HIDHelperInstallationStatus?) -> Self {
        if case .openFailed(let failure) = capture {
            switch failure {
            case .helperNotInstalled: return .notInstalled
            case .helperNeedsUpdate: return .needsUpdate
            case .helperNeedsReinstall, .helperUnavailable: return .needsRepair
            default: break
            }
        }
        if let installation {
            switch installation {
            case .notInstalled: return .notInstalled
            case .incomplete, .invalidSignature: return .needsRepair
            case .outdated: return .needsUpdate
            case .current: return .installed
            }
        }
        return .installed
    }

    var statusKey: String {
        switch self {
        case .notInstalled: "未安装"
        case .installed: "已安装"
        case .needsRepair: "需修复"
        case .needsUpdate: "需更新"
        }
    }

    var actionTitleKey: String {
        switch self {
        case .notInstalled: "安装"
        case .installed: "卸载"
        case .needsRepair: "修复"
        case .needsUpdate: "更新"
        }
    }

    var action: HelperControlAction {
        switch self {
        case .notInstalled: .install
        case .installed: .uninstall
        case .needsRepair: .repair
        case .needsUpdate: .update
        }
    }

    /// Non-current or broken helpers can still be removed with the same
    /// administrator-authorized uninstall path as a current helper.
    var offersSecondaryUninstall: Bool {
        self == .needsRepair || self == .needsUpdate
    }
}

/// Shared footer/card helper prompt state. Permissions missing never hide the
/// real helper installation/control problem because this resolves from raw
/// capture + installation status before KeyboardCaptureStatus merges permissions.
enum HelperFooterIssue: Equatable {
    case notInstalled, needsRepair, needsUpdate, approvalRequired

    static func resolve(capture: HIDCaptureState,
                        installation: HIDHelperInstallationStatus?) -> Self? {
        switch HelperControlState.resolve(capture: capture, installation: installation) {
        case .notInstalled: return .notInstalled
        case .needsRepair: return .needsRepair
        case .needsUpdate: return .needsUpdate
        case .installed:
            if case .openFailed(.helperApprovalRequired) = capture { return .approvalRequired }
            return nil
        }
    }

    var titleKey: String {
        switch self {
        case .notInstalled: "需要安装按键助手"
        case .needsRepair: "按键助手需要修复"
        case .needsUpdate: "按键助手需要更新"
        case .approvalRequired: "请在输入监控中允许按键助手"
        }
    }
}

struct PrivacySettingsRowSpec: Equatable {
    enum ID: String, CaseIterable {
        case helper, accessibility, inputMonitoring, bluetooth
    }
    let id: ID
    let title: String
    let detail: String
    let symbol: String
    let kind: PermissionKind?
}

enum PrivacySettingsLayout {
    static let groupTitle = "按键与连接"
    static let audioGroupTitle = "音频接入"
    static let audioTitle = "遥控器音频"
    static let audioDetail = "遥控器语音输入需要音频驱动"
    static let audioSymbol = "mic"
    static let rowsCount = 4
    static let rows: [PrivacySettingsRowSpec] = [
        PrivacySettingsRowSpec(id: .helper, title: "按键助手", detail: "接管遥控器按键",
                               symbol: "wrench.and.screwdriver", kind: nil),
        PrivacySettingsRowSpec(id: .accessibility, title: "辅助功能", detail: "发送映射后的快捷键",
                               symbol: "command", kind: .accessibility),
        PrivacySettingsRowSpec(id: .inputMonitoring, title: "输入监控", detail: "读取输入与录入快捷键",
                               symbol: "keyboard", kind: .inputMonitoring),
        PrivacySettingsRowSpec(id: .bluetooth, title: "蓝牙", detail: "连接遥控器的控制及音频通道",
                               symbol: "antenna.radiowaves.left.and.right", kind: .bluetooth)
    ]
    static func row(_ id: PrivacySettingsRowSpec.ID) -> PrivacySettingsRowSpec {
        rows.first { $0.id == id }!
    }
}

/// Settings use the same explicit capabilities as the runtime. No IME identity,
/// recognition state, computer-mic capture, or automatic input-route controls.
@MainActor
struct KeylineSettingsView: View {
    nonisolated static let generalPage = 0
    nonisolated static let privacyPage = 1
    nonisolated static let devicesPage = 2
    nonisolated static let pageTitles = ["通用", "权限与隐私", "设备与音频"]

    @ObservedObject var console: ConsoleViewModel
    let remote: SupportedRemoteID
    @Binding var page: Int
    @ObservedObject var updateCheck: KeylineUpdateCheck
    var showError: (String) -> Void
    var showDonation: () -> Void
    @State private var language = AppLanguage.selected
    @State private var startup = false
    @State private var startupNeedsApproval = false
    @SwiftUI.AppStorage("keyline.showMenuBar") private var menuBar = true
    @SwiftUI.AppStorage("keyline.highlightButtons") private var highlight = true
    @State private var diagnostic = KeylineDiagnostics.current
    @State private var gain = AppStorage.remoteGain
    @State private var details = false
    @StateObject private var audioSetup = AudioDriverSetup()
    @State private var inputs: SystemAudioInput.Snapshot?
    @State private var foregroundAudioRefresh: Task<Void, Never>?
    var body: some View {
        PinnedSettingsLayout {
            VStack(alignment: .leading, spacing: 24) {
                Text(L10n.key("设置")).font(.system(size: 24, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                settingsNavigation.updateLayoutProbe(.navigation)
            }
        } content: {
            if page == Self.generalPage { general }
            else if page == Self.privacyPage { privacy }
            else { devices }
        }
        .environment(\.locale, language.locale)
        .onReceive(NotificationCenter.default.publisher(for: KeylinePreferences.changed)) { _ in
            language = AppLanguage.selected
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if page == Self.generalPage { refreshStartup() }
            if page == Self.privacyPage || page == Self.devicesPage { console.refreshHelperInstallationStatus() }
            if page == Self.devicesPage {
                foregroundAudioRefresh?.cancel()
                foregroundAudioRefresh = Task { await refreshDeviceSettings() }
            }
        }
        .task(id: page) {
            if page == Self.generalPage { refreshStartup() }
            if page == Self.privacyPage || page == Self.devicesPage { console.refreshHelperInstallationStatus() }
            guard page == Self.devicesPage else { return }
            for await _ in SystemAudioInput.settingsChanges() {
                guard !Task.isCancelled else { return }
                await refreshDeviceSettings()
            }
        }
    }
    private var settingsNavigation: some View {
        HStack(spacing: 4) {
            ForEach(Array(Self.pageTitles.enumerated()), id: \.offset) { index, title in
                Button { page = index } label: {
                    Text(L10n.key(title)).font(.system(size: 13, weight: page == index ? .medium : .regular))
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .foregroundStyle(page == index ? .primary : .secondary)
                        .background(page == index ? Color(nsColor: .controlBackgroundColor) : .clear, in: RoundedRectangle(cornerRadius: 7))
                }.navigationProbe("settings.page.\(index)")
                    .buttonStyle(.plain).accessibilityAddTraits(page == index ? [.isSelected] : [])
            }
        }.padding(3).background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 9))
    }

    private func refreshDeviceSettings() async {
        let next = await SystemAudioInput.settingsSnapshot()
        guard !Task.isCancelled, page == Self.devicesPage else { return }
        if inputs != next { inputs = next }
        if let readiness = next.driverReadiness { audioSetup.observe(readiness) }
    }

    private func refreshStartup() {
        startup = LaunchAtLogin.isRequested
        startupNeedsApproval = LaunchAtLogin.requiresApproval
    }
    private var remotePresentation: RemoteConnectionPresentation {
        console.remoteConnectionPresentation(for: remote)
    }

    private var remoteCardAction: RemoteCardAction { remotePresentation.action }

    private var devices: some View {
        VStack(alignment: .leading, spacing: 22) {
            group("遥控器") {
                row("Chromecast 遥控器", detail: "G9N9N · 蓝牙") {
                    RemoteConnectionBadge(remote: remote, console: console)
                    Button(L10n.key(remoteCardAction.titleKey)) {
                        switch remoteCardAction {
                        case .bluetoothSettings: open(.bluetooth)
                        case .privacy: page = Self.privacyPage
                        }
                    }.navigationProbe(remoteCardAction == .privacy ? "devices.privacy" : "devices.bluetooth")
                }

            }
            audioCard
            group("系统输入设备") {
                row("默认输入") {
                    if let inputs {
                        if let input = inputs.devices.first(where: { $0.uid == inputs.selectedUID }) {
                            Text(verbatim: input.name)
                        } else {
                            Text(L10n.key(inputs.devices.isEmpty ? "未发现麦克风" : "无法读取当前输入"))
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("—").foregroundStyle(.secondary)
                    }
                }
                Divider()
                row("声音设置", detail: "目标应用也可以单独选择音频输入设备。") {
                    Button(L10n.key("声音设置…")) { open(.sound) }
                }
            }
            PointerModuleSettingsView()
        }
    }
    private var audioCard: some View {
        group("音频接入") {
            OptionalModuleHeader(symbol: "mic", title: "遥控器音频", status: audioStatus,
                                 tint: console.remoteInputEnabled ? .green : .secondary,
                                 busy: audioSetup.phase == .checking || audioSetup.phase == .downloading,
                                 actionTitle: audioAction, action: performAudioAction)
            Divider()
            OptionalDependencyInstallRows(github: .blackHole, homebrew: .blackHoleHomebrew,
                                          dependencyAvailable: audioDependencyAvailable)
                .padding(.horizontal, 16).padding(.vertical, 8)
            Divider()
            row("音频通道") { Text(verbatim: LoopbackDriverProfile.current.deviceName) }
            Divider()
            row("遥控器增益") {
                Slider(value: $gain, in: 0...1).frame(width: 160).onChange(of: gain) { _, value in AppStorage.remoteGain = value }
                Text("\(Int(gain * 100))%").monospacedDigit().frame(width: 38, alignment: .trailing)
            }
        }
        .onDisappear {
            foregroundAudioRefresh?.cancel(); foregroundAudioRefresh = nil
            audioSetup.cancel()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { event in
            guard let app = event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == "com.apple.installer" else { return }
            audioSetup.installerExited(pid: app.processIdentifier)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            audioSetup.installerReturned()
        }
    }

    private var audioDependencyAvailable: Bool? {
        if console.remoteInputEnabled { return true }
        return audioSetup.readiness.map { readiness in
            if case .compatible = readiness { return true }
            return false
        }
    }

    private var audioPermissionActionNeeded: Bool {
        guard audioSetup.phase == .idle, case .compatible = audioSetup.readiness else { return false }
        return audioSetup.microphonePermissionRequired
    }

    private var audioAction: String {
        if console.remoteInputEnabled { return "停用音频" }
        if audioPermissionActionNeeded { return "允许麦克风…" }
        switch audioSetup.phase {
        case .idle:
            switch audioSetup.readiness {
            case .missing: return "安装驱动"
            case .installedNotLoaded, .incompatible: return "重新检查"
            default: return "启用音频"
            }
        case .checking, .downloading: return "取消"
        case .missing: return "安装驱动"
        case .waiting: return "检查安装结果"
        case .notLoaded, .incompatible: return "重新检查"
        }
    }

    private var audioStatus: String {
        if console.remoteInputEnabled {
            return !console.bluetoothGranted ? "请在权限与隐私中允许蓝牙" : console.audioStatus
        }
        if audioPermissionActionNeeded { return "请允许 Keyline 使用麦克风以接入遥控器音频" }
        if let error = audioSetup.error {
            switch error {
            case .download: return "无法下载 BlackHole 安装包"
            case .integrity: return "BlackHole 安装包校验失败"
            case .staging, .open: return "无法打开 BlackHole 安装包"
            }
        }
        switch audioSetup.phase {
        case .idle:
            switch audioSetup.readiness {
            case .missing: return "未检测到 BlackHole 2ch"
            case .installedNotLoaded: return "已安装但系统未加载驱动；必要时重新启动 Mac"
            case .incompatible: return "BlackHole 2ch 需要双声道 48 kHz"
            default: return console.audioStatus
            }
        case .checking: return "正在检查音频通道"
        case .missing: return "未检测到 BlackHole 2ch"
        case .downloading: return "正在验证并准备安装包"
        case .waiting: return "等待系统安装完成"
        case .notLoaded: return "已安装但系统未加载驱动；必要时重新启动 Mac"
        case .incompatible: return "BlackHole 2ch 需要双声道 48 kHz"
        }
    }

    private func performAudioAction() {
        if console.remoteInputEnabled { audioSetup.cancel(); console.setRemoteInputEndpoint(nil); return }
        if audioPermissionActionNeeded,
           [.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: .audio)) {
            open(.microphone)
            return
        }
        switch audioSetup.phase {
        case .checking, .downloading: audioSetup.cancel()
        case .missing: audioSetup.check(installIfMissing: true)
        case .idle:
            switch audioSetup.readiness {
            case .missing: audioSetup.check(installIfMissing: true)
            case .installedNotLoaded, .incompatible: audioSetup.check()
            default: audioSetup.check(enable: console.setRemoteInputEndpoint)
            }
        case .waiting, .notLoaded, .incompatible: audioSetup.check()
        }
    }

    private var helperControl: HelperControlState {
        HelperControlState.resolve(capture: console.chromecastCapture,
                                   installation: console.helperInstallationStatus)
    }

    private func performHelperControl(_ action: HelperControlAction) {
        guard !console.helperAdminActionInProgress else { return }
        switch action {
        case .install: console.performHelperAction(.installHelper)
        case .uninstall: console.performHelperAdminAction(.uninstall)
        case .repair: console.reinstallHelper()
        case .update: console.performHelperAction(.updateHelper)
        }
    }

    private var audioRowStatus: PrivacyRowStatus {
        .audio(enabled: console.remoteInputEnabled,
               setupError: audioSetup.error != nil,
               readiness: audioSetup.readiness,
               permissionActionNeeded: audioPermissionActionNeeded,
               bluetoothGranted: console.bluetoothGranted,
               hasAudioIssue: console.audioIssue != nil,
               audioStatus: console.audioStatus)
    }

    @ViewBuilder
    private func privacyRow(_ spec: PrivacySettingsRowSpec) -> some View {
        switch spec.id {
        case .helper:
            PrivacySettingsRow(probeID: "privacy.helperAction",
                               status: .helper(helperControl),
                               symbol: spec.symbol,
                               title: spec.title,
                               detail: spec.detail,
                               actionTitle: helperControl.actionTitleKey,
                               disabled: console.helperAdminActionInProgress,
                               perform: { performHelperControl(helperControl.action) },
                               secondaryActionTitle: helperControl.offersSecondaryUninstall ? "卸载" : nil,
                               secondaryDisabled: console.helperAdminActionInProgress,
                               secondaryPerform: helperControl.offersSecondaryUninstall
                                   ? { performHelperControl(.uninstall) } : nil)
        case .accessibility:
            permission(spec, granted: console.accessibilityGranted)
        case .inputMonitoring:
            permission(spec, granted: console.inputMonitoringGranted)
        case .bluetooth:
            permission(spec, granted: console.bluetoothGranted)
        }
    }

    private var privacy: some View {
        VStack(alignment: .leading, spacing: 22) {
            if console.needsStableInstallation {
                Text(L10n.text("Keyline 正在临时位置运行。首次授权前，请退出，把 Keyline.app 移入「应用程序」，再从那里打开。", "Keyline is running from a temporary location. Before granting permissions, quit, move Keyline.app to Applications, and open it from there."))
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            group(PrivacySettingsLayout.groupTitle) {
                ForEach(Array(PrivacySettingsLayout.rows.enumerated()), id: \.element.id) { index, spec in
                    if index > 0 { Divider() }
                    privacyRow(spec)
                }
            }
            group(PrivacySettingsLayout.audioGroupTitle) {
                PrivacySettingsRow(probeID: "privacy.devicesAudio",
                                   status: audioRowStatus,
                                   symbol: PrivacySettingsLayout.audioSymbol,
                                   title: PrivacySettingsLayout.audioTitle,
                                   detail: PrivacySettingsLayout.audioDetail,
                                   actionTitle: "设备与音频",
                                   perform: { page = Self.devicesPage })
            }
        }
    }
    private var general: some View {
        VStack(alignment: .leading, spacing: 22) {
            group("语言") {
                row("显示语言", detail: "默认跟随系统语言，不修改 macOS 语言设置。") {
                    Picker(L10n.key("显示语言"), selection: $language) {
                        Text(L10n.key("跟随系统")).tag(AppLanguage.system)
                        Text(verbatim: "简体中文").tag(AppLanguage.simplifiedChinese)
                        Text(verbatim: "繁體中文").tag(AppLanguage.traditionalChinese)
                        Text(verbatim: "English").tag(AppLanguage.english)
                    }.labelsHidden().frame(width: 150)
                        .onChange(of: language) { _, value in
                            AppLanguage.selected = value
                        }
                }
            }
            group("启动与显示") {
                row("登录时启动", detail: startupNeedsApproval ? "等待系统批准" : nil) {
                    if startupNeedsApproval {
                        Button(L10n.key("系统设置…")) { LaunchAtLogin.openSystemSettings() }
                    }
                    Toggle(L10n.key("登录时启动"), isOn: Binding(get: { startup }, set: { wanted in
                        do {
                            try LaunchAtLogin.setEnabled(wanted)
                            if wanted && LaunchAtLogin.requiresApproval { LaunchAtLogin.openSystemSettings() }
                        } catch { showError(error.localizedDescription) }
                        refreshStartup()
                    })).labelsHidden().toggleStyle(.switch)
                }
                Divider()
                row("在菜单栏显示") {
                    Toggle(L10n.key("在菜单栏显示"), isOn: $menuBar).labelsHidden().toggleStyle(.switch)
                        .onChange(of: menuBar) { _, _ in NotificationCenter.default.post(name: KeylinePreferences.changed, object: nil) }
                }
                Divider()
                row("按键反馈", detail: "按下遥控器时高亮对应按键") {
                    Toggle(L10n.key("按键反馈"), isOn: $highlight).labelsHidden().toggleStyle(.switch)
                }
            }
            group("故障排查") {
                row("诊断记录", detail: "用于排查连接、按键和音频问题") {
                    Picker(L10n.key("诊断记录"), selection: $diagnostic) {
                        ForEach(KeylineDiagnostics.allCases, id: \.self) { Text(L10n.key($0.title)).tag($0) }
                    }.id(language.rawValue).labelsHidden().frame(width: 110).onChange(of: diagnostic) { _, value in KeylineDiagnostics.current = value }
                }
                Divider()
                InstantDisclosure(title: "连接详情", expanded: $details) {
                    VStack(alignment: .leading, spacing: 9) {
                        RemoteConnectionBadge(remote: remote, console: console)
                        Text(console.status).textSelection(.enabled)
                        LabeledContent(L10n.key("输入通道"), value: LoopbackDriverProfile.current.deviceName)
                        Button(L10n.key("在 Finder 中显示日志")) { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: AppStorage.logsDirectory.path) }
                    }.padding(.top, 12)
                }.padding(16)
            }
            group("关于") {
                row("Keyline", detail: {
                    Group {
                        if let updateStatus {
                            Text(updateStatus).updateLayoutProbe(.status)
                        } else {
                            Text(L10n.key("遥控器，也可以更顺手"))
                        }
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }) {
                    HStack(spacing: 16) {
                        Text(ProductIdentity.versionAndBuild).foregroundStyle(.secondary)
                            .updateLayoutProbe(.version)
                        Button(L10n.key("检查更新")) { Task { await updateCheck.check() } }
                            .disabled(updateCheck.state == .checking)
                            .updateLayoutProbe(.button)
                            .navigationProbe("settings.general")
                    }
                }.updateLayoutProbe(.about)
            }
            group("支持开发者") {
                row("支持 Keyline", detail: "如果喜欢 Keyline，欢迎支持后续开发。") {
                    Button(action: showDonation) { Label(L10n.key("支持…"), systemImage: "heart") }
                }.updateLayoutProbe(.support)
            }
        }
    }
    private var updateStatus: String? {
        switch updateCheck.state {
        case .idle: return nil
        case .checking: return L10n.key("正在检查更新…")
        case .current: return L10n.key("已是最新版本")
        case .unavailable: return L10n.key("暂时无法检查更新")
        }
    }

    private func permission(_ spec: PrivacySettingsRowSpec, granted: Bool) -> some View {
        let kind = spec.kind ?? .accessibility
        let action = PermissionSettingsAction.resolve(kind: kind, granted: granted,
            setup: console.inputPermissionSetup, needsStableInstallation: console.needsStableInstallation)
        return PermissionSettingsRow(title: spec.title, detail: spec.detail, symbol: spec.symbol,
                                     granted: granted,
                                     action: action, probeID: "privacy.permission.\(kind.rawValue)") {
            switch action {
            case .reopen: console.reopenForInputPermission()
            case .settings: console.activatePermissionButton(kind: kind, opensSettings: true)
            case .request: console.activatePermissionButton(kind: kind, opensSettings: false)
            }
        }
    }

    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(L10n.key(title)).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 0, content: content)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.07)))
        }
    }
    private func row<Content: View>(_ title: String, detail: String? = nil, @ViewBuilder trailing: () -> Content) -> some View {
        row(title, detail: {
            if let detail {
                Text(L10n.key(detail)).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }, trailing: trailing)
    }

    private func row<Detail: View, Content: View>(_ title: String, @ViewBuilder detail: () -> Detail,
                                                 @ViewBuilder trailing: () -> Content) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text(L10n.key(title))
                detail()
            }
            Spacer(minLength: 8)
            trailing()
        }.font(.system(size: 13)).padding(16).frame(minHeight: 58)
    }
    private func open(_ destination: KeylineSystemSettings.Destination) {
        switch destination {
        case .microphone: PermissionPresentation.announce(.settings(.microphone))
        case .bluetooth: PermissionPresentation.announce(.settings(.bluetooth))
        case .sound: break
        }
        if !KeylineSystemSettings.open(destination) { showError(L10n.key(destination.manualPath)) }
    }
}

enum KeylineSystemSettings {
    enum Destination {
        case bluetooth, sound, microphone

        var manualPath: String {
            switch self {
            case .bluetooth: "无法打开蓝牙面板，请前往：系统设置 → 蓝牙。"
            case .sound: "无法打开声音面板，请前往：系统设置 → 声音 → 输入。"
            case .microphone: "请前往：系统设置 → 隐私与安全性 → 麦克风，允许 Keyline。"
            }
        }

        var urls: [String] {
            switch self {
            case .bluetooth:
                ["x-apple.systempreferences:com.apple.BluetoothSettings", "x-apple.systempreferences:com.apple.preference.bluetooth"]
            case .microphone:
                PermissionKind.microphone.settingsURL.map { [$0.absoluteString] } ?? []
            case .sound:
                ["x-apple.systempreferences:com.apple.Sound-Settings.extension?input", "x-apple.systempreferences:com.apple.preference.sound?input"]

            }
        }
    }
    // Return means the OS accepted a panel URL, not that the panel was visually
    // verified. No success toast or grant-state inference is produced here.
    static func open(_ destination: Destination, opener: (URL) -> Bool = { NSWorkspace.shared.open($0) }) -> Bool {
        destination.urls.compactMap(URL.init(string:)).contains(where: opener)
    }
}

enum KeylineDiagnostics: String, CaseIterable {
    case off, basic, detailed
    var title: String { switch self { case .off: "关闭"; case .basic: "基础"; case .detailed: "详细" } }
    static let changed = Notification.Name("Keyline.diagnosticsChanged")
    private static let revisionLock = NSLock()
    private static var revision: UInt64 = 0
    static var collectionRevision: UInt64 { revisionLock.withLock { revision } }
    static var collectionEnabled: Bool { Log.isEnabled && current != .off }
    static var audioDetailsEnabled: Bool {
        collectionEnabled && (current == .detailed || ProcessInfo.processInfo.environment["KEYLINE_AUDIO_DIAGNOSTICS"] == "1")
    }
    static var current: Self {
        get { UserDefaults.standard.string(forKey: "keyline.diagnostics").flatMap(Self.init(rawValue:)) ?? (Log.isEnabled ? .basic : .off) }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "keyline.diagnostics")
            Log.setEnabled(newValue != .off)
            revisionLock.withLock { revision &+= 1 }
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }
}
