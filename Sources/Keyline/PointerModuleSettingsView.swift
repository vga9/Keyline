import AppKit
import Combine
import SwiftUI
#if DEBUG
import CryptoKit
#endif
import KeylinePointerModule

/// Hosting adapter only. No shortcuts, schemes, event emission or mouse execution.
@MainActor
struct PointerModuleSettingsView: View {
    private let module: PointerModule
    private let observesRuntime: Bool
    init(module: PointerModule = PointerModule(), observesRuntime: Bool = true) {
        self.module = module
        self.observesRuntime = observesRuntime
    }
    @State private var config = PointerConfiguration()
    @State private var hostAvailability: PointerHostAvailability = .missing
    private var hostAvailable: Bool { hostAvailability == .installed }
    @State private var enabled = false
    @State private var hostRunning = false
    @State private var tracksRuntime = false
    @State private var awaitingHostLoad = false
    @State private var canEnable = false
    @State private var status = "未安装模块"
    @State private var groups: [PointerInputGroup] = []
    @State private var permission: PointerPermission?
    @State private var connection: Task<PointerConnection, Error>?
    @State private var conversionActive = false
    @State private var busy = false
    @State private var editingSpeed = false
    @State private var failure: String?
    @StateObject private var preparation = PointerHostPreparation()

    private var installerStatus: String? {
        switch hostAvailability {
        case .installed: return nil
        case .moveToApplications:
            return "Hammerspoon 如已打开，请先退出，再拖入「应用程序」。"
        case .reopenFromApplications:
            return "请退出当前 Hammerspoon，再从「应用程序」打开。"
        case .missing: break
        }
        switch preparation.phase {
        case .idle: return nil
        case .preparing: return "正在准备 Hammerspoon…"
        case .prepared: return "将 Hammerspoon 拖入「应用程序」"
        case .failed: return "无法准备 Hammerspoon。请重试或手动安装。"
        }
    }

    private var primaryTitle: String {
        if preparation.phase == .preparing { return "取消" }
        switch hostAvailability {
        case .installed:
            if let permission { return permission.confirmation ? "重新打开" : "系统设置…" }
            return enabled ? "停用转换" : "启用转换"
        case .moveToApplications, .reopenFromApplications: return "检查安装结果"
        case .missing:
            if case .prepared = preparation.phase { return "检查安装结果" }
            return "安装 Hammerspoon"
        }
    }

    private var primaryDisabled: Bool {
        busy || (hostAvailable && permission?.checking == true)
    }

    private var observation: PointerObservation {
        PointerObservation.resolve(visible: observesRuntime, busy: busy, tracksRuntime: tracksRuntime,
                                   checkingPermission: permission?.checking == true, awaitingHostLoad: awaitingHostLoad)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(L10n.key("鼠标控制")).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 0) {
                OptionalModuleHeader(symbol: "cursorarrow", title: "鼠标转换", status: installerStatus ?? (permission?.confirmation == true ? "需要重新打开 Hammerspoon" : status),
                                     tint: conversionActive ? .green : .secondary,
                                     busy: busy || preparation.phase == .preparing,
                                     actionTitle: primaryTitle,
                                     actionDisabled: primaryDisabled, action: primaryAction)
                Divider()
                OptionalDependencyInstallRows(github: .hammerspoon, homebrew: .hammerspoonHomebrew,
                                              dependencyAvailable: hostAvailable)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                if hostAvailable, let failure {
                    Text(verbatim: failure).font(.caption).foregroundStyle(.red).padding(.horizontal, 16)
                }
                Divider()
                advancedControls.disabled(busy).padding(16)
            }.modifier(PointerSettingsCard())
        }
        .onAppear {
            guard observesRuntime else { return }
            if groups.isEmpty, let package = try? bundledPackage() { groups = (try? module.bundledInputGroups(from: package)) ?? [] }
            reload(checkDependency: true)
        }
        .onDisappear {
            if preparation.phase == .preparing { preparation.cancel() }
            connection?.cancel(); permission = nil; awaitingHostLoad = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard observesRuntime, !busy else { return }
            reload(checkDependency: true)
            if case .settings(let instance) = permission { permission = .checking(instance) }
        }
        .onReceive(hostLifecycle) { event in
            guard observesRuntime, !busy,
                  (event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == "org.hammerspoon.Hammerspoon"
            else { return }
            let snapshot = reload(checkDependency: true)
            awaitingHostLoad = event.name == NSWorkspace.didLaunchApplicationNotification && snapshot.installed
                && !hasLoadedSnapshot(snapshot)
        }
        .task(id: observation) { await observe(observation) }
    }

    private var hostLifecycle: Publishers.Merge<NotificationCenter.Publisher, NotificationCenter.Publisher> {
        let center = NSWorkspace.shared.notificationCenter
        return center.publisher(for: NSWorkspace.didLaunchApplicationNotification)
            .merge(with: center.publisher(for: NSWorkspace.didTerminateApplicationNotification))
    }

    private var advancedControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L10n.key("固定输入组"))
                Spacer()
                Picker(L10n.key("固定输入组"), selection: Binding(get: { config.signals }, set: { value in
                    perform { try module.setSignals(value) }
                })) {
                    ForEach(groups) { group in Text(verbatim: group.title).tag(group.id) }
                }.labelsHidden().frame(width: 240).disabled(!canEnable)
            }
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 8) {
                ForEach(groups.first(where: { $0.id == config.signals })?.inputs ?? []) { input in
                    HStack {
                        Text(L10n.key(input.label)).foregroundStyle(.secondary)
                        Spacer()
                        Text(verbatim: input.display).monospaced().textSelection(.enabled)
                    }.font(.caption).padding(.horizontal, 8)
                }
            }
            HStack {
                Text(L10n.key("移动速度"))
                Slider(value: Binding(get: { config.speed }, set: { value in
                    config.speed = value
                }), in: 100...1500, step: 20, onEditingChanged: { editing in editingSpeed = editing; if !editing { let speed = config.speed; perform { try module.setSpeed(speed) } } })
                    .disabled(!canEnable)
                Text(verbatim: "\(Int(config.speed)) px/s").monospacedDigit().frame(width: 80)
            }
        }
    }

    private func primaryAction() {
        guard observesRuntime, !busy else { return }
        if preparation.phase == .preparing { preparation.cancel(); return }
        let previous = hostAvailability
        let wasEnabled = enabled
        let previousPermission = permission
        reload(checkDependency: true)
        // A click on a stale Enable/Stop/Install button only refreshes the card;
        // it must not silently become a different operation.
        guard previous == hostAvailability else { return }
        switch hostAvailability {
        case .installed:
            guard wasEnabled == enabled, previousPermission == permission else { return }
            if let permission {
                if permission.confirmation { connect(returning: .confirmed(instance: permission.instance)) }
                else if !permission.checking { openPermissionSettings(for: permission.instance) }
                return
            }
            if enabled { perform { _ = try module.setEnabled(false) } }
            else { connect() }
        case .moveToApplications(let app):
            if let app { showPreparedHost(app) }
        case .reopenFromApplications(let app):
            showPreparedHost(app)
        case .missing:
            if case .prepared(let app) = preparation.phase {
                if FileManager.default.fileExists(atPath: app.path) { showPreparedHost(app); return }
                preparation.cancel()
                return  // Finder handoff is gone; restore the explicit install action.
            }
            preparation.start { app in
                reload(checkDependency: true)
                if hostAvailability == .missing { showPreparedHost(app) }
            }
        }
    }

    private func showPreparedHost(_ app: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([app])
    }

    private func connect(returning permissionReturn: PointerModule.PermissionReturn? = nil) {
        guard !busy else { return }
        reload(checkDependency: true)
        guard hostAvailable else { return }
        let package: URL
        do { package = try bundledPackage() }
        catch { failure = localizedFailure(error); return }
        busy = true; failure = nil; permission = nil
        let module = module
        let operation = Task.detached(priority: .userInitiated) {
            try module.connectBundled(package: package, permissionReturn: permissionReturn, isCancelled: { Task.isCancelled })
        }
        connection = operation
        Task { @MainActor in
            let result = await operation.result
            connection = nil; busy = false; reload(checkDependency: true)
            guard !operation.isCancelled, hostAvailable else { return }
            switch result {
            case .success(.enabled): break
            case .success(.awaitingPermission(let instance)):
                permission = .request(instance)
                if permissionReturn == nil { openPermissionSettings(for: instance) }
            case .failure(let error): failure = localizedFailure(error)
            }
        }
    }

    private func openPermissionSettings(for instance: String) {
        permission = .settings(instance)
        guard let url = PermissionKind.accessibility.settingsURL, NSWorkspace.shared.open(url) else {
            permission = .request(instance)
            failure = L10n.text("无法打开辅助功能设置。", "Could not open Accessibility settings.")
            return
        }
    }

    @discardableResult private func reload(checkDependency: Bool = false) -> PointerSnapshot {
        if checkDependency {
            let next = PointerModule.hostAvailability
            if hostAvailability != next { hostAvailability = next }
            if hostAvailable { preparation.installed() }
            else if failure != nil { failure = nil }
            hostRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "org.hammerspoon.Hammerspoon")
                .filter { !$0.isTerminated }.isEmpty
        }
        let snapshot = module.snapshot()
        let live = snapshot.state
        let configured = snapshot.configuration?.enabled == true
        let matchesHost = live.map { live in
            snapshot.configuration?.hostInstance == nil || snapshot.configuration?.hostInstance == live.instance
        } ?? false
        // A stale enabled preference is not a running/ready host. A compatible current
        // host can explicitly be enabled again instead of reusing a revoked session.
        let nextEnabled = hostAvailable && configured && matchesHost && live?.accessibility == true
            && live?.stopped == false && live?.revoked != true
        let nextCanEnable = hostAvailable && snapshot.setup == .ready
        if !hostAvailable || (permission != nil && live != nil && permission?.instance != live?.instance) { permission = nil }
        if enabled != nextEnabled { enabled = nextEnabled }
        if canEnable != nextCanEnable { canEnable = nextCanEnable }
        tracksRuntime = PointerObservation.shouldTrack(depAvailable: hostAvailable, hostRunning: hostRunning,
                                                       configured: configured, matchesLiveHost: live == nil ? nil : matchesHost,
                                                       revoked: live?.revoked == true)
        let nextConversionActive = hostAvailable && snapshot.condition == .active
        if conversionActive != nextConversionActive { conversionActive = nextConversionActive }
        let message: String
        if !hostAvailable { message = "未检测到 Hammerspoon" }
        else if snapshot.condition == .excluded, NSApp.isActive,
                snapshot.configuration?.excludedApplications.contains(ProductIdentity.bundleIdentifier) == true {
            message = "当前在 Keyline 中暂停"
        } else { message = snapshot.condition.message }
        if status != message { status = message }
        if !editingSpeed, let next = snapshot.configuration, config != next { config = next }
        return snapshot
    }

    private func hasLoadedSnapshot(_ snapshot: PointerSnapshot) -> Bool {
        guard let state = snapshot.state else { return false }
        return !state.stopped && state.controlProtocol == 2 && state.version == snapshot.version
            && state.revision == snapshot.configuration?.revision
    }

    private func observe(_ mode: PointerObservation) async {
        switch mode {
        case .idle: return
        case .live:
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard !Task.isCancelled, observation == mode else { return }
                reload() // runtime state only; never resolve dependency installation here
            }
        case .checkingLoad:
            for _ in 0..<8 {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard !Task.isCancelled, observation == mode else { return }
                if hasLoadedSnapshot(reload()) { break }
            }
            if !Task.isCancelled, observation == mode { awaitingHostLoad = false }
        case .checkingPermission:
            guard case .checking(let instance) = permission else { return }
            for _ in 0..<4 {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard !Task.isCancelled, observation == mode, permission == .checking(instance) else { return }
                let snapshot = module.snapshot()
                guard let reported = snapshot.state?.instance else { continue }
                guard reported == instance else { permission = nil; reload(); return }
                if snapshot.setup == .ready {
                    connect(returning: .observed(instance: instance))
                    return
                }
            }
            guard !Task.isCancelled, observation == mode, permission == .checking(instance) else { return }
            permission = .confirm(instance)
        }
    }

    private func perform(_ operation: @escaping () throws -> Void) {
        guard !busy else { return }; busy = true; failure = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try operation() }
            DispatchQueue.main.async {
                busy = false; reload(checkDependency: true)
                if hostAvailable, case .failure(let error) = result { failure = localizedFailure(error) }
            }
        }
    }
    private func bundledPackage() throws -> URL {
        guard let package = Bundle.main.url(forResource: "KeylinePointer", withExtension: nil) else {
            throw PointerModuleError.unsafe("This Keyline build is missing its bundled pointer module.")
        }
        return package
    }

    private static let failureKeys: [String: String] = [
        "Module is not installed.": "模块未安装",
        "Cannot confirm the module released its inputs. Quit Hammerspoon and retry; other scripts will not be removed.":
            "无法确认鼠标模块已释放输入。请退出 Hammerspoon 后重试；其他脚本不会被移除。",
        "Unsupported module package or checksum mismatch.": "模块包不受支持或校验不一致。",
        "Module input description is missing or changed.": "模块输入说明缺失或已更改。",
        "Package changed during inspection. Nothing was installed.": "检查期间模块包发生变化，未安装任何内容。",
        "Unmanaged module directory already exists; nothing was overwritten.": "已存在不受管理的模块目录，未覆盖任何内容。",
        "Existing loader needs inspection; nothing was overwritten.": "现有加载配置需要检查，未覆盖任何内容。",
        "Update the module before loading it.": "请先更新鼠标模块再加载。",
        "Unsupported input description.": "输入说明不受支持。",
        "Hammerspoon is not installed.": "未安装 Hammerspoon。",
        "The installed module does not match this Keyline build.": "已安装的鼠标模块与当前 Keyline 版本不匹配。",
        "Hammerspoon did not acknowledge loading the Keyline module. Try again.": "Hammerspoon 未确认加载鼠标模块，请重试。",
        "Load the Keyline module in Hammerspoon before enabling mouse control.": "请先在 Hammerspoon 中加载鼠标模块，再启用鼠标控制。",
        "Allow Accessibility access for Hammerspoon before enabling mouse control.": "请先为 Hammerspoon 开启辅助功能权限，再启用鼠标控制。",
        "Hammerspoon did not load the Keyline module.": "Hammerspoon 未加载鼠标模块。",
        "Update the module before enabling it.": "请先更新鼠标模块再启用。",
        "Invalid speed or excluded application identifier.": "移动速度或排除的应用标识无效。",
        "The Hammerspoon session changed. Enable mouse control again.": "Hammerspoon 会话已变化，请重新启用鼠标控制。",
        "The authorized host changed. Try again.": "已授权的 Hammerspoon 已变化，请重试。",
        "The module did not acknowledge this operation. Conversion is not confirmed.": "鼠标模块未确认此操作，转换未生效。",
        "Module files were modified or contain unowned files. Nothing was deleted.": "鼠标模块文件被修改或包含非本应用文件，未删除任何内容。",
        "Input description was modified. Nothing was deleted.": "输入说明被修改，未删除任何内容。",
        "Module loader was modified. Nothing was deleted; preserve your init.lua and inspect its module block.": "鼠标模块加载配置被修改，未删除任何内容；请保留 init.lua 并检查模块块。",
        "Unsafe module path (symlink, unexpected type, or oversized file).": "鼠标模块路径不安全（符号链接、类型异常或文件过大）。",
        "Another module operation is in progress. Try again.": "另一个鼠标模块操作正在进行，请重试。",
        "Cannot lock the module directory.": "无法锁定鼠标模块目录。",
        "This Keyline build is missing its bundled pointer module.": "当前 Keyline 构建缺少内置鼠标模块。",
        "Hammerspoon does not have an available module-loading channel.": "Hammerspoon 没有可用的模块加载通道。",
        "The Hammerspoon instance changed or is ambiguous. Try again.": "Hammerspoon 会话已变化或不明确，请重试。",
        "Hammerspoon declined to quit. It was not forcibly stopped.": "Hammerspoon 拒绝退出，未被强制终止。",
        "Hammerspoon did not quit on time. It was not forcibly stopped.": "Hammerspoon 未按时退出，未被强制终止。",
        "The Hammerspoon operation timed out.": "Hammerspoon 操作超时。",
        "Hammerspoon did not complete the module operation. Try again.": "Hammerspoon 未完成鼠标模块操作，请重试。",
    ]

    private func localizedFailure(_ error: Error) -> String {
        let raw = error.localizedDescription
        let key: String
        if let mapped = Self.failureKeys[raw] {
            key = mapped
        } else if raw.hasPrefix("Unsafe module path (symlink, unexpected type, or oversized file):") {
            key = "鼠标模块路径不安全（符号链接、类型异常或文件过大）。"
        } else {
            key = "鼠标模块操作未完成。"
        }
        return L10n.key(key)
    }

}

private struct PointerSettingsCard: ViewModifier {
    func body(content: Content) -> some View {
        content.frame(maxWidth: .infinity, alignment: .leading).font(.system(size: 13))
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.07)))
    }
}

private enum PointerObservation: Equatable {
    case idle, live, checkingPermission, checkingLoad

    static func shouldTrack(depAvailable: Bool, hostRunning: Bool, configured: Bool,
                            matchesLiveHost: Bool?, revoked: Bool) -> Bool {
        depAvailable && hostRunning && configured && matchesLiveHost != false && !revoked
    }

    static func resolve(visible: Bool, busy: Bool, tracksRuntime: Bool, checkingPermission: Bool, awaitingHostLoad: Bool) -> Self {
        guard visible, !busy else { return .idle }
        if checkingPermission { return .checkingPermission }
        if awaitingHostLoad { return .checkingLoad }
        return tracksRuntime ? .live : .idle
    }
}

private enum PointerPermission: Equatable {
    case request(String), settings(String), checking(String), confirm(String)

    var instance: String {
        switch self {
        case .request(let instance), .settings(let instance), .checking(let instance), .confirm(let instance): instance
        }
    }
    var checking: Bool { self == .checking(instance) }
    var confirmation: Bool { self == .confirm(instance) }
}

#if DEBUG
extension PointerModuleSettingsView {
    /// Measure the real card using isolated module files, without hardware or executing Lua.
    @MainActor static func layoutSelfTest() -> Bool {
        _ = NSApplication.shared
        let priorLanguage = AppLanguage.previewLanguage
        AppLanguage.previewLanguage = .simplifiedChinese
        defer { AppLanguage.previewLanguage = priorLanguage }
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        do {
            let package = sandbox.appendingPathComponent("package")
            try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
            let payload = Data("return {}".utf8)
            try payload.write(to: package.appendingPathComponent("module.lua"))
            let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
            let inputSource = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Companions/Hammerspoon/inputs.json")
            let inputs = try Data(contentsOf: inputSource)
            try inputs.write(to: package.appendingPathComponent("inputs.json"))
            let inputDigest = SHA256.hash(data: inputs).map { String(format: "%02x", $0) }.joined()
            let manifest: [String: Any] = ["format": 2, "identifier": PointerModule.identifier,
                                          "version": "1.0.0", "sha256": digest, "inputsSHA256": inputDigest]
            try JSONSerialization.data(withJSONObject: manifest).write(to: package.appendingPathComponent("manifest.json"))
            let installedModule = PointerModule(root: sandbox.appendingPathComponent("installed"), hammerspoonRunning: { false })
            try installedModule.install(from: package)
            let absentModule = PointerModule(root: sandbox.appendingPathComponent("absent"), hammerspoonRunning: { false })
            var failures = OptionalPointerHostInstaller.selfTest() ? 0 : 1
            if !OptionalModuleHeader.layoutSelfTest() { failures += 1 }
            if !SettingsLayoutSelfTest.layoutSelfTest() { failures += 1 }
            if !PermissionSettingsRow.layoutSelfTest() { failures += 1 }
            let observationCases: [(Bool, Bool, Bool, Bool, Bool, PointerObservation)] = [
                (false, false, true, true, true, .idle), (true, true, true, true, true, .idle),
                (true, false, false, false, false, .idle), (true, false, true, false, false, .live),
                (true, false, false, true, false, .checkingPermission),
                (true, false, false, false, true, .checkingLoad),
            ]
            for (visible, busy, tracksRuntime, checking, loading, expected) in observationCases {
                if PointerObservation.resolve(visible: visible, busy: busy, tracksRuntime: tracksRuntime,
                                              checkingPermission: checking, awaitingHostLoad: loading) != expected { failures += 1 }
            }
            let trackingCases: [(Bool, Bool, Bool, Bool?, Bool, Bool)] = [
                (true, true, true, true, false, true), (true, true, true, nil, false, true), // heartbeat gap
                (true, true, true, false, false, false), (true, false, true, nil, false, false),
                (true, true, false, nil, false, false), (true, true, true, true, true, false),
            ]
            for (available, running, configured, matches, revoked, expected) in trackingCases {
                if PointerObservation.shouldTrack(depAvailable: available, hostRunning: running, configured: configured,
                                                  matchesLiveHost: matches, revoked: revoked) != expected { failures += 1 }
            }
            for (permission, title, disabled) in [
                (PointerPermission.request("fixture"), "系统设置…", false),
                (.settings("fixture"), "系统设置…", false),
                (.checking("fixture"), "系统设置…", true),
                (.confirm("fixture"), "重新打开", false),
            ] {
                var actionView = PointerModuleSettingsView(module: installedModule, observesRuntime: false)
                actionView._hostAvailability = State(initialValue: .installed)
                actionView._permission = State(initialValue: permission)
                if actionView.primaryTitle != title || actionView.primaryDisabled != disabled { failures += 1 }
            }
            let view = PointerModuleSettingsView(module: installedModule, observesRuntime: false)
            if view.hasLoadedSnapshot(installedModule.snapshot()) { failures += 1 }
            let loadingConfig = try installedModule.configuration()
            let delayedHost: [String: Any] = ["timestamp": Date().timeIntervalSince1970, "pid": getpid(),
                "revision": loadingConfig.revision, "enabled": false, "stopped": false, "tap": false, "held": 0, "mouse": 0,
                "accessibility": false, "secureInput": false, "excluded": false, "version": "1.0.0", "instance": "fixture", "controlProtocol": 2]
            try JSONSerialization.data(withJSONObject: delayedHost).write(to: installedModule.directory.appendingPathComponent("state.json"))
            if !view.hasLoadedSnapshot(installedModule.snapshot()) { failures += 1 }
            let catalog = try absentModule.bundledInputGroups(from: package)
            if catalog != (try installedModule.inputGroups()) || absentModule.installed { failures += 1 }
            FileHandle.standardOutput.write(Data("[SETTINGS-LAYOUT] observation=\(observationCases.count) tracking=\(trackingCases.count) delayedHost=2 catalog=1 failures=\(failures)\n".utf8))

            let captureDirectory = ProcessInfo.processInfo.environment["KEYLINE_POINTER_PREVIEW_DIR"]
                .map { URL(fileURLWithPath: $0, isDirectory: true) }
            let fixtures: [(String, Bool, PointerPermission?, Bool, Bool, Bool, String?)] = [
                ("missing", false, nil, false, false, false, nil),
                ("ready-to-start", true, nil, false, false, false, nil),
                ("authorize", true, .request("fixture"), true, false, false, nil),
                ("recover", true, .confirm("fixture"), true, false, false, nil),
                ("running", true, nil, true, true, true, nil),
                ("paused", true, nil, true, true, true, nil),
                ("failed", true, nil, true, false, false, "Could not open host"),
            ]
            let statuses = ["missing": "未检测到 Hammerspoon", "running": "转换已启用", "paused": "当前在 Keyline 中暂停"]
            var measuredHeights: Set<Int> = []
            var actionHeights: [PointerConfiguration.Signals: CGFloat] = [:]
            for (name, available, permission, installed, ready, enabled, failure) in fixtures {
                for signals in PointerConfiguration.Signals.allCases {
                    func height(busy: Bool) throws -> CGFloat {
                        var view = PointerModuleSettingsView(module: installed ? installedModule : absentModule, observesRuntime: false)
                        var config = PointerConfiguration(); config.signals = signals
                        view._config = State(initialValue: config)
                        view._canEnable = State(initialValue: ready)
                        view._enabled = State(initialValue: enabled)
                        view._conversionActive = State(initialValue: name == "running")
                        view._groups = State(initialValue: catalog)
                        view._busy = State(initialValue: busy)
                        if busy && name == "missing" {
                            view._preparation = StateObject(wrappedValue: PointerHostPreparation(phase: .preparing))
                        }
                        if busy && name == "ready-to-start" {
                            // Exercise the real connection branch without executing any module effect.
                            view._connection = State(initialValue: Task<PointerConnection, Error> { .enabled })
                        }
                        view._hostAvailability = State(initialValue: available ? .installed : .missing)
                        view._permission = State(initialValue: permission)
                        view._status = State(initialValue: statuses[name] ?? "转换未运行")
                        view._failure = State(initialValue: failure)
                        let host = NSHostingView(rootView: view.padding(12).background(Color(nsColor: .windowBackgroundColor)))
                        host.frame = NSRect(x: 0, y: 0, width: 640, height: 1000)
                        host.layoutSubtreeIfNeeded()
                        let height = host.fittingSize.height
                        let captureName: String? = busy
                            ? (name == "ready-to-start" ? "connecting" : name == "running" ? "stopping" : nil)
                            : name
                        if let captureDirectory, let captureName, signals == .functionKeys {
                            host.frame.size.height = ceil(height)
                            host.layoutSubtreeIfNeeded()
                            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                                throw CocoaError(.fileWriteUnknown)
                            }
                            host.cacheDisplay(in: host.bounds, to: bitmap)
                            guard let png = bitmap.representation(using: .png, properties: [:]) else {
                                throw CocoaError(.fileWriteUnknown)
                            }
                            try png.write(to: captureDirectory.appendingPathComponent(captureName + ".png"))
                        }
                        return height
                    }
                    let idle = try height(busy: false), saving = try height(busy: true)
                    if name == "ready-to-start" { actionHeights[signals] = idle }
                    if ["authorize", "recover"].contains(name), let baseline = actionHeights[signals], abs(idle - baseline) >= 0.5 {
                        failures += 1
                        FileHandle.standardError.write(Data("[SETTINGS-LAYOUT] FAIL permission action added height\n".utf8))
                    }
                    if idle.isFinite { measuredHeights.insert(Int(idle.rounded())) }
                    // The card is intentionally shorter; check it still lays out and that
                    // the actual connection/stop state never adds a row.
                    let passed = idle.isFinite && idle >= 200 && abs(idle - saving) < 0.5
                    if !passed { failures += 1 }
                    FileHandle.standardOutput.write(Data("[SETTINGS-LAYOUT] \(passed ? "PASS" : "FAIL") state=\(name) signals=\(signals.rawValue) idle=\(idle) saving=\(saving)\n".utf8))
                }
            }
            if measuredHeights.count < 2 {
                FileHandle.standardError.write(Data("[SETTINGS-LAYOUT] FAIL distinct guide fixtures rendered the same size\n".utf8))
                failures += 1
            }
            return failures == 0
        } catch {
            FileHandle.standardError.write(Data("[SETTINGS-LAYOUT] fixture failed: \(error)\n".utf8))
            return false
        }
    }
}
#endif
